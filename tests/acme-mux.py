"""Exercise concurrent Acme reads on one 9P connection in tests/acme.sh."""
import getpass
import os
import socket
import struct
import subprocess
import sys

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


def read(fid, tag):
    send(116, tag, pack("<IQI", fid, 0, 512))


def flush(tag):
    send(108, 6, pack("<H", tag))
    receive(109, 6)


with socket.socket(socket.AF_UNIX) as sock:
    sock.settimeout(5)
    sock.connect(os.path.join(os.environ["NAMESPACE"], "acme"))
    send(100, 65535, pack("<I", 8216) + string(b"9P2000"))
    receive(101, 65535)
    send(104, 1, pack("<II", 1, 0xffffffff) + string(getpass.getuser().encode()) + string(b""))
    receive(105, 1)
    for fid, path in [(2, [b"log"]), (3, [b"index"]), (4, [b"1", b"event"])]:
        send(110, 2, pack("<IIH", 1, fid, len(path)) + b"".join(map(string, path)))
        receive(111, 2)
        send(112, 3, pack("<IB", fid, 0))
        receive(113, 3)

    # Opening event on a dirty file replaces "Undo Put |" with "|".
    # Drain that pair before issuing the deliberately blocked read.
    read(4, 11)
    events = receive(117, 11)[4:]
    if not events.startswith(b"Ed") or b"\nEi" not in events or not events.endswith(b" 1 |\n"):
        raise AssertionError(events)
    read(2, 4)
    read(4, 7)
    read(3, 5)
    receive(117, 5)
    flush(4)
    flush(7)
    # The next log entry must go to the surviving request only.
    read(2, 8)
    window = subprocess.check_output([sys.argv[1], "read", "acme/new/ctl"], timeout=5).split()[0]
    data = receive(117, 8)
    if not data[4:].startswith(window + b" new "):
        raise AssertionError(data)
    read(3, 9)
    receive(117, 9)
    # Disconnect with an outstanding event read.
    read(4, 10)
