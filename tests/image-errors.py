"""Compare image reader diagnostics and operand recovery without a display."""
import os
from pathlib import Path
import subprocess as sp
import tempfile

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
