"""Compare the Plan 9 image converter with src/cmd/draw/iconv.c."""
import os
from pathlib import Path
import subprocess
import tempfile

reference = Path(os.environ.get("PLAN9", "../plan9port")).resolve() / "bin/iconv"
nine = Path(os.environ.get("NINE", "zig-out/bin/9")).absolute()


def check(data, *args):
    def run(*cmd):
        p = subprocess.run([*cmd, *args], input=data, capture_output=True, timeout=10)
        return p.returncode, p.stdout, p.stderr.removeprefix(os.fsencode(cmd[-1]) + b": ")

    expected = run(reference)
    for cmd in ((nine, "iconv"), (nine.with_name("iconv"),)):
        actual = run(*cmd)
        assert actual == expected, (data[:60], args, expected, actual)
    return expected[1]


def image(channel, left=-8, right=8):
    depth = sum(int(n) for n in channel[1::2])
    stride = (right * depth + 7) // 8 - left * depth // 8
    header = f"{channel:>11} {left:11} {-1:11} {right:11} {2:11} "
    return header.encode() + bytes((i*73+9)%256 for i in range(stride*3))


channels = ("k1", "k2", "k4", "k8", "m8", "r5g6b5", "r8g8b8", "x8r8g8b8")
for source in channels:
    data = image(source)
    compressed = check(data)
    check(compressed, "-u")
    for target in channels:
        check(data, "-uc" + target)

for args in (("-c",), ("-Z",), ("a", "b"), ("-c", "bad"), ("-ck3",)):
    check(data, *args)
check(b"", "-c", "bad")
with tempfile.TemporaryDirectory() as tmp:
    path = Path(tmp) / "picture"
    check(b"", "--", path)
    path.write_bytes(image("k8"))
    check(b"", "-c", "k1", "--", path)

if os.name == "posix":
    import resource
    import signal

    def limited(cmd, flags, limit):
        def cap():
            signal.signal(signal.SIGXFSZ, signal.SIG_IGN)
            resource.setrlimit(resource.RLIMIT_FSIZE, (limit, limit))

        with tempfile.TemporaryFile() as dest:
            p = subprocess.run([*cmd, *flags], input=image("k8"), stdout=dest,
                               stderr=subprocess.PIPE, timeout=10, preexec_fn=cap)
            dest.seek(0)
            return (p.returncode, dest.read(),
                    p.stderr.removeprefix(os.fsencode(cmd[-1]) + b": "))

    for flags in ([], ["-u"]):
        for limit in (0, 59, 60, 61, 70, 71, 76, 107, 108):
            expected = limited((reference,), flags, limit)
            for cmd in ((nine, "iconv"), (nine.with_name("iconv"),)):
                assert limited(cmd, flags, limit) == expected, (cmd, flags, limit)
