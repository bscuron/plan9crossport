"""Compare plot input diagnostics with plan9port using offscreen devdraw."""
from pathlib import Path
import os
import subprocess
import tempfile

reference = Path(os.environ.get("PLAN9", "../plan9port")).resolve() / "bin/plot"
nine = Path(os.environ.get("NINE", "zig-out/bin/9")).absolute()
devdraw = Path(os.environ.get("DEVDRAW", nine.with_name("devdraw"))).absolute()
env = dict(os.environ, DEVDRAW=str(devdraw), PLAN9_DISPLAY="offscreen", DISPLAY="")


def run(command, source, args):
    proc = subprocess.run([*command, *args], input=source.encode(), capture_output=True,
                          cwd=directory, env=env, timeout=8)
    return proc.returncode, proc.stdout, proc.stderr


def check(source, *args):
    # The reference waits for mouse input after success, so terminate
    # valid command sequences with an intentional scanner error.
    expected = run([reference], source, args)
    assert expected[0] == 1 and expected[2], (source, args, expected)
    for command in ([nine, "plot"], [nine.with_name("plot")]):
        actual = run(command, source, args)
        assert actual == expected, (command, source, args, expected, actual)


with tempfile.TemporaryDirectory() as directory:
    for source in (
        "ZZZZ\n", "ZZZZ", "..Zoo\n", ":comment\n\nZZZ xx\n", "123", "+2",
        "move 1\n", "move 1 xx\n", "move 1 .\n", "move 1 2.34.56\n",
        "m 0 1e\n", "m 0/4\nzz\n", "m 1 2\n.\nzz\n",
        "call XYZ,1\n", "call\n", "define 7\n", "include absent\n",
        "pol 1 2 3\n", "pol {1 2 3}\n", "pol {{1 2 3} {4 5}}\n",
        "fi 1 2 3e\n", "pol 1 2\n3 4\nzz\n",
        "define bad {\nzzz\n}\ncall bad\n",
        "define bad {\nm 1 2\n}\ncall bad,2\nzzz\n",
        "define bad {\nm 1 2\n}\ndefine bad {\nzz\n}\ncall bad\nfoo\n",
        "define rec {\ncall rec\n}\ncall rec\n",
    ):
        check(source)
    for arg in ("-", "-Z", "absent"):
        check("zzz\n", arg)
    Path(directory, "child").write_text("m 1 2\nzz\n")
    check("m 2 3\ninclude child\n")
    check("", "absent", "child")
