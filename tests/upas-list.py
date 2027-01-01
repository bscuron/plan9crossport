"""Compare installed filterkit commands and their 9 dispatch with PLAN9 C."""
import os
from pathlib import Path
import shutil
import subprocess as sp
import sys
import tempfile

install = Path(sys.argv[1] if len(sys.argv) > 1 else "zig-out").resolve() / "bin"
plan = Path(os.environ["PLAN9"]).resolve()
env = dict(os.environ, PATH=str(plan / "bin") + os.pathsep + os.environ["PATH"])


def invoke(cmd, args):
    p = sp.run([*cmd, *args], capture_output=True, env=env, timeout=10)
    name = str(cmd[-1]).encode()
    return p.returncode, p.stdout, p.stderr.replace(name, b"CMD")


def compare(args, initial):
    results = []
    path = Path("rules")
    for cmd in (["./list"], [install / "upas/list"], [install / "9", "upas/list"]):
        path.unlink(missing_ok=True)
        if initial is not None:
            path.write_bytes(initial)
        result = invoke(cmd, args)
        results.append((result, path.read_bytes() if path.exists() else None))
    assert results[0] == results[1] == results[2], (args, results)


with tempfile.TemporaryDirectory() as tmp:
    os.chdir(tmp)
    for f in ("list.c", "dat.h", "readaddrs.c", "token.c"):
        shutil.copy(plan / "src/cmd/upas/filterkit" / f, f)
    sp.run(["9c", "list.c", "readaddrs.c", "token.c"], check=True, env=env)
    sp.run(["9l", "-o", "list", "list.o", "readaddrs.o", "-lString", "-lregexp9", "-l9"], check=True, env=env)
    sp.run(["9l", "-o", "token", "token.o", "-lString", "-lsec", "-l9"], check=True, env=env)
    Path("More Rules").write_bytes(b"!~blocked@.*\n=Local\n")
    Path("one").write_bytes(b"BLOCKED@a\n")
    Path("two").write_bytes(b'ABC.foo@SUB.Host.COM abc.foo@host.com tO"o f"@foo.bar Local O\'b a+b@x.y.z\n')
    Path("many").write_bytes(b"x " * 128 + b"Local")
    Path("tail").write_bytes(b" " * 8191 + b"Local")
    Path("nul").write_bytes(b"x\0Local")
    for initial in (None, b"", b"=Local", b"~[\n=Local\n", b"#INCLUDE 'More Rules'\n~.*@a\n", b"~.*@a\n!~blocked@.*\n"):
        for files in (["one"], ["two"], ["many"], ["tail"], ["nul"], ["missing"], ["one", "two", "two"]):
            for action in ("check", "add"):
                compare(["-d", "--", action, "rules", *files], initial)
    compare([], None)
    compare(["bad", "rules", "one"], b"")
    for key in ("example", "x" * 64):
        expected = invoke(["./token"], [key])
        assert expected[0] == 0 and len(expected[1]) == 5
        Path("message").write_bytes(b"example " + expected[1] + b"\n")
        for cmd in ([install / "upas/token"], [install / "9", "upas/token"]):
            assert invoke(cmd, [key]) == expected
            assert invoke(cmd, [key, "message"]) == (0, b"", b"")
            assert invoke(cmd, [key, "missing"]) == (1, b"", b"")
print("upas/list and upas/token comparisons passed")
