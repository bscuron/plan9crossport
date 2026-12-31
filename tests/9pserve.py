"""Verify openfd over a Unix-only 9pserve bridge to a disposable ramfs."""
import array
import getpass
import os
import socket
from struct import pack, unpack
from pathlib import Path
import subprocess as sp
import sys
import tempfile
import time

nine = str(Path(os.environ.get("NINE", "zig-out/bin/9")).resolve())
server = [sys.argv[1]] if len(sys.argv) > 1 else [nine, "9pserve"]
client = [sys.argv[2]] if len(sys.argv) > 2 else [nine, "9p"]


def transferred(path):
    with socket.socket(socket.AF_UNIX) as channel:
        channel.settimeout(4)
        channel.connect(str(path))

        def call(kind, body):
            tag = 65535 if kind == 100 else 1
            channel.sendall(pack("<IBH", 7 + len(body), kind, tag) + body)
            size, response, reply = unpack("<IBH", channel.recv(7, socket.MSG_WAITALL))
            data = channel.recv(size - 7, socket.MSG_WAITALL)
            assert reply == tag and response == kind + 1, (response, data)

        user = getpass.getuser().encode()
        call(100, pack("<IH", 8192, 6) + b"9P2000")
        call(104, pack("<IIH", 1, 0xffffffff, len(user)) + user + bytes(2))
        walk = pack("<IIHH", 1, 2, 1, 4) + b"file"
        call(110, walk)
        call(98, pack("<IB", 2, 0))
        _, controls, flags, _ = channel.recvmsg(1, socket.CMSG_SPACE(4))
        assert not flags & socket.MSG_CTRUNC
        assert len(controls) == 1 and controls[0][:2] == (socket.SOL_SOCKET, socket.SCM_RIGHTS)
        stream = socket.socket(fileno=array.array("i", controls[0][2])[0])
        stream.settimeout(5)
        # The descriptor now owns this file, so the old fid can be reused.
        call(110, walk)
    with stream, stream.makefile("rb") as body:
        return body.read()


def exercise(use_srv):
    with tempfile.TemporaryDirectory() as tmp:
        env = dict(os.environ, NAMESPACE=tmp, HOME=tmp)
        ns = Path(tmp)
        workers = []

        def start(argv, name):
            workers.append(sp.Popen(argv, cwd=tmp, env=env, stdin=sp.DEVNULL))
            for _ in range(100):
                if (ns / name).is_socket():
                    return
                time.sleep(.05)
            raise RuntimeError(f"{name} did not start")

        def request(op, path, data=b""):
            return sp.run(client + [op, path], env=env, cwd=tmp, input=data, stdout=sp.PIPE,
                          check=True, timeout=5).stdout

        try:
            start([nine, "ramfs"], "ramfs")
            if use_srv:
                srv = [sys.argv[1]] if len(sys.argv) > 1 else [nine, "srv"]
                start(srv + [f"unix!{ns}/ramfs", "proxy"], "proxy")
            else:
                (ns / "proxy.log").write_text("old service log")
                start(server + ["-lvvc", f"unix!{ns}/ramfs", f"unix!{ns}/proxy"], "proxy")
            payload = bytes(range(256)) * 73
            request("write", "ramfs/file", payload)
            assert request("readfd", "proxy/file") == payload
            assert transferred(ns / "proxy") == payload
            # Closing the 9P transport must leave the transferred fid alive
            # until the descriptor has drained and the final write completes.
            changed = payload[::-1] + b"more"
            request("writefd", "proxy/file", changed)
            for _ in range(60):
                if request("read", "ramfs/file") == changed:
                    break
                time.sleep(.05)
            else:
                raise AssertionError("writefd lost data")
            assert request("readfd", "proxy/file") == changed
            assert request("read", "proxy/file") == changed
            if not use_srv:
                log = (ns / "proxy.log").read_bytes()
                assert b"old service log" not in log
                for event in (b"9pserve running", b"incoming call", b"Topenfd", b"Tread", b"Twrite"):
                    assert event in log, event
        finally:
            for child in workers:
                if child.poll() is None:
                    child.terminate()
                child.wait(timeout=5)


if len(sys.argv) == 1:
    exercise(False)
    exercise(True)
else:
    exercise(Path(sys.argv[1]).name.endswith("srv"))
print("9P bridge openfd descriptor reads and writes passed")
