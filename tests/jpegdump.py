"""Build the standalone C source and compare binary marker reports."""
from pathlib import Path
import os
import struct
import subprocess as sp
import sys
import tempfile

root = Path(os.getenv("PLAN9", "../plan9port")).resolve()
bin_dir = Path(sys.argv[1] if len(sys.argv) > 1 else "zig-out") / "bin"


def segment(code, data):
    return struct.pack(">BBH", 255, code, len(data) + 2) + data


def run(args):
    result = sp.run(args, capture_output=True, timeout=5)
    return result.returncode, result.stdout, result.stderr


with tempfile.TemporaryDirectory() as tmp:
    ref = Path(tmp) / "jpegdump"
    sp.run(["cc", root / "src/cmd/jpg/jpegdump.c", "-o", ref], check=True)
    path = Path(tmp) / "picture"
    soi, eoi = b"\xff\xd8", b"\xff\xd9"
    header = b"\x08\x00\x20\x01\x00\x01\x03\x21\x00"
    scan = segment(218, b"\x01\x03\x21\x02\x3f\x10")
    entropy = b"\x01\xff\x00hello\xff\xff\xd2world\xff\xd7"
    counts = bytes([1, 2] + [0] * 14)
    dht = segment(196, b"\x00" + counts + b"abc" + b"\x11" + counts + b"def")
    dqt = segment(219, b"\x00" + bytes(range(64)))
    app = segment(225, b"small\x00string\x80abcdefg\0longer string\0ending")
    sample = soi + app + segment(254, b"binary\x00\xff") + dqt + dht
    sample += segment(194, header) + scan + entropy + scan + entropy + eoi
    cases = [sample, sample * 2, b"", b"\x01", soi, soi + b"\xff", eoi + b"x",
             segment(204, b"abc") + segment(4, b"") + eoi,
             segment(219, b"\x12" + bytes(range(128))) + eoi,
             b"\xff\xff\xff\xd8" + eoi]
    cases += [segment(code, header) + eoi for code in range(192, 208) if code not in (196, 204)]
    cases += [sample[:i] for i in (4, 9, 18, 47, 51, 66, 123, 140, 154, 171, 182, 204, 222)]
    for data in [None, *cases]:
        if data is not None:
            path.write_bytes(data)
        for flags in ([], ["-t"], ["-z", "-test"]):
            args = [*flags, path, "ignored"]
            expected = run([ref, *args])
            for cmd in ([bin_dir / "9", "jpegdump"], [bin_dir / "jpegdump"]):
                actual = run([*cmd, *args])
                assert actual == expected, (cmd, flags, data, expected, actual)
    print(f"jpegdump matched {6*(len(cases)+1)} C comparisons")
