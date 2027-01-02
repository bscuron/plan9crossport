"""Compare netkey's private terminal, redirected responses and diagnostics."""
import errno
import os
from pathlib import Path
import pty
import select
import signal
import subprocess
import tempfile
import termios


def session(command, password, challenges):
    # Keep the controlling tty separate from all three standard streams.
    with tempfile.TemporaryFile() as out, tempfile.TemporaryFile() as err:
        pid, fd = pty.fork()
        if pid == 0:
            try:
                os.environ.pop("service", None)
                # Keep the slave open between calls to readcons on BSD.
                os.set_inheritable(os.dup(0), True)
                os.dup2(os.open(os.devnull, os.O_RDONLY), 0)
                os.dup2(out.fileno(), 1)
                os.dup2(err.fileno(), 2)
                os.execv(command[0], command)
            finally:
                os._exit(127)

        answers = [password, *challenges, b""]
        transcript = bytearray()
        sent = 0
        try:
            while True:
                if not select.select([fd], [], [], 5)[0]:
                    os.kill(pid, signal.SIGKILL)
                    raise TimeoutError((command, transcript))
                try:
                    chunk = os.read(fd, 4096)
                except OSError as exc:
                    if exc.errno != errno.EIO:
                        raise
                    break
                if not chunk:
                    break
                transcript.extend(chunk)
                if not transcript.endswith(b"challenge: " if sent else b"password: "):
                    continue
                flags = termios.tcgetattr(fd)[3] & (termios.ECHO | termios.ICANON)
                if sent:
                    assert flags == termios.ECHO | termios.ICANON, flags
                    # Each response must be visible before the next input.
                    assert out.tell() == (sent - 1) * len(b"response: 00000000\n")
                else:
                    assert not flags, flags
                answer = answers[sent] + b"\n"
                assert os.write(fd, answer) == len(answer)
                sent += 1
        finally:
            os.close(fd)
            _, status = os.waitpid(pid, 0)
        assert sent == len(answers) and status == 0, (command, transcript, status)
        out.seek(0)
        err.seek(0)
        return bytes(transcript), out.read(), err.read()


def rejected(command, args, service):
    result = subprocess.run(command + args, env=dict(os.environ, service=service),
                            stdin=subprocess.DEVNULL, capture_output=True,
                            start_new_session=True, timeout=5)
    assert result.returncode == 1
    return result.stdout, result.stderr


reference = [str(Path(os.environ.get("PLAN9", "../plan9port")) / "bin/netkey")]
nine = Path(os.environ.get("NINE", "zig-out/bin/9"))
ports = [[str(nine), "netkey"], [str(nine.with_name("netkey"))]]
for args, service in [([], "cpu"), (["--"], "cpu"), (["-x"], "cpu"),
                      (["-"], ""), (["file"], ""), (["--", "file"], "")]:
    expected = rejected(reference, args, service)
    for port in ports:
        actual = rejected(port, args, service)
        assert actual == expected, (port, args, expected, actual)

# Without a controlling terminal, sysfatal prefixes the error with argv[0].
stdout, stderr = rejected(reference, [], "")
suffix = stderr.removeprefix(os.fsencode(reference[0]))
assert suffix.startswith(b": reading password: "), stderr
for port in ports:
    assert rejected(port, [], "") == (stdout, os.fsencode(port[-1]) + suffix)

for password in (b"", b"a", b"password", b"123456789", b"\xff\xc3\xa9",
                 b"0123456789abcdef", b"abcdefghijklmnopqrstuvwxyz0",
                 b"abcdefghijklmnopqrstuvwxyz0123456789"):
    challenges = [b"12345", b"0987654321xyz", b" -55", b"junk", b"+010", b"2147483648"]
    expected = session(reference, password, challenges)
    for port in ports:
        actual = session(port, password, challenges)
        assert actual == expected, (port, password, expected, actual)
print("netkey private terminal comparisons passed")
