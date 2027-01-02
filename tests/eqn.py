"""Compare eqn layout, warning context and recovery with plan9port."""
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
        # A lower limit pairs with the nearest following TO. Integral
        # offsets apply before a surrounding movement or font reduction,
        # and only when the scripts immediately follow the integral.
        expressions = (b"x from y from z", b"x to y from z", b"x to y to z",
                       b"x from y from z to a to b", b"sum from y from j to k",
                       b"int hat sub i sup 2", b"int over y", b"int from y",
                       b"int sub y over z", b"bold int sub y", b"up 2 int sub y",
                       b"int sub x hat sup y", b"x sub int sup z", b"size 12 int sub x sup y")
        check(b"".join(b".EQ\n" + expr + b"\n.EN\n" for expr in expressions), *flags)

        # MARK applies to the complete following box. For limits this
        # changes which register is marked. A later juxtaposed box stays out.
        marks = (b"mark x sub i sup 2", b"mark x over y", b"mark x from y to z",
                 b"x over mark y over z", b"mark x hat sup y + z", b"mark { x } over y",
                 b"mark x from y from z to k", b"lineup x")
        check(b"".join(b".EQ\n" + expr + b"\n.EN\n" for expr in marks), *flags)

        # A display result occupies its register until the next .EQ, even
        # when FROM and TO move the result out of the first register.
        for expr in (b"mark x", b"mark x from j", b"mark x from j to k", b"mark x over y"):
            data = (b".EQ\n" + expr + b"\n.EN\n$lineup y sub i$ and $a over b$\n"
                    b"$lineup z$\n.EQ\nlineup q\n.EN\n")
            check(data, *flags, "-d$$")
            check(data, *flags, "-s12", "-d$$")
            check(data, *flags, "-e", "-d$$")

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

        # yacc reduces a complete equation before reporting an unmatched
        # separator. An operator missing a left operand instead reuses
        # the previous result. Brace tokens have no byte of lookahead.
        for expr in (b"x } tail", b"x above y", b"x right )", b"x sup i }",
                     b"x sub }", b"x sub over", b"x sup sup z", b"x from to z",
                     b"over x", b"sqrt hat y", b"x sub { }", b"pile { above y }",
                     b"pile { x above }", b"x\nsub\nover z"):
            check(b".EQ\ny\n.EN\n.EQ\n" + expr + b"\n.EN\nnext\n.EQ\nz\n.EN\n", *flags)
