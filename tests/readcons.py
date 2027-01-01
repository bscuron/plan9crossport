"""Compare readcons editing and prompt behavior on isolated pseudo-terminals."""
import errno
import os
from pathlib import Path
import pty
import select
import signal
import sys
import termios


def prompt(command, data):
    args = command + ["-s", "-d", "foo", "prompt"]
    pid, fd = pty.fork()
    if pid == 0:
        try:
            os.execv(args[0], args)
        finally:
            os._exit(127)
    result = bytearray()
    sent = False
    try:
        while True:
            if not select.select([fd], [], [], 5)[0]:
                os.kill(pid, signal.SIGKILL)
                raise TimeoutError((args, result))
            try:
                chunk = os.read(fd, 4096)
            except OSError as exc:
                if exc.errno != errno.EIO:
                    raise
                break
            if not chunk:
                break
            result.extend(chunk)
            if not sent and result.endswith(b": "):
                flags = termios.tcgetattr(fd)[3]
                assert not flags & (termios.ECHO | termios.ICANON), flags
                assert os.write(fd, data) == len(data)
                sent = True
    finally:
        os.close(fd)
        _, status = os.waitpid(pid, 0)
    assert sent and os.WIFEXITED(status), (args, result, status)
    return os.WEXITSTATUS(status), bytes(result)


reference = [str(Path(os.environ.get("PLAN9", "../plan9port")) / "bin/readcons")]
port = sys.argv[1:] or [os.environ.get("NINE", "zig-out/bin/9"), "readcons"]
for data in (b"\n", b"a\x00b\r", b"\xff\n", b"\xc3\xa9\b\n", b"old\x15new\x04",
             b"x\x7f", b"a" * 256 + b"\n"):
    expected = prompt(reference, data)
    actual = prompt(port, data)
    assert expected == actual, (data, expected, actual)
print("readcons private terminal comparisons passed")
