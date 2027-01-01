"""Compare echo's raw arguments, short writes and failed writes with lib9."""
import os
from pathlib import Path
import resource
import select
import signal
import subprocess
import sys
import tempfile
import time

reference = Path(os.environ.get("PLAN9", "../plan9port")).resolve() / "bin/echo"
nine = Path(os.environ.get("NINE", "zig-out/bin/9")).absolute()
commands = ((nine, "echo"), (nine.with_name("echo"),))


def check(*args, limit=None):
    def set_limit():
        signal.signal(signal.SIGXFSZ, signal.SIG_IGN)
        resource.setrlimit(resource.RLIMIT_FSIZE, (limit, limit))

    def run(*cmd):
        with tempfile.TemporaryFile() as dest:
            result = subprocess.run([*cmd, *args], stdout=dest, stderr=subprocess.PIPE,
                                    preexec_fn=set_limit if limit is not None else None,
                                    timeout=10)
            dest.seek(0)
            return result.returncode, dest.read(), result.stderr

    expected = run(reference)
    if limit is not None:
        # lib9's p9write returns a positive count after partial progress,
        # even when the next write fails. Only an initial failure reports.
        no_newline = args and os.fsencode(args[0]) == b"-n"
        line = b" ".join(map(os.fsencode, args[1:] if no_newline else args))
        if not no_newline:
            line += b"\n"
        code, data, err = expected
        if code or data != line[:limit] or bool(err) != (limit == 0 and bool(line)):
            raise AssertionError((reference, limit, code, len(data), err))
    for cmd in commands:
        actual = run(*cmd)
        if actual != expected:
            raise AssertionError((cmd, limit, len(expected[1]), len(actual[1]),
                                  expected[0], actual[0], expected[2], actual[2]))


def interrupted_pipe(cmd):
    # Withhold the reader until bytes are pending and the writer has
    # actually stopped. On Linux this can force write to return a short
    # count. BSD may instead resume the syscall. Both must deliver it all.
    words = (b"a" * 100_000, b"b" * 100_000)
    expected = b" ".join(words) + b"\n"
    options = {"pipesize": 4096} if sys.version_info >= (3, 10) else {}
    proc = subprocess.Popen([*cmd, *words], stdout=subprocess.PIPE,
                            stderr=subprocess.PIPE, **options)
    try:
        if not select.select([proc.stdout], [], [], 5)[0]:
            raise AssertionError((cmd, "pipe stayed empty"))
        os.kill(proc.pid, signal.SIGSTOP)
        deadline = time.monotonic() + 5
        while True:
            pid, status = os.waitpid(proc.pid, os.WUNTRACED | os.WNOHANG)
            if pid:
                if not os.WIFSTOPPED(status):
                    proc.returncode = os.waitstatus_to_exitcode(status)
                    raise AssertionError((cmd, "writer exited before stop", proc.returncode))
                break
            if time.monotonic() >= deadline:
                raise AssertionError((cmd, "writer did not stop"))
            time.sleep(.01)
        proc.send_signal(signal.SIGCONT)
        data, err = proc.communicate(timeout=10)
        if proc.returncode or err or data != expected:
            raise AssertionError((cmd, "interrupted write", proc.returncode, len(data), err))
    finally:
        if proc.poll() is None:
            proc.kill()
            proc.wait(timeout=5)
        proc.stdout.close()
        proc.stderr.close()


for words in ((), ("-n",), ("-n", "-n", "ø", "", "a"), ("-e", "--", r"\n"),
              ("a" * 8192, "b" * 8192), (b"\xff", b"\x80a")):
    check(*words)
check("-n", limit=0)
for n in (0, 2, 8193):
    check("hello", "b" * 16384, limit=n)
for command in ((reference,), *commands):
    interrupted_pipe(command)
