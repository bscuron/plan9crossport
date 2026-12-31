"""Check ELF core summaries with synthetic notes and no process memory."""
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile

bin_dir = Path(sys.argv[1] if len(sys.argv) > 1 else "zig-out/bin").resolve()
reference = Path(os.environ["PLAN9"]) / "bin" / "core"


def fixture(path, stamp, note=b""):
    hdr = struct.pack("<16sHHIQQQIHHHHHH", b"\x7fELF\x02\x01\x01", 4, 62,
                      1, 0, 64, 0, 0, 64, 56, 1, 0, 0, 0)
    ph = struct.pack("<IIQQQQQQ", 4, 4, 120, 0, 0, len(note), len(note), 4)
    path.write_bytes(hdr + ph + note)
    os.utime(path, (stamp, stamp))


def run(cmd, args):
    p = subprocess.run([*cmd, *args], capture_output=True, timeout=10,
                       env=dict(os.environ, COREDIR=str(d)))
    return p.returncode, p.stdout, p.stderr


with tempfile.TemporaryDirectory() as root:
    d = Path(root)
    fixture(d / "first", 1600000000)
    fixture(d / "second", 1700000000)
    (d / "other").write_text("ordinary text\n" * 10)
    for args in ([], [d], [d / "first"], [d / "other"], [d / "missing"], ["-x"]):
        expected = run([reference], args)
        for cmd in ([bin_dir / "core"], [bin_dir / "9", "core"]):
            got = run(cmd, args)
            assert got == expected, (args, got, expected)
    note = struct.pack("<III8s56x80s", 5, 136, 3, b"CORE", b"sample --demo")
    fixture(d / "sample", 1700000001, note)
    result = run([bin_dir / "core"], [d / "sample"])
    assert result[1].endswith(b"\t# sample --demo\n"), result
