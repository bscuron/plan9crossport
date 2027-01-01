"""Compare tcs conversion errors, byte counts and output with plan9port."""
import os
from pathlib import Path
import subprocess
import tempfile

reference = Path(os.environ.get("PLAN9", "../plan9port")).resolve() / "bin/tcs"
nine = Path(os.environ.get("NINE", "zig-out/bin/9")).absolute()


def compare(*args, data=b""):
    def run(*cmd):
        p = subprocess.run([*cmd, *args], cwd=tmp, input=data, capture_output=True, timeout=10)
        return p.returncode, p.stdout, p.stderr.replace(os.fsencode(reference), b"tcs")

    expected = run(reference)
    for command in ((nine, "tcs"), (nine.with_name("tcs"),)):
        actual = run(*command)
        assert expected == actual, (args, data[:50], command, expected[0], actual[0],
                                    expected[1][-50:], actual[1][-50:], expected[2][:400], actual[2][:400])


with tempfile.TemporaryDirectory() as tmp:
    folder = Path(tmp)
    (folder / "first").write_bytes(b"abc\xe2\x82")
    (folder / "second").write_bytes(b"a\x80\xff")
    for args in (("-x",), ("-f",), ("-t",), ("-tjis",), ("-funknown", "-l"),
                 ("-tbad", "-tutf"), ("-tbad", "-ffirst"), ("-v", "missing"),
                 ("-v", "first", "missing", "second"), ("first/notdir",),
                 ("-v", "."), ("-v", "-fascii", "."), ("-v", "-funicode", ".")):
        compare(*args)
    for flag in ("-v", "-cv", "-s", "-sv", "-sc"):
        for source in ("utf", "utf1", "ascii"):
            compare(flag, "-f", source, "-tascii", "first", "second")
            compare(flag, "-f", source, data=b"\x00\xffA\xc0\x80\xef\xbf\xbd\xed\xa0\x80\xe2\x82")
        for source in ("unicode", "unicode-le", "unicode-be"):
            for data in (b"\xff", b"\xfe\xff", b"\xff\xfeA\x00\xff"):
                compare(flag, "-f", source, "-tunicode", data=data)

    # tcs's FSS-UTF permits five and six bytes. The utf1 codec uses lib9.
    extended = b"\xf4\x90\x80\x80\xf8\x88\x80\x80\x80\xfc\x84\x80\x80\x80\x80"
    for target in ("utf", "utf1", "unicode-be", "html"):
        compare("-v", "-t", target, data=extended + b"\xf8\x80\x80\x80\x80")
    for suffix in (b"\xe2\x82\xac", b"\xf0\x9f\x90\x88", b"\xef\xb0", b"\xff"):
        (folder / "split").write_bytes(b"a" * 9999 + suffix)
        for source in ("utf", "utf1", "ascii"):
            # The reference output table cannot index a supplementary rune.
            target = "utf" if len(suffix) == 4 else "ascii"
            compare("-v", "-f", source, "-t", target, "split", "second")
