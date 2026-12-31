"""Compare formatting, file boundaries and diagnostics with plan9port fmt."""
import os
from pathlib import Path
import random
import subprocess
import tempfile

root = Path(os.environ.get("PLAN9", "../plan9port")).resolve()
nine = Path(os.environ.get("NINE", "zig-out/bin/9")).absolute()


def check(args, data=b"", tabstop="8"):
    def run(*command):
        result = subprocess.run([*command, *args], input=data, capture_output=True,
                                env=dict(os.environ, tabstop=tabstop), timeout=30)
        stderr = result.stderr.replace(os.fsencode(command[0]) + b":", b"fmt:")
        stderr = stderr.replace(b"usage: " + os.fsencode(command[0]) + b" ", b"usage: fmt ")
        return bool(result.returncode), result.stdout, stderr

    expected = run(root / "bin" / "fmt")
    for command in ((nine, "fmt"), (nine.with_name("fmt"),)):
        actual = run(*command)
        if expected != actual:
            for label, a, b in zip(("status", "stdout", "stderr"), expected, actual):
                if a != b:
                    index = next((i for i, (x, y) in enumerate(zip(a, b)) if x != y),
                                 min(len(a), len(b))) if isinstance(a, bytes) else 0
                    if isinstance(a, bytes):
                        a, b = a[index:index + 60], b[index:index + 60]
                    raise AssertionError((command, args, tabstop, label, index, a, b))


rng = random.Random(9)
words = ["café", "αβγ", "one", "日本語", "", "four", "\t", "a\x00b"]
sample = "\n".join(rng.choice([" ", "\t", "", "  ", " \t "]) +
                   " ".join(rng.choices(words, k=rng.randrange(15)))
                   for _ in range(350)).encode()
for args in ([], ["-j"], ["-i3"], ["-jl12"], ["-w", "20"], ["-i-2", "-l5"]):
    check(args, sample)
    check(args, sample, "4")
check(["-l12x"], sample)
check(["-l", "  7 words"], sample)
check(["-i", "-3 more"], sample)
check(["-l0"])
check(["-jz"])
check(["-w"])
check([], b"abc " * 30000 + b"\n" + b"x" * 20000)
with tempfile.TemporaryDirectory() as directory:
    path = Path(directory) / "words"
    path.write_bytes(sample)
    check([path, path])
    check([path, path.with_name("absent"), path])
