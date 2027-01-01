"""Compare auxclog diagnostics, retry counts, record framing and log effects."""
import os
from pathlib import Path
import resource
import select
import signal
import struct
import subprocess
import tempfile
import time

reference = Path(os.environ.get("PLAN9", "../plan9port")).resolve() / "bin/auxclog"
nine = Path(os.environ.get("NINE", "zig-out/bin/9")).absolute()


def environment(tmp):
    # Use a fixed UTC+01:30 zone independently of the host and TZ.
    zone = Path(tmp) / "zone"
    zone.write_bytes(b"TZif" + bytes(16)
                     + struct.pack(">6I", 0, 0, 0, 1, 1, 4)
                     + struct.pack(">iBiBB", 0, 0, 5400, 0, 0) + b"TST\0")
    return dict(os.environ, timezone=str(zone))


def limit_size():
    signal.signal(signal.SIGXFSZ, signal.SIG_IGN)
    resource.setrlimit(resource.RLIMIT_FSIZE, (1, 1))


def check(*args, data=b"one\ntwo\npartial", prefix=None, limited=False):
    def run(*cmd, executable=None):
        with tempfile.TemporaryDirectory() as tmp:
            log = Path(tmp) / "log"
            if prefix is not None:
                log.write_bytes(prefix)
            Path(tmp, "console").write_bytes(data)
            start = int(time.time())
            result = subprocess.run([*cmd, *args], executable=executable, cwd=tmp, env=environment(tmp),
                                    input=data, capture_output=True, timeout=10,
                                    preexec_fn=limit_size if limited else None)
            end = int(time.time())
            records = None
            if log.exists():
                content = log.read_bytes()
                if prefix is not None:
                    assert content.startswith(prefix)
                    content = content[len(prefix):]
                valid = {time.asctime(time.gmtime(t + 5400))[:19].encode() + b": "
                         for t in range(start - 1, end + 2)}
                records = []
                for record in content.split(b"\n")[:-1]:
                    assert record[:21] in valid, (cmd, record[:21], valid)
                    records.append(record[21:])
                assert not content or content.endswith(b"\n")
            return result.returncode, result.stdout, result.stderr, records

    for cmd in ((nine, "auxclog"), (nine.with_name("auxclog"),)):
        # The original prints argv[0] verbatim, including any directory.
        expected = run(cmd[-1], executable=reference)
        actual = run(*cmd)
        if expected != actual:
            raise AssertionError((cmd, args, len(data), repr(expected)[:256],
                                  repr(actual)[:256]))


check()
check("-")
check("-", "log", "extra")
check("missing", "log")
check("console/file", "log")
check("missing-☃", "log")
check(b"bad-\x80x", "log")
check(".", "log")
check("-", ".")
check("-", "log", prefix=b"x", limited=True)
check("-", "console/file")
check("-", "missing/log")
check("-", "missing/log", data=b"incomplete")
check("-", "missing/log", data=b"x" * 8192 + b"\n\n")
for source in ("-", "console"):
    check(source, "log", data=b"")
    check(source, "log", prefix=b"saved\n")
    check(source, "log", data=b"\nhello\0gone\nA\r\n" + "雪\n".encode())
    check(source, "log", data=b"a\x80b\nend\xe2\x82\n" + b"\x80" * 8191 + b"\n")
    for n in (8191, 8192, 8193, 16384, 16385):
        check(source, "log", data=b"short\n" + b"X" * n + b"\nlast\npartial")


def recover(*cmd, executable=None):
    # The first complete line should survive a transient open failure.
    with tempfile.TemporaryDirectory() as tmp:
        with subprocess.Popen([*cmd, "-", "dir/log"], executable=executable,
                              cwd=tmp, env=environment(tmp), stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE) as p:
            try:
                assert select.select([p.stderr], [], [], 10)[0]
                first = p.stderr.readline()
                Path(tmp, "dir").mkdir()
                out, err = p.communicate(b"saved\n", timeout=10)
            finally:
                if p.poll() is None:
                    p.kill()
        return p.returncode, out, first + err, Path(tmp, "dir/log").read_bytes()[21:]


for cmd in ((nine, "auxclog"), (nine.with_name("auxclog"),)):
    assert recover(*cmd) == recover(cmd[-1], executable=reference)


def fifo(*cmd, executable=None):
    with tempfile.TemporaryDirectory() as tmp:
        log = Path(tmp, "fifo")
        os.mkfifo(log)
        fd = os.open(log, os.O_RDONLY | os.O_NONBLOCK)
        try:
            result = subprocess.run([*cmd, "-", "fifo"], executable=executable,
                                    cwd=tmp, env=environment(tmp), input=b"pipe\n", capture_output=True,
                                    timeout=10)
            return result.returncode, result.stdout, result.stderr, os.read(fd, 256)[21:]
        finally:
            os.close(fd)


for cmd in ((nine, "auxclog"), (nine.with_name("auxclog"),)):
    assert fifo(*cmd) == fifo(cmd[-1], executable=reference)
