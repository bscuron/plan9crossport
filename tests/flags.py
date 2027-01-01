"""Compare usage and getflags environment handling and rc output with plan9port."""
import os
from pathlib import Path
import subprocess

reference = Path(os.environ.get("PLAN9", "../plan9port")).resolve() / "bin"
nine = Path(os.environ.get("NINE", "zig-out/bin/9")).absolute()


def check(cmd, flags, *args, name=None, operands=None, merged=False):
    env = os.environ.copy()
    for key, value in (("flagfmt", flags), ("0", name), ("args", operands)):
        if value is None:
            env.pop(key, None)
        else:
            env[key] = value

    def run(*command):
        result = subprocess.run([*command, *args], env=env, stdout=subprocess.PIPE,
                                stderr=subprocess.STDOUT if merged else subprocess.PIPE,
                                timeout=10)
        return result.returncode, result.stdout, result.stderr

    expected = run(reference / cmd)
    for command in ((nine, cmd), (nine.with_name(cmd),)):
        actual = run(*command)
        if expected != actual:
            raise AssertionError((cmd, flags, args, expected, actual))


for flags in (None, "", "a,b,c  from to,d,e", "α,β,☃ 人", "a x  y ", "a    ",
              ",", ",a", "a,,b", "a,", "a,x,x z", b"\x80,a", b"x \xff"):
    check("usage", flags)
    check("usage", flags, "bin/tool", operands="file ...")
    check("getflags", flags)
check("usage", "a,b", "ignored", name="/path/雪", operands="δ ...")
check("usage", "z", "ignored", name="", operands="")
check("usage", b"\xff,a", name=b"/path/name\x80", operands=b"x\x80y")
check("usage", ",".join(["β"] * 300), name="C:\\bin\\tool")

for argv in (("-a", "-b"), ("-acfoo", "it's", "x y", ""), ("-c", "missing"),
             ("-c", "", ""), ("-c", "-a", "--"), ("--", "-z"), ("-", "-x"),
             ("file", "-z"), ("-z",), ("-aa", "-a"), ("-a", "β", "#", "^"),
             (b"\x80", b"\xffabc", b"x\x80'", b"'z\xe2\x82")):
    check("getflags", "a,b,c from to", *argv)
check("getflags", "a,,b", "-,", "arg")
check("getflags", ",,", "-,")
check("getflags", "x,y,x arg", "-x", "file")
check("getflags", "α,β,☃ 値", "-αβ☃雪", "δ")
for flags in ("a x ", "a   ", "a x  y ", "a x\ty", "afoo  bar"):
    for count in range(4):
        check("getflags", flags, "-a", *["value"] * count)

# A failing command leaves only buffers flushed before the error.
for n in (55, 56, 57, 115):
    check("getflags", ",".join(["a"] * n), "-z")
for n in (495, 496, 497, 498, 499, 1010):
    check("getflags", "x a b", "-x", "a" * n)
    check("getflags", "x a b", "-x", "a" * n + "雪")
check("getflags", ",".join(["a"] * 115), "-z", merged=True)
