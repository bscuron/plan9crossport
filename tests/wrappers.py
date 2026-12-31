"""Compare shell wrappers with their native commands on temporary files."""
import os
from pathlib import Path
import subprocess as sp
import sys
import tempfile

ref = Path(os.environ["PLAN9"]).resolve() / "bin"
port = Path(sys.argv[1] if len(sys.argv) > 1 else "zig-out/bin").resolve()
env = dict(os.environ, PLAN9=str(ref.parent), PATH=str(ref) + os.pathsep + os.environ["PATH"])


def compare(cmd, *args, data=b""):
    def run(argv):
        p = sp.run([*argv, *args], cwd=root, env=env, input=data, capture_output=True, timeout=10)
        return p.returncode, p.stdout, p.stderr
    expected = run([ref / cmd])
    for invocation in [[port / cmd], [port / "9", cmd]]:
        got = run(invocation)
        assert got == expected, (invocation, args, expected, got)


with tempfile.TemporaryDirectory() as home:
    root = Path(home)
    compare("g")
    compare("g", "-c", "hello")
    compare("g", "-L", "hello")
    for name in ["hello.c", "hello.go", "hello.ta.h", "hello.tab.c", ".hello.c", "hello.txt"]:
        (root / name).write_text("hello\n-world\n")
    compare("g", "hello")
    compare("g", "--", "-world")
    compare("g", "-c", "hello")
    compare("g", "-hci", "Hello")
    compare("g", "-L", "missing")
    compare("g", "-cl", "hello", "hello.c")
    compare("g", "-e", "hello", "hello.c")
    compare("g", "hello", "hello.txt", "hello.tab.c")
    for name in ["file name", "café"]:
        (root / name).write_text("hello\n-world\n")
    compare("lc")
    compare("lc", "-a")
    compare("lc", "-r", "hello.c", "hello.go")
    compare("lc", "nosuch")
    compare("nobs", data=b"A\x08A\n_\x08B\x08B\n")
    compare("nobs", data="é\x08e\n".encode())
    compare("nobs", data=b"z\x08x")

def terminal(cmd, *args, cols=22):
    import errno
    import pty
    import termios

    def run(argv):
        pid, fd = pty.fork()
        if pid == 0:
            os.chdir(root)
            termios.tcsetwinsize(1, (25, cols))
            os.execve(argv[0], [*argv, *args], env)
        output = bytearray()
        try:
            while chunk := os.read(fd, 4096):
                output.extend(chunk)
        except OSError as ex:
            if ex.errno != errno.EIO:
                raise
        finally:
            os.close(fd)
        _, status = os.waitpid(pid, 0)
        return os.waitstatus_to_exitcode(status), bytes(output)

    expected = run([ref / cmd])
    for invocation in [[port / cmd], [port / "9", cmd]]:
        got = run(invocation)
        assert got == expected, (invocation, args, expected, got)


with tempfile.TemporaryDirectory() as home:
    root = Path(home)
    env["sysname"] = "example"
    env.pop("winid", None)
    terminal("label", "hello", "world")
    terminal("label", "α\nsecond")
    terminal("awd")
    terminal("awd", "custom")
    terminal("awd", "-invalid")
    (root / "words").write_text("one\ntwo\nthree\nfour\nfive\nsix\n")
    for name in ["one", "two", "three", "four", "five", "six"]:
        (root / name).touch()
    terminal("lc")
    terminal("mc", "words")
    terminal("mc", "-8", "words")
    terminal("mc", "words", cols=5)
    terminal("mc", "words", cols=80)
