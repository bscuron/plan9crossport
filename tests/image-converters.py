"""Compare Plan 9 image converter diagnostics and byte streams."""
import os
from pathlib import Path
import subprocess as sp
import random
import tempfile
import zlib

source = Path(os.environ["PLAN9"]).resolve() / "bin"
ported = Path(os.environ.get("NINE", "zig-out/bin/9")).resolve().parent


def result(directory, fmt, args, data):
    # The C command leaves fields_set uninitialized. Set both fields explicitly.
    if fmt == "topng":
        args = ["-g1", "-cnote", *args]
    program = directory / fmt
    p = sp.run([program, *args], input=data, capture_output=True, cwd=cwd, timeout=5)
    output = p.stdout
    if fmt == "topng" and output:
        # The UTC timestamp and its CRC can change between processes.
        assert output[37:41] == b"tIME"
        output = output[:33] + output[52:]
    return p.returncode, output, p.stderr.replace(bytes(program), fmt.encode())


def check(fmt, args, data=b""):
    a, b = (result(directory, fmt, args, data) for directory in (source, ported))
    assert a == b, (fmt, args, data, a, b)


with tempfile.TemporaryDirectory() as cwd:
    def image(chan, data):
        return b"%11s %11d %11d %11d %11d " % (chan, 0, 0, 2, 1) + data

    good = image(b"k1", b"\x80")
    Path(cwd, "pic").write_bytes(good)
    for fmt in ("toppm", "topng", "togif"):
        check(fmt, ["missing"])
        check(fmt, ["pic/subfile"])
        for data in [b"", b"bad", b"compressed\n!", b"_" * 60, image(b"x8bad", b""), good[:-1]]:
            Path(cwd, "bad").write_bytes(data)
            check(fmt, [], data)
            check(fmt, ["bad"])
        check(fmt, [], good)
        check(fmt, ["-c", "note", "pic"])
        check(fmt, [], image(b"x8r8g8b8", b"\xff\0\0\0\0\0\xff\0"))

    for args in [["-tg2.2tail"], ["-ttcabc"], ["-g", "-2.2"], ["-g0"], ["pic", "ignored"]]:
        check("topng", args, good)
    for args in [["-d0100ms"], ["-t0xff"], ["-d+1"], ["-l0x10", "pic"],
                 ["pic", "-d23ms", "pic"], ["--", "pic", "-d", "20", "pic"],
                 ["pic", "-c", "ignored", "pic"], ["pic", "missing"]]:
        check("togif", args, good)

    # Three rows with a negative origin and partial bytes at both edges.
    # These exercise memimagedraw's conversion of sparse channels and
    # packed samples, including indexed alpha and the GIF RGBV mapping.
    for channel, depth in [(b"k1", 1), (b"k2", 2), (b"k4", 4), (b"m8", 8),
                           (b"r8", 8), (b"g8", 8), (b"b8", 8), (b"r3g3b2", 8),
                           (b"r5g6b5", 16), (b"m8a8", 16), (b"k8a8", 16),
                           (b"b8g8r8", 24), (b"r8g8b8a8", 32), (b"a8r8g8b8", 32)]:
        row = (6 * depth + 7) // 8 - (-3 * depth // 8)
        data = b"%11s %11d %11d %11d %11d " % (channel, -3, 2, 6, 5)
        data += bytes((i * 53 + 19) % 256 for i in range(3 * row))
        for fmt in ("toppm", "topng", "togif"):
            check(fmt, [], data)

    # Larger inputs cross both GIF code-table resets and PNG IDAT boundaries.
    # Deflate can split blocks differently, so compare inflated scanlines.
    data = b"%11s %11d %11d %11d %11d " % (b"r8g8b8", 0, 0, 150, 64)
    data += random.Random(23).randbytes(150 * 64 * 3)
    check("togif", [], data)

    def rows(directory):
        status, png, err = result(directory, "topng", [], data)
        assert status == 0 and not err
        pos = 8  # skip PNG signature
        blocks = []
        while pos < len(png):
            n = int.from_bytes(png[pos:pos+4], "big")
            tag = png[pos+4:pos+8]
            payload = png[pos+8:pos+8+n]
            assert zlib.crc32(tag + payload) == int.from_bytes(png[pos+8+n:pos+12+n], "big")
            if tag == b"IDAT":
                blocks.append(payload)
            pos += 12 + n
        assert len(blocks) > 1
        return zlib.decompress(b"".join(blocks))

    assert rows(source) == rows(ported)

    # readppm.c scans decimal digits rather than whitespace-separated
    # tokens. Only one separator after the header is consumed in raw mode.
    for data in [
        b"P1;;5/1^2,1,0,2,1,0,1",
        b"P1 3 1 1 # 1 ignored\n0x1",
        b"P2 2x1 (3): 4,-5",
        b"P2 2 1 100000 30000 70000",
        b"P3#header\n2,1,10#max\n11,2;5 20,0,1",
        b"P4 5x2#rows\n\x55\xaa",
        b"P5 2 1 10#text\n\xff\x01",
        b"P5 3 1 255 \n# ",
        b"P6 1 1 3\n\x04\x05\x06",
        b"P6 1x1 255#abc\n#\x00\xff",
        b"P2 1 1 5 x",
        b"P1 3 1 10#truncated",
        b"P6 1 1 255#truncated",
        b"P3 1 1 0 1 2 3",
    ]:
        for flags in ("-9k", "-3", "-9"):
            check("ppm", [flags], data)
