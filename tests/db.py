"""Compare read-only db commands on generated data. Never execute the fixture."""
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile


def fixture():
    data = bytearray(8192 + 64)
    def put(offset, fmt, *args):
        struct.pack_into("<" + fmt, data, offset, *args)

    put(0, "16sHHIQQQIHHHHHH", b"\x7fELF\2\1\1", 2, 62, 1, 4096, 64, 0, 0, 64, 56, 2, 64, 0, 0)
    put(64, "IIQQQQQQ", 1, 5, 4096, 4096, 4096, 64, 64, 4096)
    put(120, "IIQQQQQQ", 1, 6, 8192, 8192, 8192, 64, 96, 4096)
    data[4096:4128] = bytes(range(32))
    data[8192:8208] = b"one\ntwo\0abc\0".ljust(16, b"\0")
    return data


commands = b"""$m
1+2*3=D
1+(2*3)=X
10#8=O
0x10+0o5+0t9=d
#41=c
1.5=X
5%0=D
~0=X
'Z'=C
0x44434241=S
7=3"hi;"X
10;20=D
0x1000?8b
0x1000?4x

^?2b
0x1000,2?X
0x1000?2x^x2+b
0x2000?8C
0x2000?s
0x1000,2/aXn
0x2000?YVZ
0x2040?X
0x1000?l #0302
0x1000?L #07060504
@0x1000=X
*0x1000=X
0?b
unknown=X
1+
0xf00d=D
$q
777=X
"""
bin_dir = Path(sys.argv[1] if len(sys.argv) > 1 else "zig-out/bin").resolve()
original = Path(os.environ["PLAN9"]).resolve() / "bin/db"
with tempfile.TemporaryDirectory() as temp:
    root = Path(temp)
    image = root / "fixture"
    image.write_bytes(fixture())

    def capture(argv, source=commands, path="fixture"):
        proc = subprocess.run([*argv, "-q", path], input=source, cwd=root, timeout=8,
                              check=True, capture_output=True)
        return proc.stdout, proc.stderr

    want = capture([original])
    for argv in [[bin_dir / "db"], [bin_dir / "9", "db"]]:
        got = capture(argv)
        if got != want:
            import difflib
            for expected, actual in zip(want, got):
                for row in difflib.ndiff([repr(line) for line in expected.splitlines(True)],
                                         [repr(line) for line in actual.splitlines(True)]):
                    if not row.startswith("  "):
                        print(row)
            raise AssertionError("db differs from reference")
        raw = root / "sample"
        raw.write_bytes(b"A\x01\t\n")
        got = capture(argv, b"0?4C\n0?w 0\n", "sample")
        assert b"A\\x01\\x09\\x0a" in got[0] and raw.read_bytes() == b"A\x01\t\n"
        assert image.read_bytes() == fixture()
