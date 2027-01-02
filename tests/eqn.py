"""Compare eqn font and size operands, warning context and recovery with plan9port."""
import os
from pathlib import Path
import subprocess
import tempfile

reference = Path(os.environ.get("PLAN9", "../plan9port")).resolve() / "bin/eqn"
nine = Path(os.environ.get("NINE", "zig-out/bin/9")).absolute()


def check(data, *options):
    def run(*command):
        result = subprocess.run([*command, *options], cwd=tmp, input=data,
                                capture_output=True, timeout=10)
        err = result.stderr.replace(os.fsencode(command[0]) + b": ", b"eqn: ")
        return result.returncode, result.stdout, err

    expected = run(reference)
    for cmd in ((nine, "eqn"), (nine.with_name("eqn"),)):
        actual = run(*cmd)
        if actual != expected:
            raise AssertionError((cmd, data, options, expected, actual))


with tempfile.TemporaryDirectory() as tmp:
    check(b'.EQ\nsize "12pt" x sub i + down -25 y\n.EN\n', "-p2pt", "-s12pt")
    for flags in ((), ("-d",)):
        fonts = (b"it", b"ital", b"bo", b"book", b"ro", b"roman", b"IT", b"CWlong",
                 b"I", b"B", b"R")
        check(b"".join(b'.EQ\ngfont ' + face + b'\nx "word"\n.EN\n.EQ\ny\n.EN\n'
                       for face in fonts), *flags)
        check(b".EQ\ngfont it\nx font it y z\n.EN\n", *flags)

        for body in (b"size bad x", b"gsize bad x", b"size bad\nx", b"gsize bad\nx",
                     b'size "bad size" x', b'gsize "12" x', b'size "" x',
                     b"x sub size bad y", b"x gsize bad y", b"x over gsize bad y",
                     b"define BAD /junk/ size BAD x"):
            check(b".EQ\n" + body + b"\n.EN\nend\n", *flags)

        # .EN injected by error recovery is ignored in included files.
        for kind in (b"size", b"gsize"):
            check(b".EQ\nx\n.EN\n.EQ\n" + kind + b" bad y\n.EN\nend\n", *flags)
            check(b"start $" + kind + b" bad y$ end\nnext\n", "-d$$", *flags)
            (Path(tmp) / "inc").write_bytes(kind + b" bad y\nmore\n")
            check(b".EQ\ninclude inc\nx\n.EN\nnext\n", *flags)
