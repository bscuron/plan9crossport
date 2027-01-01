"""Exercise binary World and tagged Collins Thesaurus records without dictionary data."""
import os
from pathlib import Path
import struct
import subprocess
import tempfile

reference = Path(os.environ.get("PLAN9", "../plan9port")).resolve() / "bin/dict"
nine = Path(os.environ.get("NINE", "zig-out/bin/9")).absolute()


def run(command, *args):
    p = subprocess.run([*command, *args], input=b"", capture_output=True,
                       env=dict(os.environ, dictpath=str(root)), timeout=10)
    return p.returncode, p.stdout, p.stderr.replace(os.fsencode(reference), b"dict")


def compare(name, *args):
    options = ("-d", name, *args)
    expected = run([reference], *options)
    for command in ([nine, "dict"], [nine.with_name("dict")]):
        actual = run(command, *options)
        assert actual == expected, (command, options, expected[0], actual[0],
                                    expected[1][:200], actual[1][:200], expected[2], actual[2])


def exercise(name, index):
    compare(name, "-k")
    for command in ("#0p", "#0h", "#0r", "#0+p", "#0-p", "#0+-p", "#0++-p", "#0++p", "#0+++p", "/.*/H", "/.*/P", "/.*/R", "/.*/A"):
        compare(name, "-c", command)
    for command in ([nine, "mkindex"], [nine.with_name("mkindex")]):
        actual = run(command, "-d", name)
        assert actual == (0, index, b""), (command, actual, index)


def world(head, pronunciation, definition):
    return struct.pack(">HHH", len(head), len(pronunciation), len(definition)) + head + pronunciation + definition


with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    first = b"*Lcaf#e1 *S1 +warm< #a1#a2#a3#a4#a5 #c5 #o2 #e4\nmore words\n"
    second = b"*Ltea*S2 #q2 #a6 " + b"word " * 18 + b"\n"
    (root / "thesaurus").write_bytes(first + second + b"*Lend *B\n")
    (root / "thesindex").write_text(f"cafe\t0\ntea\t{len(first)}\n")
    exercise("thesaurus", f"0\tcafé\n{len(first)}\ttea\n{len(first)+len(second)}\tend\n".encode())

    folder = root / "world/sansdata"
    folder.mkdir(parents=True)
    first = world(b"caf\x82", b" \xb1 ", b"\xfbhidden\xfc\x10visible\x01\n")
    second = world(b"\xfe\x82\xa0\xff\xff", b"", b" \xff\x81\x43\xff\xff \xfe\xef\xfc")
    book = folder / "sandic24.dat"
    book.write_bytes(first + second)
    (folder / "ceindex").write_text(f"cafe\t0\nkana\t{len(first)}\n")
    exercise("ce", f"0\tcafé\n{len(first)}\tあ\n".encode())

    # Cover all single-byte symbols and both dictionaries' row/cell maps,
    # including entries that differ from tcs and undefined pairs.
    pairs = bytes(c for high in [*range(0x81, 0xa0), *range(0xe0, 0xf0)]
                  for low in range(0x40, 0xfd) if low != 0x7f for c in (high, low))
    for text in (bytes(range(0xfb)), b"\xfe" + pairs, b"\xff" + pairs):
        book.write_bytes(world(b"x", b"", text))
        compare("ce", "-c", "#0p")
