"""Exercise 9p con against a private Unix socket with delayed read replies."""
import os
from pathlib import Path
import socket
from struct import pack, unpack, unpack_from
import subprocess as sp
import sys
import tempfile

command = sys.argv[1:] or [os.environ.get("NINE", "zig-out/bin/9"), "9p"]


def exercise(raw, end):
    with tempfile.TemporaryDirectory() as ns, socket.socket(socket.AF_UNIX) as server:
        server.bind(str(Path(ns) / "example"))
        server.listen(1)
        server.settimeout(4)
        child = sp.Popen(command + ["-n", "con"] + (["-r"] if raw else []) + ["example/console"],
                         env=dict(os.environ, NAMESPACE=ns), stdin=sp.PIPE, stdout=sp.PIPE)
        try:
            conn, _ = server.accept()
            with conn, conn.makefile("rb") as pipe:
                conn.settimeout(4)

                def request(kind):
                    size, actual, tag = unpack("<IBH", pipe.read(7))
                    assert actual == kind, (kind, actual)
                    return tag, pipe.read(size - 7)

                def reply(kind, tag, body):
                    conn.sendall(pack("<IBH", 7 + len(body), kind, tag) + body)

                tag, version = request(100)
                reply(101, tag, version)
                tag, _ = request(104)
                reply(105, tag, bytes(13))
                tag, walk = request(110)
                assert walk.endswith(b"console")
                reply(111, tag, pack("<H", 1) + bytes(13))
                tag, opened = request(112)
                fid, mode = unpack("<IB", opened)
                assert mode == 2
                reply(113, tag, bytes(13) + pack("<I", 4096))

                # Keep Tread outstanding until input has arrived on the same fid.
                read_tag, read = request(116)
                assert unpack_from("<IQ", read) == (fid, 0)
                child.stdin.write(b"hello\n")
                child.stdin.flush()
                write_tag, write = request(118)
                assert write_tag != read_tag
                assert write == pack("<IQI", fid, 0, 6) + b"hello\n"
                reply(119, write_tag, pack("<I", 6))
                reply(117, read_tag, pack("<I", 4) + b"a\r\nb")
                second_tag, read = request(116)
                assert unpack_from("<IQ", read) == (fid, 10)
                if end == "remote":
                    reply(117, second_tag, bytes(4))
                elif end == "local":
                    child.stdin.close()
                else:
                    child.stdin.write(b"\x12")
                    child.stdin.flush()
                assert child.wait(timeout=4) == 0
                data = child.stdout.read()
                assert data == (b"a\r\nb" if raw else b"a\nb"), data
        finally:
            if child.poll() is None:
                child.terminate()
            child.wait(timeout=4)
            child.stdin.close()
            child.stdout.close()


for preserve_cr in (False, True):
    for stop in ("remote", "local", "ctrl-r"):
        exercise(preserve_cr, stop)
print("9p con duplex input, CR filtering, EOF and Ctrl-R passed")
