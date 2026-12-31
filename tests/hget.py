"""Offline HTTP tests. NINE points to the built launcher."""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import os
import subprocess
import tempfile
import threading

nine = Path(os.environ.get("NINE", "zig-out/bin/9")).absolute()
modified = "Sun, 06 Nov 1994 08:49:37 GMT"
data = bytes(range(256)) * 512

class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def reply(self, status, body=b"", **headers):
        self.send_response_only(status)
        for name, value in headers.items():
            self.send_header(name.replace("_","-"), value)
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        assert self.headers["Content-Type"] == "application/x-www-form-urlencoded"
        self.reply(200, self.rfile.read(int(self.headers["Content-Length"])))

    def do_GET(self):
        assert self.headers["User-Agent"] == "Plan9/hget"
        if self.path == "/dir/redirect":
            self.reply(302, Location="../page?q=yes")
        elif self.path == "/page?q=yes":
            assert self.headers["Host"] == base[7:]
            self.reply(200, b"ok", Content_Length=2)
        elif self.path == "/chunks":
            self.reply(200, b"3\r\nabc\r\n2\r\nde\r\n0\r\n\r\n", Transfer_Encoding="chunked")
        elif self.path == "/short":
            self.reply(200, b"def", Content_Length=200)
        elif self.path == "/bad":
            self.reply(206, b"x", Content_Range="bytes 0-0/1")
        elif self.path == "/sync":
            size = len(data)
            if "Range" in self.headers:
                assert self.headers["If-Range"] == modified
                offset = int(self.headers["Range"][6:-1])
                if offset == size:
                    self.reply(416, Content_Range=f"bytes */{size}")
                else:
                    self.reply(206, data[offset:], Content_Length=size-offset,
                               Content_Range=f"bytes {offset}-{size-1}/{size}", Last_Modified=modified)
            else:
                self.reply(200, data, Content_Length=size, Last_Modified=modified)
        elif self.path == "http://proxy.invalid/path":
            self.reply(200, b"proxy")
        else:
            self.reply(404)

def get(*args, fail=False, proxy=False):
    env = dict(os.environ, httpproxy=base if proxy else "")
    result = subprocess.run([nine, "hget", *args], capture_output=True, env=env, timeout=8)
    assert result.returncode == int(fail), (args, result.returncode, result.stderr)
    return result.stdout

with ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server, tempfile.TemporaryDirectory() as directory:
    base = "http://127.0.0.1:%d" % server.server_port
    threading.Thread(target=server.serve_forever, daemon=True).start()
    assert get(base+"/dir/redirect") == b"ok"
    assert get("-h", base+"/page?q=yes#x") == b"Content-Length: 2\n\nok"
    assert get(base+"/chunks") == b"abcde"
    assert get("-p", "x=1", "-py=2", base) == b"x=1&y=2"
    assert get("http://proxy.invalid/path", proxy=True) == b"proxy"
    path = Path(directory) / "out"
    assert not get("-o", path, base+"/sync")
    assert path.read_bytes() == data and path.stat().st_mtime == 784111777
    path.write_bytes(data[:300])
    os.utime(path, (784111777, 784111777))
    assert not get("-o", path, base+"/sync")
    assert path.read_bytes() == data
    assert not get("-o", path, base+"/sync")
    for page in ("/bad", "/short", "/missing"):
        get("-o", path, base+page, fail=True)
        assert path.read_bytes() == data
    server.shutdown()
print("hget loopback tests passed")
