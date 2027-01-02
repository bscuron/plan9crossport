"""pbd writes the final directory name verbatim, with no newline."""
import os
from pathlib import Path
import signal
import subprocess
import tempfile


def exercise(check):
    check([], b"", b"child", directory="parent/child")
    check(["-d", "ignored"], b"ignored", "a b λ".encode(), directory="a b λ")


def exercise_posix(command):
    def run(path, output=subprocess.PIPE, status=0):
        result = subprocess.run(command, cwd=path, stdout=output, stderr=subprocess.PIPE, timeout=10)
        assert (result.returncode, result.stderr) == (status, b""), (command, path, result)
        return result.stdout

    assert run("/") == b"/"
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp).resolve()
        real = root / "actual"
        real.mkdir()
        (root / "link").symlink_to(real)
        assert run(root / "link") == b"actual"
        assert run(real) == b"actual"
        # getwd's 512-byte buffer includes the trailing NUL.
        for size in (511, 512, 513):
            path = root
            while size - len(bytes(path)) > 240:
                path /= "a" * 150
            path /= "z" * (size - len(bytes(path)) - 1)
            path.mkdir(parents=True)
            assert run(path) == (os.fsencode(path.name) if size == 511 else b"???")
        with open(os.devnull, "rb") as readonly:
            run(real, readonly)
        reader, writer = os.pipe()
        os.close(reader)
        try:
            run(real, writer, -signal.SIGPIPE)
        finally:
            os.close(writer)
