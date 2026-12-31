"""Compare tr on split runes, malformed input, squeeze sets and errors."""
import os
from pathlib import Path
import subprocess

reference = Path(os.environ.get("PLAN9", "../plan9port")).resolve() / "bin/tr"
nine = Path(os.environ.get("NINE", "zig-out/bin/9")).absolute()


def check(data, *options):
    def run(*command):
        result = subprocess.run([*command, *options], input=data, capture_output=True, timeout=20)
        message = result.stderr.replace(os.fsencode(reference) + b": ", b"tr: ")
        return result.returncode, result.stdout, message

    expected = run(reference)
    for command in ((nine, "tr"), (nine.with_name("tr"),)):
        actual = run(*command)
        if expected != actual:
            raise AssertionError((command, options, data[-40:], expected, actual))


for data in (
    b"\x80ab", b"\xe2AZa", b"\xff1234ab", b"\xc0\x99aa", b"\xf1\x80\x81",
    b"\xe2\x82", b"abcd", b"aaaabbbbcc\0\0dd", b"abcde\xe2aa\xff",
    b"x" * 4095 + b"\xe2aaabc", b"x" * 4095 + "日λabc".encode(),
):
    for args in (("a", "b"), ("-d", "a"), ("-s", "a-c", "A"),
                 ("-cs", "a-z", r"\000"), ("-cs", "a-z", r"\000X"),
                 ("-cd", "a-z"), ("-ds", "b", "a-c")):
        check(data, *args)
for args in (("-Q",), ("-d",), ("-sd", "b"), ("z-a", "a"),
             ("a", r"\400"), ("aa", "xy")):
    check(b"", *args)
