"""Check image zero attachment, release, reuse and display pixel lifetime."""
import os
from pathlib import Path
import runpy
import struct
import subprocess as sp

draw = runpy.run_path(str(Path(__file__).with_name("devdraw-write.py")))
packet, string, words, image = (draw[k] for k in ("packet", "string", "words", "image"))


def exercise(server, env, cwd):
    requests = [packet(1, 14, string(b"128x96") + string(b"attachprobe"))]
    replies = [packet(1, 15)]

    def write(command, error=None):
        tag = len(requests) + 1
        requests.append(packet(tag, 22, string(command)))
        replies.append(packet(tag, 1, string(error)) if error else
                       packet(tag, 23, struct.pack(">I", len(command))))

    def read(data):
        tag = len(requests) + 1
        requests.append(packet(tag, 20, struct.pack(">I", len(data))))
        replies.append(packet(tag, 21, string(data)))

    fields = (1, 0, "x8r8g8b8", 0) + (0, 0, 128, 96) * 2
    info = "".join(f"{field:>11} " for field in fields).encode()
    free = b"f" + words(0)
    missing = b"unknown id for draw image"
    exists = b"image id in use"
    first = words(0, 0, 0, 1, 1)
    pixel = b"\x15\x22\x33\0"
    write(b"I")
    read(info)
    write(b"r" + first, missing)
    write(free, missing)
    write(b"J")
    write(b"J", exists)
    write(b"I")
    read(info)
    write(b"J", exists)
    write(b"I", missing)
    write(b"y" + first + pixel)
    write(free)
    write(free, missing)
    write(b"r" + first, missing)
    write(b"y" + first + bytes(4), missing)
    write(b"A" + words(1, 0, 0) + b"\0", missing)
    write(b"J" + free + b"I")
    read(info)
    write(image(0))
    write(b"J", exists)
    write(b"r" + first)
    read(b"\xff")
    write(free + b"Jr" + first)
    read(pixel)
    write(b"N" + words(0) + b"\1\1x" + free)
    write(b"n" + words(2) + b"\1x", b"no image with that name")
    write(b"Jr" + first)
    read(pixel)
    # Releasing a named binding leaves aliases live. A new J shares
    # the display pixels but does not inherit the previous name.
    write(b"N" + words(0) + b"\1\1x" + b"n" + words(2) + b"\1x")
    write(free + b"J")
    write(b"N" + words(0) + b"\0\1x", b"wrong name for image")
    write(b"y" + words(2, 0, 0, 1, 1) + b"abcd" + b"r" + first)
    read(b"abcd")
    write(b"f" + words(2))
    write(b"n" + words(2) + b"\1x", b"no image with that name")
    # libdraw's getwindow temporarily holds two screens over one display.
    write(image(1))
    write(b"A" + words(8, 0, 1) + b"\0" + free + b"J")
    write(b"A" + words(9, 0, 1) + b"\0")
    write(b"F" + words(8) + b"F" + words(9) + b"r" + first)
    read(b"abcd")
    actual = sp.check_output([server], input=b"".join(requests), cwd=cwd, env=env, timeout=10)
    for tag, expected in enumerate(replies, 1):
        if not actual.startswith(expected):
            raise AssertionError((server, tag, actual[:30], expected[:30]))
        actual = actual[len(expected):]
    if actual:
        raise AssertionError((server, "extra output", len(actual)))


if __name__ == "__main__":
    plan9 = Path(os.environ["PLAN9"]).resolve()
    for server in (plan9 / "bin/devdraw", Path(os.environ.get("NINE", "zig-out/bin/9")).resolve().with_name("devdraw")):
        with draw["wire"]["private_display"](plan9) as (screen, env, cwd):
            env["PLAN9_DISPLAY"] = "x11"
            exercise(server, env, cwd)
            print(server, "passed")
