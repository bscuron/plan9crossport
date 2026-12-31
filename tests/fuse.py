"""Exercise the FUSE kernel ABI on stdin/stdout, without mounting anything."""
import os
from pathlib import Path
import socket
import struct
import sys
import subprocess
import tempfile
import time

nine = Path(os.environ.get("NINE", "zig-out/bin/9")).absolute()
pack = struct.pack

def exercise(server, reference=False):
    number = 0
    def request(op, inode=1, body=b"", status=0):
        nonlocal number
        number += 1
        header = pack("<IIQQIIII", 40 + len(body), op, number, inode, 0, 0, 0, 0)
        server.stdin.write(header + body)
        server.stdin.flush()
        if op in (2, 42):
            return
        n, err, unique = struct.unpack("<IiQ", server.stdout.read(16))
        assert unique == number and err == status, (op, unique, number, err, status)
        return server.stdout.read(n-16)

    def number_at(data, pos=0):
        return struct.unpack_from("<Q", data, pos)[0]

    def setattr_in(mask, handle=0, size=0, mode=0):
        return pack("<II6Q8I", mask, 0, handle, size, 0, 17, 19, 0,
                    0, 0, 0, mode, 0, 0, 0, 0)

    init = request(26, 0, pack("<IIII", 7, 38, 0, 0))
    assert len(init) == 64 and init[:8] == pack("<II", 7, 23)
    assert len(request(3)) == 104
    entry = request(9, 1, pack("<II", 0o755, 0) + b"dir\0")
    folder = number_at(entry)
    assert len(entry) == 128 and folder > 1
    opened = request(35, folder, pack("<IIII", 2, 0o644, 0, 0) + b"data\0")
    assert len(opened) == 144
    file, fh = number_at(opened), number_at(opened, 128)
    assert request(17) == bytes(80)
    request(27, file, bytes(8), status=-20)
    request(14, folder, pack("<II", 1, 0), status=-21)
    request(14, 0xdead, bytes(8), status=-116)
    request(34, file, pack("<II", 8, 0), status=-22)
    request(34, 0xdead, bytes(8), status=-116)
    for mask in range(8):
        request(34, folder, pack("<II", mask, 0))
        request(34, file, pack("<II", mask, 0), status=-13 if mask in (1, 5) else 0)
    payload = bytes(range(256)) * 80
    io = pack("<QQIIQQ", fh, 0, len(payload), 0, 0, 0)
    assert number_at(request(16, file, io + payload)) == len(payload)
    assert number_at(request(3, file), 24) == len(payload)
    assert request(15, file, io) == payload
    assert number_at(request(1, folder, b"data\0")) == file
    # A partial Twstat must leave every unspecified field unchanged.
    request(4, file, bytes(87), status=-22)
    request(4, file, setattr_in(2 | 8), status=-1)
    request(4, file, setattr_in(64, 0xdead), status=-116)
    request(4, 0xdead, setattr_in(1), status=-116)
    attr = request(4, file, setattr_in(1, mode=0o100640))
    assert len(attr) == 104 and number_at(attr, 24) == len(payload)
    assert struct.unpack_from("<I", attr, 76)[0] == 0o100640
    assert not request(20, file, pack("<QII", fh, 0, 0))
    request(20, file, pack("<QII", 0xdead, 0, 0), status=-116)
    assert request(15, file, io) == payload
    request(12, folder, pack("<Q", folder) + b"data\0some/other\0", status=-2)
    request(12, folder, pack("<Q", 1) + b"data\0other\0", status=-18)
    request(12, folder, pack("<Q", folder) + b"data\0missing", status=-22)
    request(12, folder, pack("<Q", folder) + b"data\0new\0")
    request(1, folder, b"data\0", status=-2)
    assert number_at(request(1, folder, b"new\0")) == file
    assert request(15, file, io) == payload
    attr = request(4, file, setattr_in(64 | 8, fh, 75))
    assert number_at(attr, 24) == 75 and request(15, file, io) == payload[:75]
    request(12, folder, pack("<Q", folder) + b"new\0data\0")
    request(18, file, pack("<QQQ", fh, 0, 0))
    dh = number_at(request(27, folder, bytes(8)))
    entries = request(28, folder, pack("<QQIIQQ", dh, 0, 8192, 0, 0, 0))
    assert entries[24:28] == b"data", entries
    assert not request(28, folder, pack("<QQIIQQ", dh, number_at(entries,8),8192,0,0,0))
    request(30, folder, pack("<QII", dh, 0, 0))
    request(29, folder, pack("<QQQ", dh, 0, 0))
    new = number_at(request(14, file, bytes(8)))
    request(2, file, pack("<Q", 3))
    assert request(15, file, pack("<QQIIQQ", new, 33, 20, 0, 0, 0)) == payload[33:53]
    request(4, file, setattr_in(8), status=-116)
    assert number_at(request(4, file, setattr_in(64 | 8, new, 82)), 24) == 82
    assert request(15, file, pack("<QQIIQQ", new, 75, 7, 0, 0, 0)) == bytes(7)
    request(18, file, pack("<QQQ", new, 0, 0))
    file = number_at(request(1, folder, b"data\0"))
    # Some LP64 plan9port ramfs builds treat an unchanged 32-bit mode
    # as all permission bits, including DMAPPEND. Restore it for OTRUNC.
    mode = struct.unpack_from("<I", request(3, file), 76)[0]
    if reference and mode != 0o100640:
        print("reference ramfs changed mode after partial wstat, restoring 0640")
        request(4, file, setattr_in(1, mode=0o100640))
    else:
        assert mode == 0o100640, oct(mode)
    assert number_at(request(4, file, setattr_in(8)), 24) == 0
    request(10, folder, b"data\0")
    request(1, folder, b"data\0", status=-2)
    request(11, 1, b"dir\0")
    request(38, 0)
    assert server.wait(timeout=5) == 0

with tempfile.TemporaryDirectory() as ns:
    env = dict(os.environ, NAMESPACE=ns)
    ram = subprocess.Popen([nine, "ramfs"], env=env)
    try:
        sock = Path(ns) / "ramfs"
        for _ in range(100):
            if sock.is_socket():
                break
            time.sleep(.03)
        bridge = subprocess.Popen([nine, "9pfuse", sock, "-"], env=env,
                                  stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        try:
            exercise(bridge)
        finally:
            if bridge.poll() is None:
                bridge.terminate()
            bridge.wait()
    finally:
        ram.terminate()
        ram.wait()

if "--reference" in sys.argv:
    with tempfile.TemporaryDirectory() as ns, socket.socket(socket.AF_UNIX) as listener:
        sock = os.path.join(ns, "ramfs")
        listener.bind(sock)
        listener.listen(1)
        listener.settimeout(5)
        bridge = subprocess.Popen([nine, "9pfuse", sock, "-"], stdin=subprocess.PIPE,
                                  stdout=subprocess.PIPE)
        try:
            with listener.accept()[0] as conn:
                # ramfs -i forks and serves the accepted socket until EOF.
                subprocess.run([Path(os.environ["PLAN9"]) / "bin/ramfs", "-i"],
                               stdin=conn, stdout=conn, check=True, timeout=5)
            exercise(bridge, reference=True)
        finally:
            if bridge.poll() is None:
                bridge.terminate()
            bridge.wait()
