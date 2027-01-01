"""Check ELF core summaries with synthetic notes and no process memory."""
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile

bin_dir = Path(sys.argv[1] if len(sys.argv) > 1 else "zig-out/bin").resolve()
reference = Path(os.environ["PLAN9"]).resolve() / "bin" / "core"


def fixture(path, stamp, note=b""):
    hdr = struct.pack("<16sHHIQQQIHHHHHH", b"\x7fELF\x02\x01\x01", 4, 62,
                      1, 0, 64, 0, 0, 64, 56, 1, 0, 0, 0)
    ph = struct.pack("<IIQQQQQQ", 4, 4, 120, 0, 0, len(note), len(note), 4)
    path.write_bytes(hdr + ph + note)
    os.utime(path, (stamp, stamp))


def run(cmd, args):
    p = subprocess.run([*cmd, *args], capture_output=True, timeout=10, cwd=d,
                       env=dict(os.environ, COREDIR=str(d)))
    return p.returncode, p.stdout, p.stderr


with tempfile.TemporaryDirectory() as root:
    d = Path(root)
    fixture(d / "first", 1600000000)
    fixture(d / "second", 1700000000)
    (d / "other").write_text("ordinary text\n" * 10)

    def compare(*args):
        expected = run([reference], args)
        for cmd in ([bin_dir / "core"], [bin_dir / "9", "core"]):
            got = run(cmd, args)
            assert got == expected, (args, got, expected)

    for args in ([], [d], ["first"], ["other"], ["missing"], ["-x"], ["-"],
                 ["--", "-"], ["other/file"], ["other/"], ["missing", "first", "second"]):
        compare(*args)

    for name, data in (("empty", b""), ("short", b"abc"), ("magic", b"\x7fELF"),
                       ("bad-class", b"\x7fELF" + bytes(60)),
                       ("bad-endian", b"\x7fELF\x02" + bytes(59)),
                       ("bad-version", b"\x7fELF\x02\x02\x01" + bytes(57))):
        (d / name).write_bytes(data)
        compare(name)
    for previous in ("other", "missing", "first", "bad-version"):
        compare(previous, "empty", "short")

    # crackelf checks machine and type before looking for page-aligned
    # executable and writable load segments with exactly the expected flags.
    for kind, machine, flags, alignment in [
        (2, 183, [], 4096), (5, 62, [], 4096), (1, 3, [], 4096),
        (2, 62, [5], 4096), (3, 62, [6], 4096), (2, 62, [5, 7], 4096),
        (2, 62, [5, 6], 1), (2, 62, [5, 6], 4096), (3, 62, [6, 5], 4096),
    ]:
        hdr = struct.pack("<16sHHIQQQIHHHHHH", b"\x7fELF\x02\x01\x01", kind, machine,
                          1, 0, 64, 0, 0, 64, 56, len(flags), 0, 0, 0)
        loads = b"".join(struct.pack("<IIQQQQQQ", 1, f, 0, 0, 0, 0, 0, alignment) for f in flags)
        (d / "program").write_bytes(hdr + loads)
        compare("program")
    (d / "truncated").write_bytes(hdr)
    compare("truncated")
    hdr32 = struct.pack(">16sHHIIIIIHHHHHH", b"\x7fELF\x01\x02\x01", 2, 3,
                        1, 0, 52, 0, 0, 52, 32, 1, 0, 0, 0)
    (d / "big-endian").write_bytes(hdr32 + struct.pack(">8I", 1, 0, 0, 0, 0, 0, 5, 4096))
    compare("big-endian")
    if os.name == "posix":
        compare(b"missing\xffname", b"missing\xe2")
        if os.geteuid() != 0:
            (d / "private").mkdir(mode=0)
            (d / "other").chmod(0)
            try:
                compare("private", "other", "first")
            finally:
                (d / "private").chmod(0o700)
                (d / "other").chmod(0o600)
        links = d / "links"
        links.mkdir()
        (links / "alias").symlink_to("../second")
        (links / "dangling").symlink_to("../absent")
        (links / "parent").symlink_to("..")
        compare("links")
        compare("links/alias", "links/dangling")
    compare()
    note = struct.pack("<III8s56x80s", 5, 136, 3, b"CORE", b"sample --demo")
    fixture(d / "sample", 1700000001, note)
    result = run([bin_dir / "core"], [d / "sample"])
    assert result[1].endswith(b"\t# sample --demo\n"), result
