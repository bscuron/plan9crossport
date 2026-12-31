"""Exercise 9p con, rdwr and write -l against a private Unix socket."""
import array
import os
from pathlib import Path
import socket
from struct import pack, unpack, unpack_from
import subprocess as sp
import sys
import tempfile

command = sys.argv[1:] or [os.environ.get("NINE", "zig-out/bin/9"), "9p"]


def records(child, fid, request, reply, rdwr):
    child.stdin.write(b"ab\x00cd\n\x00xyz\nend")
    child.stdin.close()
    # A failed read leaves offset zero. After each successful read, rdwr
    # writes from its end. Line-oriented operations continue after Rerror.
    for i, data in enumerate((b"ab", b"", b"end", None)):
        if rdwr:
            tag, read = request(116)
            assert unpack_from("<IQ", read) == (fid, 0)
            if i == 0:
                reply(107, tag, pack("<H", 4) + b"oops")
            else:
                reply(117, tag, pack("<I", 4) + b"text")
        if data is None:
            break
        tag, write = request(118)
        offset = 4 if rdwr and i > 0 else 0
        assert write == pack("<IQI", fid, offset, len(data)) + data
        if i == 0:
            reply(107, tag, pack("<H", 4) + b"nope")
        else:
            reply(119, tag, pack("<I", len(data)))
    tag, _ = request(120)
    reply(121, tag, b"")
    assert child.wait(timeout=4) == 0
    assert child.stdout.read() == (b"text\n" * 3 if rdwr else b"")
    assert child.stderr.read() == (b"read: oops\n" if rdwr else b"") + b"write: nope\n"


def exercise(args, end=None):
    with tempfile.TemporaryDirectory() as ns, socket.socket(socket.AF_UNIX) as server:
        server.bind(str(Path(ns) / "example"))
        server.listen(1)
        server.settimeout(4)
        child = sp.Popen(command + ["-n"] + args + ["example/console"],
                         env=dict(os.environ, NAMESPACE=ns), stdin=sp.PIPE, stdout=sp.PIPE, stderr=sp.PIPE)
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
                if args[0] in ("readfd", "writefd"):
                    tag, opened = request(98)
                    reading = args[0] == "readfd"
                    assert unpack("<IB", opened)[1] == (0 if reading else 17)
                    reply(99, tag, bytes(13) + pack("<II", 4096, 0))
                    payload = bytes(range(256)) * 23
                    peer, endpoint = socket.socketpair()
                    with peer, endpoint:
                        peer.settimeout(4)
                        fds = array.array("i", [endpoint.fileno()])
                        conn.sendmsg([b"\x00"], [(socket.SOL_SOCKET, socket.SCM_RIGHTS, fds)])
                        endpoint.close()
                        if reading:
                            peer.sendall(payload)
                            peer.shutdown(socket.SHUT_WR)
                            stdout, stderr = child.communicate(timeout=4)
                            assert stdout == payload
                        else:
                            stdout, stderr = child.communicate(input=payload, timeout=4)
                            with peer.makefile("rb") as body:
                                assert body.read() == payload
                    assert child.returncode == 0 and not stderr, stderr
                    return
                tag, opened = request(112)
                fid, mode = unpack("<IB", opened)
                assert mode == (17 if args[0] == 'write' else 2)
                reply(113, tag, bytes(13) + pack("<I", 4096))

                if args[0] != "con":
                    return records(child, fid, request, reply, args[0] == "rdwr")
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
                assert data == (b"a\r\nb" if "-r" in args else b"a\nb"), data
        finally:
            if child.poll() is None:
                child.terminate()
            child.wait(timeout=4)
            child.stdin.close()
            child.stdout.close()
            child.stderr.close()


for preserve_cr in (False, True):
    for stop in ("remote", "local", "ctrl-r"):
        exercise(["con", "-r"] if preserve_cr else ["con"], stop)
exercise(["rdwr"])
exercise(["write", "-l"])
exercise(["readfd"])
exercise(["writefd"])
print("9p con, rdwr, write -l, readfd and writefd passed")
