"""Compare grep diagnostics and matched output against plan9port."""
import os
from pathlib import Path
import subprocess
import tempfile

reference = Path(os.environ.get("PLAN9", "../plan9port")).resolve() / "bin/grep"
nine = Path(os.environ.get("NINE", "zig-out/bin/9")).absolute()


def check(*options, data=b"abc\nxyz\n", stdin=None):
    def run(*cmd):
        result = subprocess.run([*cmd, *options], cwd=tmp, input=data if stdin is None else None,
                                stdin=stdin, capture_output=True, timeout=10)
        return result.returncode, result.stdout, result.stderr

    expected = run(reference)
    for cmd in ((nine, "grep"), (nine.with_name("grep"),)):
        actual = run(*cmd)
        if expected != actual:
            raise AssertionError((cmd, options, expected, actual))


with tempfile.TemporaryDirectory() as tmp:
    (Path(tmp) / "input").write_bytes(b"abc\nxyz\n")
    for flags in ((), ("-c",), ("-L",), ("-ls",), ("-n",)):
        for files in ((".",), ("absent",), ("input/notdir",), ("input", ".", "absent")):
            check(*flags, "a", *files)
    if os.name == "posix":
        directory = os.open(tmp, os.O_RDONLY)
        try:
            check("-c", "a", stdin=directory)
        finally:
            os.close(directory)
