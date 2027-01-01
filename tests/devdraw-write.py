"""Check Twrdraw failures and recovery with the same stream on private X11."""
import os
from pathlib import Path
import runpy
import struct
import subprocess as sp

wire = runpy.run_path(str(Path(__file__).with_name("devdraw-queue.py")))
packet, string = wire["packet"], wire["string"]


def words(*values):
    return struct.pack("<" + "i" * len(values), *values)


def image(index, screen=0, chan=0x38, refresh=0):
    bounds = words(0, 0, 4, 4)
    return b"b" + struct.pack("<IIBIB", index, screen, refresh, chan, 0) + bounds * 2 + words(-1)


def exercise(server, env, cwd):
    requests = [packet(1, 14, string(b"100x100") + string(b"writeprobe"))]
    replies = [packet(1, 15)]

    def write(command, error=None):
        tag = len(requests) + 1
        requests.append(packet(tag, 22, string(command)))
        replies.append(packet(tag, 1, string(error.encode())) if error else
                       packet(tag, 23, struct.pack(">I", len(command))))

    short = "short draw message"
    unknown = "unknown id for draw image"
    screen = "unknown id for draw screen"
    argument = "bad argument in draw message"
    write(b"J")
    write(b"?", "bad draw command")
    write(b"q\x01z", "unknown query")
    write(b"q\x02d", short)
    for cmd in b"AbcdEeiloLpPrsxyY":
        write(bytes([cmd]) + words(99), short)
    write(b"f" + words(99), unknown)
    write(b"F" + words(99), screen)
    write(b"r" + words(99, 0, 0, 1, 1), unknown)
    outside = words(0, 0, 0, 101, 1)
    write(b"r" + outside, "readimage outside image")
    for cmd in (b"y", b"Y"):
        write(cmd + outside, "writeimage outside image")
        write(cmd + words(0, 0, 0, 2, 2), "bad writeimage call")
    write(b"L" + words(0, 0, 0, 1, 1, 0, 0, -1, 0, 0, 0), "negative line width")
    write(b"p" + words(0) + b"\0\0" + words(0, 0, -1, 0, 0, 0), "negative polygon line width")
    write(b"e" + words(0, 0, 0, 0, -1, 1, 1, 0, 0, 0, 0), "invalid ellipse semidiameter")
    write(b"E" + words(0, 0, 0, 0, 1, 1, -1, 0, 0, 0, 0), "negative ellipse thickness")
    write(image(1))
    write(image(1), "image id in use")
    write(b"i" + words(0, 1) + b"\0", "can't use display as font")
    write(b"i" + words(1, 4097) + b"\0", "bad font size (4096 chars max)")
    write(b"l" + words(1, 0) + bytes(28), "image not a font")
    write(b"s" + words(0, 0, 99) + bytes(34), unknown)
    write(b"s" + words(0, 0, 1) + bytes(34), "image not a font")
    write(b"i" + words(1, 1) + b"\0")
    write(b"s" + words(0, 0, 1) + bytes(32) + b"\1\0", short)
    write(b"x" + words(0, 0, 1) + bytes(32) + b"\1\0" + words(99, 0, 0), short)
    write(b"l" + words(1, 0) + b"\1\0" + bytes(26), "character index out of range")
    # The font cache is only four rows tall. Its stencil clips the
    # requested glyph even when the metrics extend beyond the image.
    write(b"l" + words(1, 0) + bytes(2) + words(0, 2, 4, 6, 0, 0) + bytes(2))
    # The copy at y=256 misses the cache, but FChar stores its top and
    # bottom as bytes, selecting rows 0 and 1 on the next text draw.
    write(image(9) + image(10))
    write(b"y" + words(1, 0, 0, 4, 4) + b"\xff" * 16)
    write(b"y" + words(9, 0, 0, 4, 4) + bytes(16))
    write(b"l" + words(1, 9) + bytes(2) + words(0, 256, 4, 258, 0, 0) + b"\0\4")
    write(b"s" + words(10, 9, 1, 0, 0, 0, 0, 4, 4, 0, 0) + b"\1\0\0\0")
    write(b"r" + words(10, 0, 0, 4, 4))
    tag = len(requests) + 1
    requests.append(packet(tag, 20, struct.pack(">I", 16)))
    replies.append(packet(tag, 21, string(bytes(8) + b"\xff" * 8)))
    write(b"n" + words(2) + b"\0", short)
    write(b"n" + words(2) + b"\1x", "no image with that name")
    publish = b"N" + words(1) + b"\1\1x"
    write(publish)
    write(publish, "image name in use")
    write(b"n" + words(2) + b"\1x")
    write(b"c" + words(2), short)
    write(b"c" + words(2) + bytes(17), "can't change repl/clipr of shared image")
    write(b"N" + words(2) + b"\1\1y", "image already has name")
    write(b"N" + words(0) + b"\0\1x", "wrong name for image")
    write(b"A" + words(0, 0, 1) + b"\0", argument)
    write(b"S" + words(0, 0), argument)
    write(b"S" + words(7, 0), screen)
    write(b"A" + words(7, 0, 1) + b"\0")
    write(b"A" + words(7, 99, 1) + b"\0", "screen id in use")
    write(b"S" + words(7, 0x38), "inconsistent chan")
    write(image(3, 7), "image parameters incompatibile with screen")
    write(image(3, 7, 0x68081828, 5), "unknown refresh method")
    write(image(3, 7, 0x68081828))
    write(b"i" + words(3, 1) + b"\0", "can't use window as font")
    write(b"t\1\1\0" + words(99), unknown)
    write(b"t\1\1\0" + words(1), "images are not windows")
    write(b"t\1\2\0" + words(99), short)
    write(image(4, 0, 0x68081828))
    write(b"A" + words(8, 4, 1) + b"\0")
    write(image(5, 8, 0x68081828))
    write(b"t\1\2\0" + words(3, 5), "images not on same screen")
    write(b"f" + words(5) + b"F" + words(8))
    write(b"t\1\1\0" + words(3))
    write(b"f" + words(3) + b"F" + words(7))
    # A bad command stops the batch, preserving earlier successful replies.
    write(b"q\x01d?q\x02dd", "bad draw command")
    tag = len(requests) + 1
    requests.append(packet(tag, 20, struct.pack(">I", 24)))
    replies.append(packet(tag, 21, string(b"        100 ")))
    actual = sp.check_output([server], input=b"".join(requests), cwd=cwd, env=env, timeout=10)
    failures = []
    for tag, expected in enumerate(replies, 1):
        n = int.from_bytes(actual[:4], "big")
        if actual[:n] != expected:
            failures.append((tag, requests[tag - 1][10:11], actual[10:n], expected[10:]))
        actual = actual[n:]
    if actual or failures:
        raise AssertionError((server, failures, len(actual)))


if __name__ == "__main__":
    plan9 = Path(os.environ["PLAN9"]).resolve()
    for server in (plan9 / "bin/devdraw", Path(os.environ.get("NINE", "zig-out/bin/9")).resolve().with_name("devdraw")):
        with wire["private_display"](plan9) as (screen, env, cwd):
            env["PLAN9_DISPLAY"] = "x11"
            exercise(server, env, cwd)
            print(server, "passed")
