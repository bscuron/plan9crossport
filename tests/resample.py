"""Compare resample on native Plan 9 images, including sub-byte origins."""
import os
from pathlib import Path
import random
import subprocess

ref = Path(os.getenv("PLAN9", "../plan9port")).resolve() / "bin/resample"
nine = Path(os.getenv("NINE", "zig-out/bin/9")).absolute()
commands = ((ref,), (nine, "resample"), (nine.with_name("resample"),))


def image(channel, w=9, h=3, x=-1, y=-3):
    depth = sum(map(int, channel[1::2]))
    stride = ((x + w) * depth + 7) // 8 - x * depth // 8
    header = "%11s %11d %11d %11d %11d " % (channel, x, y, x + w, y + h)
    return header.encode() + random.Random(4).randbytes(stride * h)


def pixels(data, port):
    # Small fixtures fit in one compressed block. Decode it to compare
    # individual lanes without relying on C's uninitialized storage.
    header = data[:71]
    channel, _, _, width, height = header[11:].split()
    width, height = int(width), int(height)
    assert header.startswith(b"compressed\n") and int(data[71:83]) == height
    assert int(data[83:95]) == len(data) - 95
    encoded = iter(data[95:])
    rowdata = bytearray()
    for code in encoded:
        if code >= 128:
            for _ in range(code - 127):
                rowdata.append(next(encoded))
        else:
            offset = 1 + next(encoded) + ((code & 3) << 8)
            for _ in range((code >> 2) + 3):
                rowdata.append(rowdata[-offset])
    depth = sum(map(int, channel.decode()[1::2]))
    stride = (width * depth + 7) // 8
    assert len(rowdata) == stride * height
    if channel == b"x8r8g8b8":
        # Only the reference leaves blue undefined. Identity preservation
        # in the port is checked by the Zig unit test.
        rowdata[::4] = bytes(width * height)
    unused = -(width * depth) % 8
    if unused:
        mask = (1 << unused) - 1
        for i in range(stride - 1, len(rowdata), stride):
            if port:
                assert not rowdata[i] & mask
            rowdata[i] &= ~mask
    return header + rowdata


def compare(data, *args):
    for cmd in commands:
        p = subprocess.run([*cmd, *args], input=data, capture_output=True, timeout=5)
        err = p.stderr.replace(os.fsencode(cmd[0]) + b":", b"resample:")
        output = pixels(p.stdout, cmd != commands[0]) if p.stdout else b""
        result = p.returncode, err, output
        if cmd == commands[0]:
            expected = result
        else:
            assert result == expected, (cmd, args, data[:60], expected, result)


for channel in ("k1", "k2", "k4", "k8", "m8", "x1r5g5b5", "r5g6b5", "r8g8b8",
                "r8g8b8a8", "a8r8g8b8", "x8r8g8b8", "k8a8", "b8g8r8"):
    compare(image(channel), "-x9")
    compare(image(channel), "-x8", "-y4")
    compare(image(channel, x=3), "-x11", "-y3")
for args in ((), ("-x1%",), ("-x1",), ("-a0x4",), ("-a010",), ("-a08",),
             ("-a--4",), ("-x+5junk",), ("-a5.4",), ("-x3", "-a4"),
             ("-x3", "no-such-resample-image"), ("-x3", ".")):
    compare(image("k8"), *args)
for malformed in (b"", b"compressed\n", b"!" * 59, b"!" * 60, b" " * 60, image("z8")):
    compare(malformed, "-x3")

# readmemimage reports the count in its current whole-scanline chunk.
for data in (image("k1"), image("k8"), image("r8g8b8", w=11000, h=2),
             image("m8", w=7000, h=6)):
    for stop in (60, 61, len(data) - 1):
        compare(data[:stop], "-x3")
header = b"compressed\n" + image("k8")[:60]
for block in (b"", b" " * 23, b"%11d %11d " % (-4, 4), b"%11d %11d " % (1, 4),
              b"%11d %11d " % (0, 0), b"%11d %11d " % (0, 6001),
              b"%11d %11d abc" % (0, 4)):
    compare(header + block, "-x3")
