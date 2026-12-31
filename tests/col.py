"""Exercise col's half-line history, tabs and byte-oriented overstrikes."""
from pathlib import Path
import os
import random
import subprocess

reference = Path(os.environ.get("PLAN9", "../plan9port")).resolve() / "bin/col"
nine = Path(os.environ.get("NINE", "zig-out/bin/9")).absolute()


def check(data):
    for options in ([], ["-b"], ["-fx"], ["-bfx"]):
        def run(*command):
            result = subprocess.run([*command, *options], input=data, capture_output=True, timeout=20)
            return result.returncode, result.stdout, result.stderr

        expected = run(reference)
        for command in ((nine, "col"), (nine.with_name("col"),)):
            actual = run(*command)
            if expected != actual:
                raise AssertionError((command, options, data[:100], expected, actual))


for sample in ("a\bβ\n", "a\bé\bB\n", "a\bĀz\n", "abc\rĀzy\n", "abc\rβz\n", "é日\n"):
    check(sample.encode())
check(b"x\n" * 290 + b"\x1b7" * 160 + b"A\n")
check(b"first\nsecond\nunprinted")
rng = random.Random(111)
tokens = [b"a", b"bb", b" ", b"\b", b"\r", b"\t", b"\n", b"\x1b7", b"\x1b8", b"\x1b9", b"\v", b"_"]
for _ in range(12):
    check(b"".join(rng.choices(tokens, k=100)) + b"\n")
