"""Compare ed's rune limits, recovery, diagnostics and file effects."""
import os
from pathlib import Path
import subprocess
import tempfile

reference = Path(os.environ.get("PLAN9", "../plan9port")).resolve() / "bin/ed"
nine = Path(os.environ.get("NINE", "zig-out/bin/9")).absolute()


def check(script, *args, seekable=False):
    def run(*cmd):
        dest = Path(tmp) / "dest"
        dest.unlink(missing_ok=True)
        with tempfile.TemporaryFile() as f:
            f.write(script)
            f.seek(0)
            source = dict(stdin=f) if seekable else dict(input=script)
            result = subprocess.run([*cmd, *args], cwd=tmp, capture_output=True,
                                    timeout=10, **source)
        return (result.returncode, result.stdout, result.stderr,
                dest.read_bytes() if dest.exists() else None)

    expected = run(reference)
    for cmd in ((nine, "ed"), (nine.with_name("ed"),)):
        actual = run(*cmd)
        if expected != actual:
            raise AssertionError((cmd, args, len(script), script[:32],
                                  repr(expected)[:128], repr(actual)[:128]))


with tempfile.TemporaryDirectory() as tmp:
    src = Path(tmp) / "src"
    for char in (b"a", "界".encode()):
        for n in (4093, 4094, 4095, 4096, 4097):
            line = char * n
            check(b"a\nhead\n" + line + b"\n.\n=\nw dest\nQ\n")
            src.write_bytes(b"head\n" + line + b"\ntail\n")
            check(b"=\nw dest\nQ\n", "src")
            check(b"r src\n=\nQ\n", "-")
            src.write_bytes(line)
            check(b"=\nQ\n", "src")

    long_line = b"x" * 4094
    check(b"a\nhead\n" + long_line + b"\n.\n=\nQ\n", seekable=True)
    check(b"head\n" + long_line + b"\n.\nw\nQ\n", "-o")
    check(b"a\nstart\n.\nc\nfoo\n" + long_line + b"\n.\n=\nQ\n")
    check(b"a\nfoo\0bar\n.\np\nQ\n")
    check(b"a\nunterminated")
    for data in (b"unterminated", b"abc\0def\n", b"bad\x80text\n", b"foo\xe2\x82"):
        src.write_bytes(data)
        check(b",p\nw dest\nQ\n", "src")
    for cmd in (b"r missing", b"w missing/file", b"W missing/file", b"f a b",
                b"f ", b"f " + b"x" * 122, b"f " + b"x" * 123):
        check(cmd + b"\nf\nQ\n")
    check(b"a\nabc\x80X\nfoo\xffbbbbar\n.\n,p\nQ\n")
    check(b"r .\nQ\n")
