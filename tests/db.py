"""Compare read-only db commands on generated data. Never execute the fixture."""
import os
from pathlib import Path
import struct
import shutil
import subprocess
import sys
import tempfile


def fixture(symbols=False):
    data = bytearray(8192 + 64)

    def put(offset, fmt, *args):
        struct.pack_into("<" + fmt, data, offset, *args)

    put(0, "16sHHIQQQIHHHHHH", b"\x7fELF\2\1\1", 2, 62, 1, 4096, 64, 0, 0, 64, 56, 2, 64, 0, 0)
    put(64, "IIQQQQQQ", 1, 5, 4096, 4096, 4096, 64, 64, 4096)
    put(120, "IIQQQQQQ", 1, 6, 8192, 8192, 8192, 64, 96, 4096)
    data[4096:4128] = bytes(range(32))
    data[8192:8208] = b"one\ntwo\0abc\0".ljust(16, b"\0")
    if symbols:
        data.extend(bytes(512))
        put(40, "Q", 0x2100)
        put(60, "HH", 5, 4)

        def section(index, *fields):
            put(0x2100 + index * 64, "IIQQQQIIQQ", *fields)

        section(1, 1, 1, 6, 4096, 4096, 64, 0, 0, 1, 0)
        section(2, 7, 2, 0, 0, 0x2060, 72, 3, 1, 8, 24)
        section(3, 15, 3, 0, 0, 0x20b0, 16, 0, 0, 1, 0)
        section(4, 23, 3, 0, 0, 0x20c0, 38, 0, 0, 1, 0)
        put(0x2078, "IBBHQQ", 1, 18, 0, 1, 4096, 20)
        put(0x2090, "IBBHQQ", 6, 17, 0, 1, 8192, 16)
        put(0x20b0, "16s", b"\0main\0letters\0")
        put(0x20c0, "38s", b"\0.text\0.symtab\0.strtab\0.shstrtab\0")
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
?m
?m text
?m text 0
?m text 0 1
0x2040?X
0x1000?l #0302
0x1000?L #07060504
@0x1000=X
*0x1000=X
0?b
unknown=X
1+
0xf00d=D
0x1000?4f
0x1000?F
0x1020?f
0x1020?F
0x3f800000=f
0x3ff0000000000000=F
0.000014=f
#7f800000=f
#ffffffff=f
0x1=f
?m text 0x3000 0x3040 0x1000
$m
0x3000?4b
0x1000/4b
0x1000?4b
@0x3000=X
*0x1000=X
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

    (root / "symbols").write_bytes(fixture(symbols=True))
    symbol_input = b"$e\n$S\nmain=X\nmain+2?4b\nletters?8C\nletters+4=a\nmain+1=z\nmain+20=a\n$q\n"
    expected_symbols = capture([original], symbol_input, "symbols")
    assert b"main+0x2?" in expected_symbols[0] and b"letters?" in expected_symbols[0]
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
        assert capture(argv, symbol_input, "symbols") == expected_symbols
        raw = root / "sample"
        raw.write_bytes(b"A\x01\t\n")
        got = capture(argv, b"0?4C\n0?w 0\n", "sample")
        assert b"A\\x01\\x09\\x0a" in got[0] and raw.read_bytes() == b"A\x01\t\n"
        assert image.read_bytes() == fixture()

    if shutil.which("cc"):
        (root / "source.c").write_text("int marker(void) {\n    return 12;\n}\n"
                                       "int main(void) {\n    return marker();\n}\n")
        subprocess.run(["cc", "-g", "-gdwarf-4", "-o", "source", "source.c"],
                       cwd=root, timeout=30, check=True)
        if (root / "source").read_bytes().startswith(b"\x7fELF"):
            loc, err = capture([bin_dir / "db"], b"marker=z\nmain=z\n$q\n", "source")
            assert b"source.c:1\n" in loc and b"source.c:4\n" in loc, (loc, err)
