"""Compare BMP palette, run and bitfield handling with the pinned LP64 reader."""
import os
from pathlib import Path
import struct
import subprocess as sp
import tempfile

source = Path(os.environ["PLAN9"]).resolve() / "bin"
ported = Path(os.environ.get("NINE", "zig-out/bin/9")).resolve().parent


def bmp(bits, mode, width, height, raw, palette=b"", offset=160, important=0):
    data = struct.pack("<2sIII IiiHHIIiiII", b"BM", offset + len(raw), 0, offset,
                       40, width, height, 1, bits, mode, len(raw), 0, 0, 0, important)
    # sizeof(Infohdr) + DIB size in readbmp.c
    if palette:
        data = data.ljust(144, b"\0") + palette
    assert len(data) <= offset
    return data.ljust(offset, b"\0") + raw


colors = b"abcdEFGHijklMNOP"
pictures = [
    bmp(32, 3, 2, 1, b"abcdefgh", struct.pack("<III", 255, 65280, 0xff000000)),
    bmp(16, 3, 2, 1, b"abcd", struct.pack("<III", 31, 992, 31744)),
    bmp(16, 3, 2, 1, b"abcd", bytes(12)),
    bmp(8, 1, 4, 2, b"\1\1\0\2\1\0\1\0\0\0\2\2\0\1", colors),
    bmp(4, 2, 4, 2, b"\1\x10\0\2\1\0\1\0\0\0\2\x23\0\1", colors),
    bmp(8, 1, 4, 2, b"\0\2\1\1\2\3\0\1", colors),
    bmp(4, 2, 4, 1, b"\0\3\x01\x20\0\1", colors),
    bmp(24, 1, 2, 1, b"abcdefgh"),
    bmp(24, 0, 2, 1, b"abcdefgh", offset=54),
    # Bgetc returns -1 at EOF. Row padding can be missing, and
    # truncated channels and palette indices are filled with 0xff.
    bmp(24, 0, 2, 1, b"abcdef", offset=54),
    bmp(24, 0, 2, 2, b"abcdefghij", offset=54),
    bmp(1, 0, 2, 2, b"\x40\0\0\0", colors),
    bmp(4, 0, 2, 1, b"\x12", colors * 4, offset=208),
    bmp(8, 0, 2, 1, b"\x02", colors * 64, offset=1168),
    # Truncated palettes leave Bgetc either at EOF or ready to read
    # again, which changes whether Bseek can rewind a pipe.
    *(bmp(bits, 0, 2, 1, b"\x01" * n, colors) for bits in (4, 8) for n in (1, 2, 3)),
    # biClrImportant overrides the default palette entry count.
    bmp(4, 0, 2, 1, b"\x01", colors, important=4),
    # The readbmp.c switch has no default. A depth without a loader
    # keeps the zero-filled RGB buffer, whatever the pixel data.
    bmp(2, 0, 2, 1, b"abcd", colors),
    bmp(48, 0, 2, 1, b"abcdefghijkl"),
]
with tempfile.TemporaryDirectory() as cwd:
    for i, data in enumerate(pictures):
        Path(cwd, "input").write_bytes(data)
        for flags in ("-39", "-9k", "-c"):
            for args in ([], ["input"]):
                a, b = (sp.run([directory / "bmp", flags, *args], cwd=cwd, input=data,
                               capture_output=True, timeout=5) for directory in (source, ported))
                assert a.returncode == 0 and (a.stdout, a.stderr, a.returncode) == (
                    b.stdout, b.stderr, b.returncode), (i, flags, args, a, b)
