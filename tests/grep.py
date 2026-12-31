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

    # Newline is a token and increments the diagnostic counter before
    # an incomplete expression is rejected. Classes may span lines.
    check("-f", ".")
    check("-f", "absent")
    for data in (b"", b"\n", b"a\nb\n", b"a\n\nb", b"a\n[", b"a\n[\n",
                 b"[\na\n", b"a\n(\n", b"a\n)\n", b"a\n+\n", b"a\n|\n",
                 b"a\nb|\n", b"*\n", b"a\0b\n", b"a\n*\nb", b"[x\na]\n",
                 b"[x\na]\n(\n", b"*[\na\n", b"a\n\n\n|\n"):
        (Path(tmp) / "patterns").write_bytes(data)
        check("-f", "patterns")
        if b"\0" not in data:
            check("-e", data.decode())

    # Distinguish incomplete and malformed sequences from a real U+FFFD.
    data = (b"\xff\n\xfa\n\x80\n\xd0\n\xa0\n\xc0\x80\n\xed\xb0\x80\n\x00\nab\x00cd\n"
            + "\u00a0\n🐈\n�\n".encode() + b"a\xffa\n\xe2\x82")
    for pattern in (".", "^.$", "^[^a]$", "[^a]", "�", "^..$", "🐈", "a", "a.a"):
        check(pattern, data=data)
    for pattern in (b"\xff", b"^\xfa$", b"^\x80$"):
        (Path(tmp) / "patterns").write_bytes(pattern)
        check("-f", "patterns", data=data)

    # Only the last byte of an ungrouped UTF-8 literal is repeated.
    # A group or bracket expression repeats all bytes together.
    for char in ("é", "日", "🐈"):
        raw = char.encode()
        data = b"\n".join((b"", raw[:-1], raw, raw * 2, raw + raw[-1:],
                           raw + raw[-1:] * 2, raw[-1:], b"a" + raw, b""))
        for atom in (char, "\\" + char, f"({char})", f"[{char}]", ".", f"({char}|.)"):
            for quantifier in ("?", "*", "+"):
                check(f"^{atom}{quantifier}$", data=data)
        for pattern in (raw[-1:], raw[:-1] + b"$", b"^" + raw[-1:] + b"+$"):
            (Path(tmp) / "patterns").write_bytes(pattern)
            check("-f", "patterns", data=data)
