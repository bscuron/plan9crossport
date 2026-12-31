"""Compare sort option diagnostics, combinations and field boundaries."""
import os
from pathlib import Path
import subprocess
import tempfile

reference = Path(os.environ.get("PLAN9", "../plan9port")).resolve() / "bin/sort"
nine = Path(os.environ.get("NINE", "zig-out/bin/9")).absolute()


def check(*options, data=b"B 2\nA 1\nC 3\n"):
    def run(*command):
        result = subprocess.run([*command, *options], input=data, capture_output=True, timeout=20)
        return result.returncode, result.stdout, result.stderr

    expected = run(reference)
    for cmd in ((nine, "sort"), (nine.with_name("sort"),)):
        actual = run(*cmd)
        if expected != actual:
            raise AssertionError((cmd, options, expected, actual))


for opt in ("-k1,", "-k1.0", "-k1,0", "-k2n,2f", "-k1,2,3", "-k1z", "-k0",
            "-k1.2.3", "-fdn", "-q", "+a", "-kn", "-k", "-l", "-o", "-T",
            "-t", "-t:", "-k1b,2g", "-rw", "-grw", "-Mg", "-gn", "-dfiwr",
            "-k2n,2", "-k2,2", "-k1.", "-k.1", "-k2b,2br", "-k1,2b"):
    check(opt)
check("-k1n", "-q")
check("-k2,2", "-b")
check("-t", "\n")
check(*(["-k1"] * 20))
with tempfile.TemporaryDirectory() as tmp:
    path = Path(tmp) / "missing"
    check(path)
    check("-c", path, path)
    check("-o", path / "child")
