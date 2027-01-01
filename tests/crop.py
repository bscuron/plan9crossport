"""Compare compressed crop output byte for byte, including packed edge bits."""
import os
from pathlib import Path
import subprocess

reference = Path(os.environ.get("PLAN9", "../plan9port")).resolve() / "bin/crop"
nine = Path(os.environ.get("NINE", "zig-out/bin/9")).absolute()


def check(data, *args):
    def run(*cmd):
        proc = subprocess.run([*cmd, *map(str, args)], input=data, capture_output=True,
                              timeout=10, check=True)
        return proc.stdout, proc.stderr

    expected = run(reference)
    for cmd in ((nine, "crop"), (nine.with_name("crop"),)):
        actual = run(*cmd)
        assert actual == expected, (cmd, data, args, expected, actual)


def image(depth, left, right, blank=False):
    stride = (right * depth + 7) // 8 - left * depth // 8
    header = f'{"k" + str(depth):>11} {left:11} {1:11} {right:11} {4:11} '
    body = (bytes(stride) + b"\x18" * stride + bytes(stride) if blank
            else bytes(range(1, 3 * stride + 1)))
    return header.encode() + body


for depth in (1, 2, 4, 8):
    for x in (-2, 0, 2):
        check(image(depth, x, 12, blank=True), "-c", 0, 0, 0, "-x", -2, "-b", 255, 255, 255)
        check(image(depth, x, 12), "-r", -3, 0, 13, 5, "-b", 139, 139, 139)
    # Choose widths with word padding so even the last translated scanline
    # is within the reference allocation.
    for left, right, tx in ((-2, 13, 3), (-1, 13, -3), (7, 18, 1), (3, 10, -3)):
        check(image(depth, left, right), "-t", tx, -7, "-b", 139, 139, 139)

for depth in (1, 2, 4):
    check(image(depth, 0, 16 // depth), "-t", 1, 1, "-b", 255, 255, 255)
