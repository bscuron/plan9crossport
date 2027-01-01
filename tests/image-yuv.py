"""Compare sized Abekas inputs and operand diagnostics with Plan 9 yuv."""
import os
from pathlib import Path
import subprocess as sp
import tempfile

source = Path(os.environ["PLAN9"]).resolve() / "bin"
ported = Path(os.environ.get("NINE", "zig-out/bin/9")).resolve().parent


def check(args, stdin=None):
    def run(directory):
        program = directory / "yuv"
        if isinstance(stdin, Path):
            with stdin.open("rb") as f:
                return sp.run([program, *args], cwd=cwd, stdin=f, capture_output=True, timeout=10)
        return sp.run([program, *args], cwd=cwd, input=stdin, capture_output=True, timeout=10)

    a, b = map(run, (source, ported))
    assert a.returncode == b.returncode and a.stderr == b.stderr, (
        args, a.returncode, b.returncode, a.stderr, b.stderr)
    assert a.stdout == b.stdout, (args, len(a.stdout), len(b.stdout))
    return a


with tempfile.TemporaryDirectory() as cwd:
    frame = Path(cwd, "frame")
    Path(cwd, "bad").write_bytes(b"bad")
    for height in (486, 576):
        for bits in (8, 10):
            # Include out-of-range luma and chroma and nonzero low bits.
            data = bytes(range(256)) * ((720 * height * bits // 4 + 255) // 256)
            data = data[:720 * height * bits // 4]
            frame.write_bytes(data)
            p = check(["-39", "frame"])
            assert len(p.stdout) == 60 + 3 * 720 * height
            check(["-9k"], frame)

    # A pipe reports no file length. Both commands reject it without
    # buffering a frame, unlike stdin redirected from a regular file.
    assert check(["-d"], data).returncode == 1
    for args in [["frame", "bad"], ["missing", "bad"], ["bad/child", "bad"],
                 ["bad", "frame"], ["missing", "frame", "bad"], ["."]]:
        check(["-d", *args])
