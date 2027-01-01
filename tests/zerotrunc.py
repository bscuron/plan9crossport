"""Check zerotrunc's Unix read boundaries and pipe behavior against plan9port."""
import os
from pathlib import Path
import resource
import select
import signal
import subprocess
import tempfile

reference = Path(os.environ.get("PLAN9", "../plan9port")).resolve() / "bin/zerotrunc"
nine = Path(os.environ.get("NINE", "zig-out/bin/9")).absolute()
commands = ((reference,), (nine, "zerotrunc"), (nine.with_name("zerotrunc"),))


def check(run, *args):
    expected = run(commands[0], *args)
    for cmd in commands[1:]:
        actual = run(cmd, *args)
        assert actual == expected, (cmd, args, expected, actual)


def files(cmd, count, limit=None):
    def set_limit():
        signal.signal(signal.SIGXFSZ, signal.SIG_IGN)
        resource.setrlimit(resource.RLIMIT_FSIZE, (limit, limit))

    with tempfile.TemporaryFile(dir=root) as src, tempfile.TemporaryFile(dir=root) as dest:
        if count is None:
            src.write(bytes(range(1, 256)) * 33)
        else:
            src.write(b"\xff" * count)
            src.write(b"\0" + b"tail" * 4096)
        src.seek(0)
        result = subprocess.run([*cmd, "-x", "ignored"], cwd=root, stdin=src, stdout=dest,
                                stderr=subprocess.PIPE, timeout=10,
                                preexec_fn=set_limit if limit is not None else None)
        dest.seek(0)
        return result.returncode, result.stderr, dest.read(), src.tell()


def read_error(cmd):
    directory = os.open(root, os.O_RDONLY)
    try:
        result = subprocess.run(cmd, cwd=root, stdin=directory, capture_output=True, timeout=10)
        return result.returncode, result.stdout, result.stderr
    finally:
        os.close(directory)


def broken_pipe(cmd, restore):
    reader, writer = os.pipe()
    os.close(reader)
    try:
        result = subprocess.run(cmd, cwd=root, input=b"abc\0", stdout=writer, timeout=10,
                                stderr=subprocess.PIPE, restore_signals=restore)
        return result.returncode, result.stderr
    finally:
        os.close(writer)


def pipe(cmd):
    with subprocess.Popen(cmd, cwd=root, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, bufsize=0) as child:
        try:
            child.stdin.write(b"abc\xff")
            assert select.select([child.stdout], [], [], 5)[0], cmd
            first = child.stdout.read(4)
            child.stdin.write(b"xyz\0ignored")
            # The writer stays open. The zero byte must suffice for exit.
            return child.wait(timeout=5), first, child.stdout.read(), child.stderr.read()
        finally:
            if child.poll() is None:
                child.kill()


with tempfile.TemporaryDirectory() as root:
    for count in (None, 0, 1, 4095, 4096, 4097, 8192, 16385):
        check(files, count)
    for limit in (0, 3, 4096, 4097):
        check(files, 8200, limit)
    check(broken_pipe, True)
    check(broken_pipe, False)
    check(pipe)
    check(read_error)
