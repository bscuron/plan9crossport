"""Compare physical-line buffering, form feeds and incomplete pr columns."""
from pathlib import Path
import os
import subprocess
import tempfile
reference = Path(os.environ.get("PLAN9", "../plan9port")).resolve() / "bin/pr"
nine = Path(os.environ.get("NINE", "zig-out/bin/9")).absolute()


def check(data, options, files=()):
    def run(*command):
        result = subprocess.run([*command, *options.split(), *files], input=data, capture_output=True, timeout=20)
        return result.returncode, result.stdout, result.stderr

    expected = run(reference)
    for cmd in ((nine, "pr"), (nine.with_name("pr"),)):
        actual = run(*cmd)
        if expected != actual:
            raise AssertionError((cmd, data, options, expected, actual))


for data in (
    b"x",
    b"1\n2",
    b"1\n2\n3\n4\n5",
    b"1\n2\n3\n4\n5\n6\n",
    b"aa\tbb\tcc\n\t\t4\n5\t6\n",
    b"a\b_cd\b\b\bX\t\nabc\r123\nlonggggg00\b\bZ\n",
    b"abc  \n  def\nxy\n   \nzz   \n  dd\nfoo\nend\n",
    b"1\f2\n3\f\n4\n\f5\n6\n",
):
    for options in (
        "-t", "-t2", "-t2b", "-t3b", "-ta2", "-t2b -n:2", "-t2b -s:",
        "-ta3 -s:", "-t2 -w15", "-t3b -w20", "-t2 -o3 -i", "-t2b -l3",
        "-t -i", "-t -e", "-t -w5", "-t -w5 -i", "-t -n:2", "-t -i -e",
        "-t -o3", "-t -d -l3", "-t -f -l3",
    ):
        check(data, options)

# A final form feed has no additional row at EOF. Tab expansion after a
# short column inherits the last input position until the next newline.
check(b"a\fb\nc\nd\fe\nf\f", "-t2b -s:")
check(b"left\f\tmore\nright", "-t2b -s:")
check(b"\x1b1  xhello\b\t  x\t\b\f\n", "-t -i -e")


with tempfile.TemporaryDirectory() as directory:
    for contents in (
        (b"a\nb\n", b"x"),
        (b"a\n", b""),
        (b"", b"a\nb\n"),
        (b"", b""),
        (b"a\nb\nc\n", b"", b"1\n2\n"),
        (b"a\nb\nc", b"x\n", b"1\n2\n"),
        (b"a\nb\nc\n", b"x", b"1\n2\n3\n"),
    ):
        files = []
        for index, data in enumerate(contents):
            path = Path(directory) / f"input {index}"
            path.write_bytes(data)
            files.append(path)
        for options in ("-tm -s:", "-tm -n:2 -s:", "-tm -l2 -s:", "-tm -w15 -i", "-tm -s -o3"):
            check(b"", options, files)
    check(b"stdin\n", "-tm -s:", ["-", *files])
    check(b"stdin\n", "-t", [*files, "-"])
    check(b"", "-tm", [Path(directory) / "absent", *files, Path(directory) / "absent2"])
check(b"no title\n", "-t -h")
