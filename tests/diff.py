"""Compare diff modes, repeated lines, directory trees and diagnostics."""
from pathlib import Path
import os
import random
import subprocess
import tempfile

reference = Path(os.environ.get("PLAN9", "../plan9port")).resolve() / "bin/diff"
nine = Path(os.environ.get("NINE", "zig-out/bin/9")).absolute()


def check(*args):
    def run(*command):
        result = subprocess.run([*command, *args], input=b"", capture_output=True, timeout=20)
        message = result.stderr.replace(os.fsencode(reference) + b": ", b"diff: ")
        return result.returncode, result.stdout, message

    expected = run(reference)
    for command in ((nine, "diff"), (nine.with_name("diff"),)):
        actual = run(*command)
        if expected != actual:
            raise AssertionError((command, args, expected, actual))


with tempfile.TemporaryDirectory() as temp:
    left, right = Path(temp) / "left", Path(temp) / "right"
    for path in (left, right):
        (path / "nested").mkdir(parents=True)
    x, y = left / "common", right / "common"
    rng = random.Random(21)
    for a, b in (
        (b"end", b"end\n"),
        (b"a\t b\n", b"a b\n"),
        (b"aa\x00xxx\n", b"bb\x00yyy\n"),
        (b"a" * 5000 + b"\n", b"b\n"),
        (b"x\n" + b"same\n" * 400 + b"x\n", b"y\n" + b"same\n" * 400 + b"y\n"),
    ):
        x.write_bytes(a)
        y.write_bytes(b)
        for mode in ("-b", "-w", "-a", "-c", "-e", "-f", "-n", "-r", "-m"):
            check(mode, x, y)
    for _ in range(16):
        for path in (x, y):
            path.write_bytes(b"".join(rng.choices([b"a\n", b"b\n", b"b\n", b"c\n", b"z\n", b"\n"], k=30)))
        check(x, y)
    (left / "added").write_bytes(b"added\n")
    (left / "nested" / "sub").write_bytes(b"left\n")
    (right / "nested" / "sub").write_bytes(b"right\n")
    for files in ((left, right), (x, right), (left, y), (left / "added", right),
                  (left / "missing", right), (left, right / "missing"),
                  (x, left / "added", right), (x, x, y)):
        check(*files)
        check("-r", *files)
        check("-m", *files)
    check("-h")
    check(x)
