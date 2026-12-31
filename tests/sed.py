"""Compare sed logical lines, file boundaries and diagnostics to plan9port."""
import os
from pathlib import Path
import subprocess
import tempfile

reference = Path(os.environ.get("PLAN9", "../plan9port")).resolve() / "bin/sed"
nine = Path(os.environ.get("NINE", "zig-out/bin/9")).absolute()


def check(*options, data=b"abc\n123\n"):
    def run(*cmd):
        result = subprocess.run([*cmd, *options], cwd=tmp, input=data,
                                capture_output=True, timeout=10)
        return result.returncode, result.stdout, result.stderr

    expected = run(reference)
    for cmd in ((nine, "sed"), (nine.with_name("sed"),)):
        actual = run(*cmd)
        if expected != actual:
            raise AssertionError((cmd, options, expected, actual))


with tempfile.TemporaryDirectory() as tmp:
    pattern = Path(tmp) / "script"
    for args in ([], ["-"], ["-f"], ["-n"], ["-e"], ["-l"], ["-f", "missing"],
                 ["-q"], ["-ep"], ["-fscript"], ["-x", "p"], ["p", "missing"],
                 ["p", "-"], ["-n", "-e", "s/a/A/p", "-e", "2p"]):
        check(*args)

    # argv gets a synthetic newline. An unterminated line in -f is discarded.
    for script in (
        "w missing/test", "s/a/b/w missing/test", "r missing", "//p", "s//y/",
        "1", "!!p", "p;?", "1;2p", "a", "a\\", "a\nx", "a\\\nx", "s/a/x\\\ny/",
        "a\\\nx\\\n y", "a\\\n", "a\n", "p\\\nq", "p;\\\nq", "#ignore\\\np", "#n\np",
        "s/abc/a\\nb/", "s/a/a\\", "/a\\\nb/p", "#x\\\np\np", ":x\\\ny", "q\nxyz",
        "i\\\n café\\\n  two", "c\\\n text\\\\\np", "s✓b✓β✓g", "s/(a)/\\1\\1/",
    ):
        check(script)
        for ending in ("", "\n"):
            pattern.write_bytes((script + ending).encode())
            check("-f", pattern)

    for script in ("w ", "s/a/A/w ", "s/a/A/pw  "):
        check(script)
    for count in (18, 19, 20):
        for command in ("a\\\nx\n", "r missing\n"):
            check(command * count)
            check("a\\\nfirst\n" + command * count)
