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

    # Extension parsing precedes image conversion. An unknown block ends
    # the strip with a warning, but an unknown extension fails the read.
    gif = header[:10] + b"\x80\0\0" + bytes(3) + b"\xff\xff\xff"
    frame = b",\0\0\0\0\1\0\1\0\0\2\2\x44\1\0"
    app = b"!\xff\x0bNETSCAPE2.0"
    for body in [b"!", b"!\1", b"!\xff", b"!\xff\6abc", b"!\xf9\xff",
                 b"!\xfe\4xx", b"!\x11", b"\n", frame + b"\1", frame + b"!\x11",
                 b"!\xf9\5\0\0\0\0\0" + frame, app + b"\0" + frame,
                 b"!\xfe\3abc\0" + frame, b"!\1\x0c" + bytes(12) + b"\0" + frame,
                 frame * 2 + b";"]:
        for args in ([], ["-9"]):
            a, b = (result(directory, "gif", args, gif + body) for directory in (source, ported))
            assert a == b, (body, args, a, b)

    # Output image descriptors retain their position within the logical
    # GIF screen, including when converting a transparent first image.
    positioned = gif[:6] + b"\20\0\21\0" + gif[10:]
    tile = b",\3\0\4\0" + frame[5:]
    for control in (b"", b"!\xf9\4\1\0\0\0\0"):
        for flag in ("-9", "-9k", "-39", "-c", "-t"):
            a, b = (result(directory, "gif", [flag], positioned + control + tile + b";")
                    for directory in (source, ported))
            assert a == b and a[0] == 0, (flag, control, a, b)

    # Marker offsets are one-based across entire pairs. APP1 contains an
    # embedded EOI byte sequence which must not terminate the JPEG.
    counts = b"\1" + bytes(15)
    jpg = (b"\xff\xd8\xff\xe1\0\5\xff\xd9!\xff\xdb\0\x43\0" + b"\1" * 64
           + b"\xff\xc0\0\x0b\10\0\1\0\1\1\1\x11\0"
           + b"\xff\xc4\0\x26\0" + counts + b"\10\x10" + counts + b"\0"
           + b"\xff\xda\0\10\1\1\0\0\x3f\0\x40\x3f\xff\xd9")
    soi = b"\xff\xd8"
    for args, data in [
        ([], soi + b"\xff\xd9"), ([], soi + b"\xff\x00"),
        ([], soi + b"\xff\xe1\0\1"), ([], soi + b"\xff\xc3\0\2"),
        ([], soi + b"\xff\xfe\0\3xT"), ([], soi + b"\xff\xfe\0\3x\0\0\xff\0"),
        (["-9k"], soi + b"\0\0" + jpg[2:]), (["-f9k"], jpg),
        (["-f9k"], jpg + b"x"), (["-f9k"], jpg + soi + b"\xff\xd9"),
        (["-f9k"], jpg + b"\0\0" + jpg),
        (["-F9k"], jpg * 2 + b"x"), (["-F9k"], jpg * 3 + b"x"),
    ]:
        a, b = (result(directory, "jpg", args, data) for directory in (source, ported))
        assert a == b, (args, data, a, b)

    # Errors in complete table and frame segments take precedence over a
    # missing end marker, even if this is the second field in the input.
    frame = b"\xff\xc0\0\x0b\10\0\1\0\1\1\1\x11\0"
    bad_scan = b"\xff\xda\0\10\2\1\0\0\x3f\0"
    for segment in [
        b"\xff\xdb\0\3\x21", b"\xff\xdb\0\3\x14",
        b"\xff\xdb\0\x44\0" + bytes(64) + b"\4",
        b"\xff\xc4\0\3\x30", b"\xff\xc4\0\3\6",
        frame + b"\xff\xc4\0\3\2", frame[:-2] + b"\0\0",
        frame.replace(b"\xc0", b"\xc2") + bad_scan.replace(b"\x3f", b"\0"),
        bad_scan, frame + bad_scan, b"\xff\xe0\0\11JFIF\0\2\1",
    ]:
        for args, prefix in [([], b""), (["-f"], jpg)]:
            a, b = (result(directory, "jpg", args, prefix + soi + segment)
                    for directory in (source, ported))
            assert a == b and a[0] == 1, (args, segment, a, b)

    # A large APP2 segment spans the reader buffer. Its embedded FF bytes
    # must not change scan detection or offsets.
    app2 = b"\xff\xe2\xff\xff" + b"\xff" * 65533
    a, b = (result(directory, "jpg", ["-9"], soi + app2 + jpg[2:]) for directory in (source, ported))
    assert a == b and a[0] == 0, (a, b)
