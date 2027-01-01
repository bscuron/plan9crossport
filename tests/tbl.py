"""Compare tbl format modifiers and field controls with plan9port."""
import difflib
import os
from pathlib import Path
import subprocess
import tempfile

reference = Path(os.environ.get("PLAN9", "../plan9port")).resolve() / "bin/tbl"
nine = Path(os.environ.get("NINE", "zig-out/bin/9")).absolute()


def check(data, *args):
    def run(*command):
        result = subprocess.run([*command, *args], cwd=tmp, input=data,
                                capture_output=True, timeout=10)
        return result.returncode, result.stderr, result.stdout

    expected = run(reference)
    for cmd in ((nine, "tbl"), (nine.with_name("tbl"),)):
        actual = run(*cmd)
        if expected != actual:
            diff = difflib.diff_bytes(difflib.unified_diff,
                                      expected[2].splitlines(), actual[2].splitlines())
            raise AssertionError((data, args, expected[:2], actual[:2], list(diff)[:20]))


def table(spec, rows=b"hello\t12.3\nworld\t4.5"):
    return b".TS\n" + spec.encode() + b".\n" + rows + b"\n.TE\n"


with tempfile.TemporaryDirectory() as tmp:
    for spec in ("lu nu", "lZ nZ", "a a", "au n", "az n", "l nbi", "l nup10",
                 "lu ru", "lZ nZ,l c", "lu nu,l c", "lu su,l c", "lU n,^ n",
                 "lu n,^u n", "lz cu,l r", "l nZ,l n"):
        check(table(spec))
    check(table("lu nu"), "-TX", "-")
    check(table("au n", b"\t10.0\nexample\t.3"))
    for spec in ("a l", "az l", "lu lu", "n l"):
        check(table(spec, b"T{\nblock\nT}\tx"))
    check(table("a l", b"heading\trow\nT{\nblock\nT}\tx"))

    # The .fc request and all width measurements must agree, even if
    # both default control characters occur in numeric fields and spans.
    for reserved in (b"\x02", b"\x03", b"\x02\x03", b"\x02\x03\x05\x06\x07",
                     b"\x02\x03\x05\x06\x07!%&#/?,:;<=>@`^~_{}+-*"):
        check(table("l n", b"row\t1.2" + reserved) + table("l c"))
        check(table("l s,l r", b"wide" + reserved + b"\nleft\tright"))
    check(table("l l", b"T{\n\x02text\nT}\tplain"))
    check(table("l", reserved + b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"))
    check(b"", "missing")
    check(b"", ".")
    check(b"", "-ms")
    check(b"", "-mm")
