"""Compare calendar-family output and diagnostics against installed plan9port."""
import os
from pathlib import Path
import subprocess
import tempfile

reference = Path(os.environ.get("PLAN9", "../plan9port")).resolve() / "bin"
nine = Path(os.environ.get("NINE", "zig-out/bin/9")).absolute()


def check(command, *args, env=None):
    def run(*cmd):
        p = subprocess.run([*cmd, *args], cwd=directory, env=env,
                           capture_output=True, timeout=5)
        return p.returncode, p.stdout, p.stderr

    expected = run(reference / command)
    for invocation in ((nine, command), (nine.with_name(command),)):
        actual = run(*invocation)
        if expected != actual:
            raise AssertionError((invocation, args, expected[0], actual[0],
                                  expected[1][:100], actual[1][:100],
                                  expected[2], actual[2]))


with tempfile.TemporaryDirectory() as directory:
    for month in ("january", "jan", "feb", "sep", "sept", "september", "dec",
                  "October", "SEPT", "010", "0x10", "12x", " 1", "-1", "",
                  "4294967295", "4294967284", "18446744073709551617"):
        check("cal", month, "1752")
    for year in ("13", "1500", "1752", "1800", "1900", "2000", "2100", "9999",
                 "10000", "jan", "4294969320", "4294967283", "4294967296"):
        check("cal", year)
    check("cal", "jan", "4294969320")
    check("cal", "jan", "4294967295")
    check("cal", "jan", "feb")
    check("cal", "1", "2", "3")
