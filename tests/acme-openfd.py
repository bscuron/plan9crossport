"""Exercise local openfd against a fresh, unnamed Acme test window."""
import array
import getpass
import os
import socket
import struct
import subprocess
import sys
import time

pack = struct.pack


def string(value):
    return pack("<H", len(value)) + value


def send(kind, tag, body):
    sock.sendall(pack("<IBH", 7 + len(body), kind, tag) + body)


def receive(kind, tag):
    size, actual, number = struct.unpack("<IBH", sock.recv(7, socket.MSG_WAITALL))
    data = sock.recv(size - 7, socket.MSG_WAITALL) if size > 7 else b""
    if (actual, number) != (kind, tag):
        raise AssertionError((actual, number, data, kind, tag))
    return data


def openfd(leaf, mode):
    # fsopenfd relinquishes the fid, so the next walk can reuse its number.
    send(110, 2, pack("<IIH", 1, 2, 2) + string(window) + string(leaf))
    receive(111, 2)
    send(98, 3, pack("<IB", 2, mode))
    reply = receive(99, 3)
    assert len(reply) == 21
    data, cmsgs, flags, _ = sock.recvmsg(1, socket.CMSG_SPACE(4))
    assert len(data) == 1 and not flags & socket.MSG_CTRUNC
    assert len(cmsgs) == 1 and cmsgs[0][:2] == (socket.SOL_SOCKET, socket.SCM_RIGHTS)
    return array.array("i", cmsgs[0][2])[0]


def client(op, path, data=b""):
    return subprocess.run([sys.argv[1], op, "acme/" + path], input=data, check=True,
                          stdout=subprocess.PIPE, timeout=5).stdout


window = client("read", "new/ctl").split()[0]
base = window.decode() + "/"
client("write", base + "body", b"abc")
with socket.socket(socket.AF_UNIX) as sock:
    sock.settimeout(5)
    sock.connect(os.path.join(os.environ["NAMESPACE"], "acme"))
    send(100, 65535, pack("<I", 8216) + string(b"9P2000"))
    receive(101, 65535)
    send(104, 1, pack("<II", 1, 0xffffffff) + string(getpass.getuser().encode()) + string(b""))
    receive(105, 1)
    with os.fdopen(openfd(b"body", 0), "rb") as body:
        assert body.read() == b"abc"
    with os.fdopen(openfd(b"body", 1), "wb") as body:
        body.write(" λ".encode())
    for _ in range(50):
        if client("read", base + "body") == "abc λ".encode():
            break
        time.sleep(.05)
    else:
        raise AssertionError("body append failed")
    client("write", base + "addr", b"#1,#3")
    client("write", base + "ctl", b"dot=addr")
    with os.fdopen(openfd(b"rdsel", 0), "rb") as selection:
        assert selection.read() == b"bc"
    with os.fdopen(openfd(b"wrsel", 1), "wb") as selection:
        selection.write("β".encode())
    for _ in range(50):
        if client("read", base + "body") == "aβ λ".encode():
            break
        time.sleep(.05)
    else:
        raise AssertionError("selection replacement failed")
    with socket.socket(fileno=openfd(b"event", 2)) as events:
        events.settimeout(5)
        client("write", base + "body", b"x")
        # Opening event can also produce tag edits as the file menu hides.
        with events.makefile("rb") as lines:
            assert any(line == b"EI4 5 0 1 x\n" for line in lines)
    held = openfd(b"body", 0)

with os.fdopen(held, "rb") as body:
    assert body.read() == "aβ λx".encode()
# The CLI receives descriptors from the same service on fresh connections.
assert client("readfd", base + "body") == "aβ λx".encode()
client("write", base + "addr", b"#1,#3")
client("write", base + "ctl", b"dot=addr")
client("writefd", base + "wrsel", "Ω!".encode())
for _ in range(50):
    if client("readfd", base + "body") == "aΩ!λx".encode():
        break
    time.sleep(.05)
else:
    raise AssertionError("9p writefd selection replacement failed")
client("write", base + "ctl", b"delete")
print("Acme openfd read, append, rdsel, wrsel, event and fid reuse passed")
