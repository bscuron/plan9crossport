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

# ARGF consumes the rest of an option as its first operand. getint strips
# one sign before calling lib9 atoi, including its base-zero conversion.
for options in (("-i0",), ("-x+01", "-y-1"), ("-x0x2",), ("-x--1",),
                ("-ibad",), ("-y1tail",), ("-t-5", 2),
                ("-r-2", 0, 8, 5, "-b0xff", "010", 0)):
    check(image(8, 0, 12), *options)


def failure(data, *args):
    def run(*cmd):
        p = subprocess.run([*cmd, *map(str, args)], input=data,
                           capture_output=True, timeout=10)
        # sysfatal uses argv[0], which differs between launcher and hard link.
        prefix = os.fsencode(cmd[-1]) + b": "
        return p.returncode, p.stdout, p.stderr.removeprefix(prefix)

    expected = run(reference)
    assert expected[0] == 1, (args, expected)
    for cmd in ((nine, "crop"), (nine.with_name("crop"),)):
        actual = run(*cmd)
        assert actual == expected, (cmd, args, data[:90], expected, actual)


for options in ((), ("-z",), ("-t", 0, 0), ("-x",), ("-b", 1, 2),
                ("-c", 0, 0, 0, "-c", 0, 0, 0), ("-i1", "-x1"),
                ("-r", 1, 2, 3), ("-i0", "a", "b"), ("-x0", "absent.crop")):
    failure(b"", *options)

raw = image(8, 0, 12)
header = raw[:60]
for prefix in (b"", b"compressed\n"):
    for bad in (b"", b"x" * 11, b"x" * 60, b"        abc" + header[11:],
                b"          7" + header[11:], image(8, 2, 2)[:60],
                header[:36] + b"         -1 " + header[48:], header):
        failure(prefix + bad, "-i0")
for end, count in ((0, 12), (5, 3), (4, -1), (4, 7000), (4, 4)):
    failure(b"compressed\n" + header + f"{end:11} {count:11} ".encode() + b"x", "-x0")
failure(raw[:-3], "-x0")
failure(raw, "-r", 1, 0, 1, 3)
failure(header + bytes(36), "-c0", 0, 0)

# C rounds the right edge toward zero after adding seven bits. Fully
# negative rows can therefore contain one extra byte. Exercise translations
# that keep the final scanned byte inside the reference allocation.
for channel, depth in (("k1", 1), ("k2", 2), ("k4", 4), ("k8", 8),
                       ("r5g6b5", 16), ("r8g8b8a8", 32)):
    for left, right in ((-5, -1), (-9, -3), (-10, -6), (-25, -10)):
        stride = int((right * depth + 7) / 8) - left * depth // 8
        header = f"{channel:>11} {left:11} {0:11} {right:11} {3:11} "
        data = header.encode() + bytes(range(1, stride * 3 + 1))
        for tx in (0, -6, 20):
            check(data, "-i0", "-b", 10, 20, 30, "-t", tx, 0)

if os.name == "posix":
    import resource
    import signal
    import tempfile

    def limited(cmd, limit):
        def restrict_output():
            signal.signal(signal.SIGXFSZ, signal.SIG_IGN)
            resource.setrlimit(resource.RLIMIT_FSIZE, (limit, limit))

        with tempfile.TemporaryFile() as dest:
            p = subprocess.run([*cmd, "-i0"], input=raw, stdout=dest,
                               stderr=subprocess.PIPE, timeout=10,
                               preexec_fn=restrict_output)
            dest.seek(0)
            return (p.returncode, dest.read(),
                    p.stderr.removeprefix(os.fsencode(cmd[-1]) + b": "))

    for limit in (0, 1, 70, 71, 72, 95, 100):
        expected = limited((reference,), limit)
        for cmd in ((nine, "crop"), (nine.with_name("crop"),)):
            actual = limited(cmd, limit)
            assert expected == actual, (cmd, limit, expected, actual)
