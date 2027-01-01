"""Check htmlroff symbol translation against the installed devutf font."""
from pathlib import Path
import os
import subprocess
import tempfile

plan9 = Path(os.environ.get("PLAN9", "../plan9port")).resolve()
nine = Path(os.environ.get("NINE", "zig-out/bin/9")).absolute()
env = dict(os.environ, PLAN9=str(plan9), PATH=str(plan9 / "bin") + os.pathsep + os.environ["PATH"])


def check(line, *files, environ=env):
    for options in ([], ["-u"]):
        def run(*command):
            result = subprocess.run([*command, *options, *files], input=(line + "\n").encode(),
                                    env=environ, capture_output=True, timeout=20)
            return result.returncode, result.stdout, result.stderr

        expected = run(plan9 / "bin/htmlroff")
        assert expected[0] == 0, expected
        for cmd in ((nine, "htmlroff"), (nine.with_name("htmlroff"),)):
            actual = run(*cmd)
            assert actual == expected, (line, options, expected, actual)


# char.c reads the first rune of each glyph and the next two ASCII bytes.
for row in (plan9 / "troff/font/devutf/utfmap").read_text().splitlines():
    names = row.split("\t")[1::2]
    check("chars " + " ".join("\\(" + name for name in names if name.isascii()))

check(r"a\(plb\(eqc\(mid\(em\(en\(fm")
check(r"a\fBabc\(plb\fP!")
check(r"\fIaaa\(eqbbb\fP!")
check(r"quotes ' ` \' \` and ′")
check(r"missing \(zz and \(αβx")
check("before\\(z\nafter")
check("start\n.lf 40 book\nfoo\\(zz\n.lf 19\nlast\\(xz")
check(".de XX\nhello\\(uv\n..\n.XX\nnext\\(zz")

with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    src = root / "doc"
    src.write_text("first\nnext\\(zz\n")
    check("", src)
    check(f".so {src}\nafter\\(xx")
    custom = root / "troff/font/devutf/utfmap"
    custom.parent.mkdir(parents=True)
    custom.write_text("☃\tzz\tα\tzz\t!\tmi\n+\txy\nΩ\txx")
    check(r"test \(zz\(xy\(xx\(mi\(*a", environ=dict(env, PLAN9=tmp))
