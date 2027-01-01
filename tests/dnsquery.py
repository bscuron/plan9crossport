"""Compare the interactive DNS file protocol on a private namespace socket."""
import os
from pathlib import Path
import select
import socket
from struct import pack, unpack
import subprocess
import tempfile

original = [str(Path(os.environ.get("PLAN9", "../plan9port")) / "bin/dnsquery")]
port = [os.environ.get("NINE", "zig-out/bin/9"), "dnsquery"]


def exercise(cmd, service, fail=None):
    with tempfile.TemporaryDirectory() as ns, socket.socket(socket.AF_UNIX) as server:
        server.bind(str(Path(ns) / service))
        server.listen()
        server.settimeout(5)
        argv = [] if service == "dns" else ["-x" + service]
        with subprocess.Popen(cmd + argv, env=dict(os.environ, NAMESPACE=ns),
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as proc:
            visible = []
            writes = []
            setup = []
            conn, _ = server.accept()
            with conn, conn.makefile("rb") as pipe:
                conn.settimeout(5)
                proc.stdin.write(b"\nx\nalpha.test\n192.0.2.7\n2001:db8::1\nalpha.test mx\n"
                                 b"alpha.test mx\x00ignored\n7.2.0.192.in-addr.arpa ptr\nalpha.test ptr\nno-newline")
                proc.stdin.close()
                while header := pipe.read(7):
                    size, kind, tag = unpack("<IBH", header)
                    data = pipe.read(size - 7)
                    reply = kind + 1
                    if kind in (100, 104, 110, 112, 120):
                        # The username is host-specific. Compare the root
                        # and auth fids, then the entire walk and clunks.
                        setup.append((kind, data[:8] if kind == 104 else data))
                    if kind == fail:
                        reply, body = 107, b"\x04\x00nope"
                    elif kind == 110 and fail == "partial":
                        body = pack("<H", 0)
                    elif kind == 100:
                        body = data
                    elif kind == 104:
                        body = bytes(13)
                    elif kind == 110:
                        assert data.endswith(b"\x03\x00dns")
                        body = pack("<H", 1) + bytes(13)
                    elif kind == 112:
                        fid, mode = unpack("<IB", data)
                        assert mode == 2
                        body = bytes(13) + pack("<I", 4096)
                    elif kind == 120:
                        body = b""
                    elif kind == 118:
                        assert setup[-1] == (120, pack("<I", 0)), setup
                        assert data[:16] == pack("<IQI", fid, 0, len(data) - 16)
                        writes.append(data[16:])
                        if len(writes) == 2:
                            reply, body = 107, b"\x04\x00nope"
                        else:
                            body = pack("<I", len(data) - 16)
                    elif kind == 116:
                        num, offset, count = unpack("<IQI", data)
                        assert (num, count) == (fid, 1024)
                        if len(writes) == 1:
                            # Each earlier answer must already be on stdout
                            # before the service responds to the next read.
                            assert select.select([proc.stdout], [], [], 2)[0], offset
                            visible.append(os.read(proc.stdout.fileno(), 4096))
                        if len(writes) == 3:
                            reply, body = 107, b"\x04\x00read"
                        else:
                            chunk = {0: b"one", 3: b"two\x00end", 10: b""}[offset]
                            body = pack("<I", len(chunk)) + chunk
                    else:
                        raise AssertionError(kind)
                    conn.sendall(pack("<IBH", len(body) + 7, reply, tag) + body)
            assert proc.wait(timeout=5) == (0 if fail is None else 1)
            stderr = proc.stderr.read().replace(os.fsencode(original[0]) + b": ", b"dnsquery: ")
            return setup, writes, visible, proc.stdout.read(), stderr


for service in ("dns", "other"):
    expected = exercise(original, service)
    actual = exercise(port, service)
    assert expected == actual, (expected, actual)

for failure in (100, 104, 110, "partial", 112):
    expected = exercise(original, "dns", failure)
    actual = exercise(port, "dns", failure)
    assert expected == actual, (failure, expected, actual)


for args in (["-x"], ["unexpected"], ["-z"]):
    expected = subprocess.run(original + args, capture_output=True, timeout=5)
    actual = subprocess.run(port + args, capture_output=True, timeout=5)
    assert (actual.returncode, actual.stderr) == (expected.returncode, expected.stderr)
