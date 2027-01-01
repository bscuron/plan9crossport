"""Compare Plan 9 line commands with both the dispatcher and command aliases."""
import os
from pathlib import Path
import subprocess
import tempfile


reference = Path(os.environ.get("PLAN9", "../plan9port")).resolve() / "bin"
nine = Path(os.environ.get("NINE", "zig-out/bin/9")).absolute()


def check(command, *args, data=b""):
    def run(*cmd):
        p = subprocess.run([*cmd, *args], input=data, capture_output=True,
                           cwd=directory, timeout=10)
        return p.returncode, p.stdout, p.stderr

    expected = run(reference / command)
    for invocation in ((nine, command), (nine.with_name(command),)):
        actual = run(*invocation)
        if expected != actual:
            raise AssertionError((invocation, args, len(data), expected[0],
                                  actual[0], expected[1][:120], actual[1][:120],
                                  expected[2], actual[2]))


with tempfile.TemporaryDirectory() as directory:
    records = b"a blue\nb blue\nc green\nc green\nc greens\nlast"
    Path(directory, "rows").write_bytes(records)
    for count in ("0", "1", "09", "010", "0x1", "1x", "4294967297"):
        check("uniq", "-c", "-" + count, "rows")
        check("uniq", "-c", "+" + count, data=records)
    for flag in ("+", "+\v1", "+-1", "+2147483648", "+99999999999999999999"):
        check("uniq", "-c", flag, data=records)
    for mode in ("-", "-c", "-d", "-s", "-u"):
        check("uniq", mode, data=b"a\na\x00hidden\nb\nbc\nbd\nd\nd\npartial")
        check("uniq", "-d", mode, "-1", "+1", "rows")
    for size in (7997, 7998, 8191, 8192, 9000):
        check("uniq", "-c", data=b"a\nb\n" + b"x" * size + b"\nc\n")
        check("uniq", "-c", data=b"a\nb\n" + b"x" * size)
    check("uniq", ".")
    check("uniq", "missing")
    check("uniq", "rows", "extra")
    if os.name == "posix":
        check("uniq", os.fsdecode(b"missing\xff"))
        check("uniq", "rows", os.fsdecode(b"extra\x80z"))
        # A full Brdline buffer terminates input while the pipe is still open.
        for command in ((reference / "uniq",), (nine, "uniq"), (nine.with_name("uniq"),)):
            with subprocess.Popen(command, cwd=directory, stdin=subprocess.PIPE,
                                  stdout=subprocess.PIPE) as p:
                p.stdin.write(b"x" * 8192)
                p.stdin.flush()
                assert p.wait(timeout=5) == 0 and p.stdout.read() == b"", command

    Path(directory, "empty").write_bytes(b"")
    Path(directory, "numbers").write_bytes(b"1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n")
    for count in ("0", "-2", "2", "010", "09", "0x2", "2more", "4294967298"):
        check("read", "-n", count, data=records)
        check("read", "-n" + count, "numbers", "rows")
    check("read", "-m", "rows", "numbers")
    check("read", "-n2", "empty", "numbers")
    check("read", "rows", "missing")
    for path in (".", "rows/subfile", "missing", "-"):
        check("read", path)

    for mode in ("-1", "-2", "-3", "-1122", "-13", "-23", "-123", "--"):
        check("comm", mode, "numbers", "-", data=b"1\n2\n2\n4\n4\x00x\n8\n9\nlast")
    for path in (".", "rows/subfile", "missing", "empty"):
        check("comm", path, "numbers")
        check("comm", "numbers", path)
    for size in (2046, 2047, 2048, 4096, 8192):
        check("comm", "-", "numbers", data=b"1\n" + b"2" * size + b"3\n4\n")
    for data in (b"a\n\xc3\xa9\n\xf0\x9f\x8c\x8d\n", b"a\xffb\n\x80a\n\xe2\x82\n",
                 b"\xc0\xc1\n\xed\xa0\x80\n\xff\n", b"tail\x80\ntail\xff\n"):
        check("comm", "-", "empty", data=data)
        check("uniq", "-c", data=data)

    # Two input blocks precede this difference in line number mode.
    for name, suffix in (("a", b"\n"), ("b", b"x")):
        Path(directory, name).write_bytes(b"word\n" * 26500 + suffix)
    for mode in ("-l", "-L", "-sl", "--"):
        check("cmp", mode, "a", "b")
        check("cmp", mode, "rows", ".")
        check("cmp", mode, ".", ".")
        check("cmp", mode, "empty", ".")
        check("cmp", mode, "rows/subfile", "empty")
    for offset in ("010", "0x2", "\v3", "-+1", "-1", "9223372036854775807",
                   "18446744073709551616"):
        check("cmp", "-L", "numbers", "rows", offset)
        check("cmp", "-L", "numbers", "rows", "1", offset)

    Path(directory, "spans").write_bytes(b"abcdef\0abcde\0" + b"x" * 69 + b"tailxx\n")
    for path in (".", "missing", "rows/subfile", "-", "empty"):
        check("strings", path)
        check("strings", "spans", path, "spans")
    for rune in (b"A", "€".encode(), "🌍".encode(), b"\xff", b"\x80"):
        check("strings", data=rune * 70 + b"\0abcdef\xe2\x82")
        # A rune or a formatted span can straddle the Bio buffer boundary.
        Path(directory, "long").write_bytes(rune * 8192)
        check("strings", "long", "spans")
    if os.name == "posix":
        check("strings", os.fsdecode(b"missing\xff"), "spans")

    check("unicode", "-t", "100000041", "", "42")
    check("unicode", "0-", "100000041-100000042")
    check("unicode", "10010ffff")
    check("unicode", "10000000000000041")
    check("unicode", "--", "-0")
    check("unicode", "0x")
    check("unicode", "-n", "A日🌍")
