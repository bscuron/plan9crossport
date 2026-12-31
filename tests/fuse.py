"""Exercise the FUSE kernel ABI on stdin/stdout, without mounting anything."""
import os
from pathlib import Path
import struct
import subprocess
import tempfile
import time

nine = Path(os.environ.get("NINE", "zig-out/bin/9")).absolute()
pack = struct.pack

def exercise(server):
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

    init = request(26, 0, pack("<IIII", 7, 38, 0, 0))
    assert len(init) == 64 and init[:8] == pack("<II", 7, 23)
    assert len(request(3)) == 104
    entry = request(9, 1, pack("<II", 0o755, 0) + b"dir\0")
    folder = number_at(entry)
    assert len(entry) == 128 and folder > 1
    opened = request(35, folder, pack("<IIII", 2, 0o644, 0, 0) + b"data\0")
    assert len(opened) == 144
    file, fh = number_at(opened), number_at(opened, 128)
    payload = bytes(range(256)) * 80
    io = pack("<QQIIQQ", fh, 0, len(payload), 0, 0, 0)
    assert number_at(request(16, file, io + payload)) == len(payload)
    assert number_at(request(3, file), 24) == len(payload)
    assert request(15, file, io) == payload
    assert number_at(request(1, folder, b"data\0")) == file
    request(18, file, pack("<QQQ", fh, 0, 0))
    dh = number_at(request(27, folder, bytes(8)))
    entries = request(28, folder, pack("<QQIIQQ", dh, 0, 8192, 0, 0, 0))
    assert entries[24:28] == b"data", entries
    assert not request(28, folder, pack("<QQIIQQ", dh, number_at(entries,8),8192,0,0,0))
    request(29, folder, pack("<QQQ", dh, 0, 0))
    new = number_at(request(14, file, bytes(8)))
    request(2, file, pack("<Q", 2))
    assert request(15, file, pack("<QQIIQQ", new, 33, 20, 0, 0, 0)) == payload[33:53]
    request(18, file, pack("<QQQ", new, 0, 0))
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
