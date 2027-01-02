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

    # JIS auto-detection tests each pair for Shift-JIS, then falls back
    # to the masked kuten index. Roman and shifted modes persist across files.
    for source in ("jis", "jis-kanji", "iso-2022-jp", "ms-kanji", "ujis"):
        for data in (b"abc\x1b(J~\\\x1b(H~\\\x1b(B~\\", b"\x1bZ\x1b$X\x1b(Y\x1b\x1b(",
                     b"\xa4\xa2\xe0@\xff\xff", b"abc\xa4", b"abc\x1b$"):
            compare("-v", "-f", source, data=data)
    for flag in ("-v", "-cv", "-s", "-sc"):
        compare(flag, "-fjis", data=b"\x82\xa0\xe0@\xa4\xa2\x1b$@\n $\x22\x1b(B\xff\xff")
        compare(flag, "-fjis-kanji", data=b"\xe9X\x1b$B$\x22\x1b(B\xff\xff")
        compare(flag, "-fms-kanji", data=b"\x81\x7f\xa4 \xe0@\xef\xfc\x81")
        compare(flag, "-fujis", data=b"\x8e\x8f\xa4\xa2\xff\xff\xa4")
    (folder / "jis1").write_bytes(b"a" * 9999 + b"\x1b$B$\x22")
    (folder / "jis2").write_bytes(b"$\x22\x1b(J\\~\xff\xff")
    compare("-v", "-fjis", "jis1", "jis2")
    (folder / "jis1").write_bytes(b"a" * 9999 + b"\x82\xa0\xff\xff")
    compare("-v", "-fms-kanji", "-tascii", "jis1")

    # TUNE folds split vowel signs and the ksha and shri ligatures.
    # An incomplete shri prefix follows a different path at physical EOF.
    for text in ("கொ கொ கோ கோ கௌ கௌ ஔ ஒ", "க்ஷ க்ஷா ஶ்ரீ ஶ்ரா ஶ்ர",
                 "ஶ்ரி ஶ்ரx க்x ஶ்x கேx கெx ஒx க", "கெ", "கே", "ஶ்", "க்"):
        compare("-v", "-ttune", data=text.encode())
    for flag in ("-v", "-cv", "-s", "-sc"):
        compare(flag, "-ttune", data="க²ொ க³ க⁴ா க²³ ஶ்ர² க்ஷ⁴".encode())
        compare(flag, "-ftune", data="\ue200\ue210\ue2ff\ue38d\ue3d3\ue3ff".encode())
    # Exercise all private-use slots and the ordering of diagnostics
    # when both the input and the output converter reject characters.
    slots = "".join(map(chr, range(0xe200, 0xe400))).encode()
    for target in ("utf", "tune", "ascii"):
        compare("-v", "-ftune", "-t", target, data=slots)
    compare("-v", "-ftune", data=b"a" * 9996 + "\ue38c\ue38d".encode() + b"\xe2\x80")
    (folder / "tune1").write_bytes(b"a" * 9997 + "க்ஷொ ஶ்ர".encode())
    (folder / "tune2").write_bytes("ீ ஔ".encode())
    compare("-v", "-ttune", "tune1", "tune2")

    # Big5 rejects the glyph before checking the font, and treats SUB as
    # LF. GB diagnoses a missing trail as -161. KSC maps backslash to won
    # and finishes a dangling lead using the first cell of its row.
    for source, text in (
        ("big5", b"\x1a\x80\xa0\xa1?\xa1@\xa1~\xa1\x7f\xa1\xa0\xa1\xa1\xff\xff\xff@\xfe\xfe\xa1"),
        ("gb2312", b"\x1a\x80\xa0\xa1\xa0\xa1\xa1\xa2\xa1\xf7\xfe\xa1"),
        ("euc-k", b"\\\xa1!\xb0\xa1\xfd\xfe\xfd\xff\xfe\xfe\xa1"),
    ):
        for flag in ("-v", "-cv", "-s", "-sc"):
            compare(flag, "-f", source, data=text)
        (folder / "pair1").write_bytes(b"A" * 9999 + b"\xa1\xa1" + text)
        (folder / "pair2").write_bytes(text)
        compare("-v", "-f", source, "-tascii", "pair1", "pair2")
    compare("-v", "-feuc-k", data=b"\xa1")
