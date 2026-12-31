"""Compare calendar-family output and diagnostics against installed plan9port."""
import os
from pathlib import Path
import struct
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


    for seconds in ("0", "\v123", "\f-012", "-0x10", "9223372036854775808",
                    "18446744073709551616", "-18446744073709551617"):
        check("date", "-n", "--", seconds)
    for seconds in ("-62135578371", "-5059651971", "-1", "0", "951782400", "4294967295"):
        check("date", "-u", "--", seconds)
    check("date", "-x")

    # A synthetic TZif file makes the pre-epoch and short-label tests
    # independent of the host's timezone database and daylight rules.
    zone = Path(directory, "test.tzif")
    env = dict(os.environ, timezone=str(zone))
    names = b"AB\0DEF\0"
    zone.write_bytes(b"TZif" + bytes(16)
                     + struct.pack(">6I", 0, 0, 0, 2, 2, len(names))
                     + struct.pack(">iiBB", -100, 100, 0, 1)
                     + struct.pack(">iBBiBB", 3600, 0, 0, -18000, 1, 3)
                     + names)
    for seconds in ("-101", "-100", "-1", "0", "99", "100", "101"):
        check("date", "--", seconds, env=env)

    Path(directory, "reminders").write_bytes(b"".join(
        f"{month}/{day} reminder\n".encode() for month in range(1, 13)
        for day in range(1, 32)))
    for ahead in ("010", "0x10days", "\v3", "-18446744073709551617"):
        check("calendar", "-dp", ahead, "reminders", env=env)

    # Include every day so the reminder test doesn't depend on today's date.
    Path(directory, "malformed").write_bytes(b"".join(
        f"{month}/{day} ".encode() + b"A\x80x\xff\n"
        for month in range(1, 13) for day in range(1, 32)))
    check("calendar", "malformed", env=env)
    check("calendar", "-y", "malformed", env=env)
