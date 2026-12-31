"""Exercise simultaneous port reads and writes with one local 9P session."""
import getpass
import os
from pathlib import Path
import socket
import struct
import subprocess as sp
import sys
import tempfile
import time

pack = struct.pack


def string(value):
    return pack("<H", len(value)) + value


def request(kind, tag, body):
    sock.sendall(pack("<IBH", 7+len(body), kind, tag) + body)


def receive():
    size, kind, tag = struct.unpack("<IBH", sock.recv(7, socket.MSG_WAITALL))
    data = sock.recv(size-7, socket.MSG_WAITALL) if size > 7 else b""
    if kind == 107:
        raise RuntimeError(data)
    return kind, tag, data


def rpc(kind, tag, body):
    request(kind, tag, body)
    actual, received, data = receive()
    if (actual, received) != (kind+1, tag):
        raise AssertionError((actual, received, data))
    return data


def read(fid, tag, size=512):
    request(116, tag, pack("<IQI", fid, 0, size))


def deliver(fid, tag, port, payload):
    message = b"Mail\n"+port+b"\n\ntext\n\n"+str(len(payload)).encode()+b"\n"+payload
    request(118, tag, pack("<IQI", fid, 0, len(message))+message)
    return message


def responses(*expected):
    actual = [receive() for _ in expected]
    if sorted(actual) != sorted(expected):
        raise AssertionError((actual, expected))


def data(bytes_):
    return pack("<I", len(bytes_))+bytes_


root = Path(sys.argv[1]).resolve()
with tempfile.TemporaryDirectory() as tmp, socket.socket(socket.AF_UNIX) as sock:
    ns = Path(tmp) / "ns"
    ns.mkdir(mode=0o700)
    rules = Path(tmp) / "rules"
    rules.write_text("plumb to showmail\n\nplumb to image\n")
    env = dict(HOME=tmp, home=tmp, PLAN9=str(root), USER=getpass.getuser(),
               NAMESPACE=str(ns), PATH=str(root / "bin") + os.pathsep + os.environ["PATH"])
    plumber = sp.Popen([root / "bin/plumber", "-f", "-p", rules], env=env, cwd=tmp)
    try:
        sock.settimeout(3)
        for _ in range(100):
            if (ns / "plumb").is_socket():
                break
            time.sleep(.05)
        sock.connect(str(ns / "plumb"))
        rpc(100, 65535, pack("<I", 8216) + string(b"9P2000"))
        rpc(104, 1, pack("<II", 1, 0xffffffff) + string(env["USER"].encode()) + string(b""))
        for args, status, diagnostic in [
            (["test"], 1, "couldn't find destination for message"),
            (["-d", "missing", "test"], 0, ""),
            (["-d", "image", "test"], 1, "no start action for plumb message"),
        ]:
            client = sp.run([root / "bin/plumb", *args], cwd=tmp, env=env,
                            capture_output=True, timeout=4, text=True)
            expected = f"plumb: can't send message: {diagnostic}\n" if diagnostic else ""
            if (client.returncode, client.stderr) != (status, expected):
                raise AssertionError((args, client.returncode, client.stderr))
        for fid, path in [(2, b"showmail"), (3, b"image"), (4, b"send")]:
            rpc(110, 2, pack("<IIH", 1, fid, 1) + string(path))
            rpc(112, 3, pack("<IB", fid, int(fid == 4)))

        read(2, 10)
        read(3, 11)
        rpc(108, 12, pack("<H", 10))
        read(2, 13)
        msg = deliver(4, 14, b"showmail", b"Mail/mbox/2")
        responses((117, 13, data(msg)), (119, 14, pack("<I", len(msg))))
        msg = deliver(4, 15, b"image", b"Mail/mbox/2/2/body.png")
        responses((117, 11, data(msg)), (119, 15, pack("<I", len(msg))))
        read(2, 16, 8)
        msg = deliver(4, 18, b"showmail", b"Mail/mbox/1")
        responses((117, 16, data(msg[:8])), (119, 18, pack("<I", len(msg))))
        read(2, 17)
        responses((117, 17, data(msg[8:])))
        print("Concurrent private plumber subscriptions, flush, send and split reads passed")

        def walk_rules(fid):
            rpc(110, 2, pack("<IIH", 1, fid, 1) + string(b"rules"))

        def rules_text():
            walk_rules(9)
            rpc(112, 3, pack("<IB", 9, 0))
            read(9, 4, 5000)
            contents = receive()[2][4:]
            rpc(120, 5, pack("<I", 9))
            return contents

        def write_rules(fid, content):
            rpc(118, 11, pack("<IQI", fid, 0, len(content)) + content)

        walk_rules(10)
        rpc(112, 7, pack("<IB", 10, 1))
        walk_rules(11)
        try:
            rpc(112, 8, pack("<IB", 11, 2))
        except RuntimeError as error:
            if b"file already open" not in error.args[0]:
                raise
        else:
            raise AssertionError("concurrent rules writers")
        write_rules(10, b"x = image\n\ntype is text\nplumb to next\n")
        prefix = (b"plan9=" + os.fsencode(root) + b"\n\nx=image\n\n"
                  b"plumb to showmail\nplumb to image\n")
        if rules_text() != prefix + b"\n":
            raise AssertionError("partial rule published before close")
        rpc(120, 12, pack("<I", 10))
        prefix += b"plumb to next\n"
        if rules_text() != prefix + b"\ntype\tis\ttext\nplumb\tto\tnext\n\n":
            raise AssertionError("incomplete rules after close")
        read(3, 21)
        rpc(112, 8, pack("<IB", 11, 17))
        if rules_text() != prefix + b"\n":
            raise AssertionError("truncate did not retain ports and variables")
        write_rules(11, b"data is demo\nplumb to im")
        write_rules(11, b"age\n\n")
        if rules_text() != prefix + b"\ndata\tis\tdemo\nplumb\tto\timage\n\n":
            raise AssertionError("fragmented rule was not installed")
        rpc(120, 12, pack("<I", 11))
        sent = deliver(4, 22, b"", b"demo")
        routed = sent.replace(b"Mail\n\n", b"Mail\nimage\n", 1)
        responses((117, 21, data(routed)), (119, 22, pack("<I", len(sent))))
        print("Live rules, exclusive writes and port retention passed")

        # All rules are private. Only a fixed local recorder may run.
        recorder = Path(tmp) / "capture"
        recorder.write_text('#!/bin/sh\nprintf "%s\\n" "$@" > "$HOME/record.$1"\n')
        recorder.chmod(0o700)
        walk_rules(12)
        rpc(112, 8, pack("<IB", 12, 1))
        write_rules(12, (f"data is 'launch local'\nplumb start {recorder} one 'two words' $data\n\n"
                         f"data matches 'hold (.*)'\nplumb to capture\n"
                         f"plumb client {recorder} two $1\n\n").encode())
        rpc(120, 12, pack("<I", 12))

        def run_rule(request, file, expected):
            msg = deliver(4, 23, b"", request)
            responses((119, 23, pack("<I", len(msg))))
            for _ in range(80):
                if file.exists() and file.read_bytes() == expected:
                    return
                time.sleep(.05)
            raise AssertionError((file, expected, file.read_bytes() if file.exists() else None))

        run_rule(b"launch local", Path(tmp)/"record.one", b"one\ntwo words\nlaunch local\n")
        run_rule(b"hold local data", Path(tmp)/"record.two", b"two\nlocal data\n")
        rpc(110, 2, pack("<IIH", 1, 15, 1) + string(b"capture"))
        rpc(112, 3, pack("<IB", 15, 0))
        read(15, 24)
        responses((117, 24, data(b"Mail\ncapture\n\ntext\n\n15\nhold local data")))
        print("Local start arguments and held client delivery passed")

        walk_rules(22)
        rpc(112, 8, pack("<IB", 22, 1))
        write_rules(22, b"data matches '([a-z]+)'\nattr add word=$1\nplumb to click\n\n")
        rpc(120, 12, pack("<I", 22))
        rpc(110, 2, pack("<IIH", 1, 23, 1) + string(b"click"))
        rpc(112, 3, pack("<IB", 23, 0))
        read(23, 25)
        clicked = b"acme\n\n/tmp\ntext\nold=keep click=8\n10\nleft,right"
        request(118, 26, pack("<IQI", 4, 0, len(clicked)) + clicked)
        result = b"acme\nclick\n/tmp\ntext\nold=keep word=right\n5\nright"
        responses((117, 25, data(result)), (119, 26, pack("<I", len(clicked))))
        print("Click capture and attribute rewriting passed")

        if hasattr(socket, "SCM_RIGHTS"):
            def openfd(leaf, mode):
                rpc(110, 2, pack("<IIH", 1, 20, 1) + string(leaf))
                reply = rpc(98, 3, pack("<IB", 20, mode))
                byte, ancillary, flags, _ = sock.recvmsg(1, socket.CMSG_SPACE(4))
                if len(reply) != 21 or len(byte) != 1 or flags & socket.MSG_CTRUNC:
                    raise AssertionError("incomplete Ropenfd")
                if len(ancillary) != 1 or ancillary[0][:2] != (socket.SOL_SOCKET, socket.SCM_RIGHTS):
                    raise AssertionError("missing local descriptor")
                return struct.unpack_from("i", ancillary[0][2])[0]

            with os.fdopen(openfd(b"rules", 0), "rb") as rules_file:
                if rules_file.read() != rules_text():
                    raise AssertionError("rules via openfd")
            with socket.socket(fileno=openfd(b"image", 0)) as reader, \
                    socket.socket(fileno=openfd(b"send", 1)) as sender:
                reader.settimeout(4)
                # The descriptors outlive the 9P session and reuse fid 20.
                sock.close()
                sender.sendall(sent)
                if reader.recv(len(routed), socket.MSG_WAITALL) != routed:
                    raise AssertionError("plumber openfd delivery")
            print("Plumber local descriptor read, write and fid reuse passed")
    finally:
        plumber.terminate()
        plumber.wait(timeout=4)
