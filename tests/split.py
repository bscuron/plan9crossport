"""Compare split diagnostics and the contents of every generated piece."""
import os
from pathlib import Path
import resource
import signal
import subprocess
import tempfile

reference = Path(os.environ.get("PLAN9", "../plan9port")).resolve() / "bin/split"
nine = Path(os.environ.get("NINE", "zig-out/bin/9")).absolute()


def limit_size():
    signal.signal(signal.SIGXFSZ, signal.SIG_IGN)
    resource.setrlimit(resource.RLIMIT_FSIZE, (4, 4))


def check(data, *args, limit=False):
    def run(*cmd):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            (root / "input").write_bytes(data)
            result = subprocess.run([*cmd, *args], input=data, capture_output=True, cwd=root,
                                    timeout=10, preexec_fn=limit_size if limit else None)
            pieces = {p.name: p.read_bytes() for p in root.iterdir() if p.name != "input"}
            return result.returncode, result.stdout, result.stderr, pieces

    ref = run(reference)
    for command in ((nine, "split"), (nine.with_name("split"),)):
        actual = run(*command)
        assert actual == ref, (args, command, repr(actual)[:200], repr(ref)[:200])


for n in ("-1", "0", "+2xx", "010", "09", "0x2", "4294967298"):
    check(b"row\n" * 13 + b"tail", "-n", n)
for size in (8191, 8192, 8193, 16384):
    line = b"x" * size + b"\nnext\n"
    check(line, "-l1")
    check(b"first\n" + line, "-n1", "input")
    check(b"first\n" + line, "-e", ".")
check(b"no newline")
check(b"left\0right\nnext\n", "-n1")
check(b"Start Foo\na\nSTART Bar\nb\n", "-ix", "-e", "^start (.*)", "-s", ".txt")
check(b"ignore\nstart\nkept\nlast", "-e", "^start")
check(b"", ".")
check(b"", "input/child")
check(b"bad\n", "-f", "input/child")
check(b"data\nmore\n", "-n1", limit=True)
check(b"word\n" * 3000, limit=True)
