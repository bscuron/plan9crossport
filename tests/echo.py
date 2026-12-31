"""Compare echo's raw arguments, short writes and failed writes with lib9."""
import os
from pathlib import Path
import resource
import signal
import subprocess
import tempfile

reference = Path(os.environ.get("PLAN9", "../plan9port")).resolve() / "bin/echo"
nine = Path(os.environ.get("NINE", "zig-out/bin/9")).absolute()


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
    for cmd in ((nine, "echo"), (nine.with_name("echo"),)):
        actual = run(*cmd)
        if actual != expected:
            raise AssertionError((cmd, limit, expected, actual))


for words in ((), ("-n",), ("-n", "-n", "ø", "", "a"), ("-e", "--", r"\n"),
              ("a" * 8192, "b" * 8192), (b"\xff", b"\x80a")):
    check(*words)
for n in (0, 2, 8193):
    check("hello", "b" * 16384, limit=n)
