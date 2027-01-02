"""Offline HTTP tests. NINE points to the built launcher.
Set HGET_REFERENCE to a plan9port hget executable for comparisons.
"""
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
        if self.path.startswith("/status/"):
            self.reply(int(self.path.split("/")[-1]), X_Status="ignored")
        elif self.path == "/uri":
            self.reply(301, URI=f"<{base}/target> alternate")
        elif self.path.startswith("/chain/"):
            count = int(self.path.split("/")[-1])
            target = "/target" if count == 1 else f"/chain/{count-1}"
            self.reply(302, Location=base+target)
        elif self.path == "/target":
            self.reply(200, b"target")
        elif self.path == "/dir/redirect":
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

def compare(*args, expected=None, output=b""):
    direct = nine.with_name("hget" + nine.suffix)
    commands = [(nine, "hget"), (direct,)]
    if "HGET_REFERENCE" in os.environ:
        commands.append((os.environ["HGET_REFERENCE"],))
    for command in commands:
        env = os.environ.copy()
        env.pop("httpproxy", None)
        result = subprocess.run([*command, *args], capture_output=True, env=env, timeout=8)
        message = b"" if expected is None else expected.replace("ARG0", str(command[-1])).encode() + b"\n"
        assert (result.returncode, result.stdout, result.stderr) == (int(expected is not None), output, message), result

with ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server, tempfile.TemporaryDirectory() as directory:
    base = "http://127.0.0.1:%d" % server.server_port
    threading.Thread(target=server.serve_forever, daemon=True).start()
    compare("-z", expected="usage: ARG0 [-hv] [-o outfile] [-p body] [-x netmtpt] url")
    for code, reason in {
        204: "No Content", 400: "Bad Request", 402: "Unauthorized",
        403: "Forbidden by server", 404: "Not found on server",
        407: "Proxy authentication required", 418: "Unknown response code 418",
        500: "Server choked", 501: "Server can't do it!",
        502: "Bad gateway", 503: "Service unavailable",
    }.items():
        compare("-h", f"{base}/status/{code}", expected="ARG0: " + reason)
    compare("-h", base+"/status/302", expected="ARG0: redirect: no URL",
                output=b"X-Status: ignored\n\n")
    compare("-h", base+"/status/304", output=b"X-Status: ignored\n\n")
    compare(base+"/uri", output=b"target")
    compare(base+"/chain/31", output=b"target")
    get(base+"/chain/32", fail=True)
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
