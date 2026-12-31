#!/usr/bin/env python3
"""Check interactive and unattended .Z replacement in a temporary directory."""
import errno
import os
from pathlib import Path
import pty
import select
import signal
import stat
import subprocess
import tempfile

nine = os.path.abspath(os.environ.get("NINE", "zig-out/bin/9"))


def interactive(directory, reply):
    pid, fd = pty.fork()
    if not pid:
        os.chdir(directory)
        os.execl(nine, nine, "compress", "sample")
    data = b""
    try:
        sent = False
        while True:
            if not select.select([fd], [], [], 10)[0]:
                os.kill(pid, signal.SIGKILL)
                raise TimeoutError(data)
            try:
                block = os.read(fd, 1024)
            except OSError as error:
                if error.errno != errno.EIO:
                    raise
                break
            if not block:
                break
            data += block
            if not sent and b"do you wish to overwrite sample.Z (y or n)? " in data:
                os.write(fd, reply + b"\n")
                sent = True
    finally:
        os.close(fd)
        _, status = os.waitpid(pid, 0)
    assert sent and status == 0, (status, data)
    return data


with tempfile.TemporaryDirectory() as directory:
    source = Path(directory, "sample")
    output = Path(directory, "sample.Z")
    payload = b"compress me\n" * 1024
    source.write_bytes(payload)
    source.chmod(0o640)
    os.utime(source, (1000000000, 1100000000))
    output.write_bytes(b"untouched")
    result = subprocess.run([nine, "compress", "sample"], cwd=directory,
                            input=b"y\n", capture_output=True, timeout=10, check=True)
    assert result.stderr == b"sample.Z already exists;\tnot overwritten\n"
    assert output.read_bytes() == b"untouched"
    assert b"not overwritten" in interactive(directory, b"n")
    assert output.read_bytes() == b"untouched"
    before = source.stat()
    assert b"not overwritten" not in interactive(directory, b"yes")
    after = output.stat()
    assert stat.S_IMODE(after.st_mode) == 0o640
    assert (before.st_uid, before.st_gid) == (after.st_uid, after.st_gid)
    assert (before.st_atime, before.st_mtime) == (after.st_atime, after.st_mtime)
    assert subprocess.check_output([nine, "uncompress", "-c", "sample.Z"],
                                   cwd=directory) == payload
    assert source.read_bytes() == payload
