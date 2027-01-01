"""Verify fortune's PID-seeded choices and index in disposable PLAN9 roots."""
import os
from pathlib import Path
import struct
import subprocess
import tempfile

reference = Path(os.environ.get("PLAN9", "../plan9port")).resolve() / "bin/fortune"
nine = Path(os.environ.get("NINE", "zig-out/bin/9")).absolute()


def lrand(pid):
    # lib9 generates a distinct sequence in each process. Verify both
    # implementations against their own seed instead of comparing PIDs.
    values = []
    for _ in range(627):
        pid = pid * 48271 % 2147483647
        values.append(pid)
    i = 0
    while True:
        x = (values[626 - i % 607] + values[626 - (i + 273) % 607]) & 0x7fffffff
        values[626 - (i + 273) % 607] = x
        yield x
        i += 1


def invoke(*args):
    with subprocess.Popen([*cmd, *args], cwd=root, env=dict(os.environ, PLAN9=root),
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE) as proc:
        out, err = proc.communicate(timeout=10)
        assert not err, (cmd, err)
        return out, proc.returncode, lrand(proc.pid)


for cmd in ((reference,), (nine, "fortune"), (nine.with_name("fortune"),)):
    with tempfile.TemporaryDirectory() as root:
        lib = Path(root, "lib")
        lib.mkdir()
        words = lib / "fortunes"
        index = lib / "fortunes.index"
        assert invoke()[:2] == (b"Misfortune!\n", 1)
        rows = [f"choice {i} 日\n".encode() for i in range(2401)]
        words.write_bytes(b"".join(rows) + b"unfinished")
        offsets = []
        pos = 0
        for row in rows:
            offsets.append(struct.pack("<I", pos))
            pos += len(row)
        for args in ((words,), ()):
            out, status, random = invoke(*args)
            selected = [row for i, row in enumerate(rows, 1) if next(random) % i == 0][-1]
            assert (out, status) == (selected, 0), (cmd, out, selected)
            assert index.exists() == (not args)
        assert index.read_bytes() == b"".join(offsets)

        # Equal mtimes keep the cached entries. The reference writes 4
        # bytes per offset, then steps by the native size of long.
        os.utime(words, (1000, 1000))
        os.utime(index, (1000, 1000))
        for _ in range(5):
            out, status, random = invoke()
            step = struct.calcsize("@l") // 4
            selected = rows[(next(random) % (len(rows) // step)) * step]
            assert (out, status) == (selected, 0), (cmd, out, selected)
        index.write_bytes(struct.pack("<I", pos + 200) * 2)
        assert invoke()[:2] == (b"Misfortune!\n", 0)

        # Force regeneration. NUL ends the displayed string but counts
        # towards the next byte offset. A full unterminated block stops it.
        words.write_bytes(b"same\0hidden\nsame\n" + b"x" * 8192 + b"\nignored\n")
        os.utime(index, (1000, 1000))
        assert invoke()[:2] == (b"same\n", 0)
        assert index.read_bytes() == struct.pack("<II", 0, 12)
        for data, expected in ((b"last", b"\n"), (b"bad\xff\n", b"bad\n"),
                               (b"a\x80z\n", "a�z\n".encode())):
            words.write_bytes(data)
            assert invoke(words, "ignored")[:2] == (expected, 0)
            assert index.read_bytes() == struct.pack("<II", 0, 12)
        if cmd != (reference,):
            # C divides by zero with an empty index.
            index.write_bytes(b"")
            assert invoke()[:2] == ("a�z\n".encode(), 0)
