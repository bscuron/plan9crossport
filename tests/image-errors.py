"""Compare image reader diagnostics and operand recovery without a display."""
import os
from pathlib import Path
import subprocess as sp
import tempfile
import struct
import zlib

source = Path(os.environ["PLAN9"]).resolve() / "bin"
ported = Path(os.environ.get("NINE", "zig-out/bin/9")).resolve().parent


def result(directory, fmt, args, data=b""):
    program = directory / fmt
    p = sp.run([program, "-d", *args], input=data, capture_output=True, cwd=cwd, timeout=5)
    # sysfatal includes argv[0], which differs between the two installations.
    return p.returncode, p.stdout, p.stderr.replace(bytes(program), fmt.encode())


with tempfile.TemporaryDirectory() as cwd:
    header = b"GIF89a\1\0\1\0\0\0\0"
    cases = {
        "gif": [header, header + b",", header[:10] + b"\x80\0\0", b"unknown format"],
        "jpg": [b"\0\0!", b"\xff\xd8", b"\xff\xd9"],
        "png": [b"\x89PNG\r\n\x1a\n" + b"\0\0\0\rIHDR" + bytes(17)],
        "bmp": [],
        "yuv": [],
    }
    for fmt, samples in cases.items():
        for data in [b"", b"bad", *samples]:
            Path(cwd, "invalid").write_bytes(data)
            for args in ([], ["invalid", "missing"]):
                a, b = (result(directory, fmt, args, data) for directory in (source, ported))
                assert a == b, (fmt, args, data, a, b)

    # Build chunks locally to exercise the png command's reader in order,
    # with fresh checksums so each error reaches the intended parse stage.

    def chunk(tag, payload):
        return struct.pack(">I", len(payload)) + tag + payload + struct.pack(">I", zlib.crc32(tag + payload))

    def ihdr(w=1, color=0, depth=8, comp=0, filt=0, interlace=0):
        return chunk(b"IHDR", struct.pack(">IIBBBBB", w, 1, depth, color, comp, filt, interlace))

    magic = b"\x89PNG\r\n\x1a\n"
    pixels = chunk(b"IDAT", zlib.compress(b"\0\2"))
    end = chunk(b"IEND", b"")
    for body in [b"", end, ihdr()[:11], ihdr()[:-1], ihdr(w=0), ihdr(color=5),
                 ihdr(comp=1), ihdr(filt=2), ihdr(interlace=1), ihdr(),
                 ihdr() + chunk(b"EXTR", b"") + pixels + end,
                 ihdr() + chunk(b"PLTE", b"ab") + pixels + end,
                 ihdr() + chunk(b"PLTE", b"abc") + pixels + end,
                 ihdr() + chunk(b"IDAT", zlib.compress(b"\5\0")) + end,
                 ihdr() + chunk(b"IDAT", b"not zlib") + end,
                 ihdr() + chunk(b"IDAT", zlib.compress(b"\0")) + end,
                 ihdr() + pixels, ihdr() + chunk(b"eXTR", b"") + pixels + end,
                 ihdr(color=3) + pixels + end,
                 ihdr() + chunk(b"PLTE", b"abcdefRGB") + pixels + end]:
        a, b = (result(directory, "png", ["-D9"], magic + body) for directory in (source, ported))
        assert a == b, (body, a, b)
