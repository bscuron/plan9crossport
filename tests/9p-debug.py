"""Compare 9p -D against a private read-only fixture."""
import os
from pathlib import Path
import socket
from struct import pack, unpack
import subprocess
import tempfile

def trace(command):
    with tempfile.TemporaryDirectory() as ns, socket.socket(socket.AF_UNIX) as server:
        server.bind(str(Path(ns) / "example"))
        server.listen(1)
        server.settimeout(5)
        child = subprocess.Popen([*command, "-D", "-n", "read", "example/hello"],
                                 env=dict(os.environ, NAMESPACE=ns),
                                 stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        try:
            conn, _ = server.accept()
            with conn, conn.makefile("rb") as pipe:
                conn.settimeout(5)
                qid = pack("<BIQ", 0x80, 13, 0x123456)
                for kind in (100,104,110,112,116,116,120):
                    header = pipe.read(7)
                    if not header:
                        break
                    size, actual, tag = unpack("<IBH", header)
                    assert actual == kind, (actual,kind)
                    req = pipe.read(size-7)
                    if kind==100:
                        body=req
                    elif kind==104:
                        body=qid
                    elif kind==110:
                        body=pack("<H",1)+qid
                    elif kind==112:
                        body=qid+pack("<I",4096)
                    elif kind==116:
                        payload=b"hello\n" if unpack("<IQI",req)[1]==0 else b""
                        body=pack("<I",len(payload))+payload
                    else:
                        body=b""
                    conn.sendall(pack("<IBH",7+len(body),kind+1,tag)+body)
            stdout, stderr = child.communicate(timeout=5)
            assert child.returncode==0 and stdout==b"hello\n", (stdout,stderr)
            return stderr
        finally:
            if child.poll() is None:
                child.kill()
            child.wait()

ref = Path(os.environ.get("PLAN9", "../plan9port")) / "bin/9p"
want = trace([ref])
nine = Path(os.environ.get("NINE", "zig-out/bin/9"))
for command in ([nine, "9p"], [nine.with_name("9p")]):
    got = trace(command)
    assert got == want, (command, want, got)
