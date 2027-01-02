"""Compare tbl format modifiers and field controls with plan9port."""
import difflib
import os
from pathlib import Path
import subprocess
import tempfile

reference = Path(os.environ.get("PLAN9", "../plan9port")).resolve() / "bin/tbl"
nine = Path(os.environ.get("NINE", "zig-out/bin/9")).absolute()


def check(data, *args):
    def run(*command):
        result = subprocess.run([*command, *args], cwd=tmp, input=data,
                                capture_output=True, timeout=10)
        return result.returncode, result.stderr, result.stdout

    expected = run(reference)
    for cmd in ((nine, "tbl"), (nine.with_name("tbl"),)):
        actual = run(*cmd)
        if expected != actual:
            diff = difflib.diff_bytes(difflib.unified_diff,
                                      expected[2].splitlines(), actual[2].splitlines())
            raise AssertionError((data, args, expected[:2], actual[:2], list(diff)[:20]))


def table(spec, rows=b"hello\t12.3\nworld\t4.5"):
    return b".TS\n" + spec.encode() + b".\n" + rows + b"\n.TE\n"


with tempfile.TemporaryDirectory() as tmp:
    for spec in ("lu nu", "lZ nZ", "a a", "au n", "az n", "l nbi", "l nup10",
                 "lu ru", "lZ nZ,l c", "lu nu,l c", "lu su,l c", "lU n,^ n",
                 "lu n,^u n", "lz cu,l r", "l nZ,l n"):
        check(table(spec))
    check(table("lu nu"), "-TX", "-")
    check(table("au n", b"\t10.0\nexample\t.3"))
    for spec in ("a l", "az l", "lu lu", "n l"):
        check(table(spec, b"T{\nblock\nT}\tx"))
    check(table("a l", b"heading\trow\nT{\nblock\nT}\tx"))

    # Extra registers for trailing rules, staggered strokes and joins at
    # the frame and at partial rules. -TX uses a single horizontal stroke.
    for spec in ("l|l", "l|||l", "|l|l|", "||l||l||", "box; ||l||l||",
                 "doublebox; |l|l|", "doublebox; l||l", "allbox; l||l",
                 "expand; l|l|", "linesize(3); l||l"):
        data = b"".join(table(spec, rows) for rows in (
            b"left\tright\nA\tB", b"=\nx\ty", b"x\ty\n=", b"x\ty\n_\na\tb",
            b"x\ty\n=\tb\nc\t=", b"x\ty\n_\tb\nc\t_", b"x\ty\n=\t="))
        check(data)
        check(data, "-TX", "-")

    # Each boundary can gain, lose or change a stroke. Test the same
    # transitions across requests, horizontal rules and new specifications.
    forms = ("l l", "|l|l", "l|l", "l||l", "||l||l", "l l|", "l|l|")
    for option in ("", "box; ", "doublebox; ", "allbox; "):
        for first in forms:
            data = bytearray()
            for second in forms:
                for separator in (b"", b"_\n", b"=\n", b".sp\n"):
                    data += table(option + first + "," + second,
                                  b"x\ty\n" + separator + b"z\tw")
                data += table(option + first,
                              b"x\ty\n.T&\n" + second.encode() + b".\nz\tw")
            check(bytes(data))
            check(bytes(data), "-TX", "-")

    for spec in ("l|l,l l", "l l,l|l", "l||l,l|l", "|l|l,||l||l",
                 "doublebox; |l|l,||l||l"):
        check(b"".join(table(spec, rows) for rows in (
            b"T{\nabc\nT}\ty\nz\tw", b"x\ty\nT{\nabc\nT}\tw", b"x\ty\n.TH\nz\tw",
            b"x\ty\n=\tw", b"x\ty\n_\tw", b"x\ty\nz\t=", b"x\ty\nz\t_")))

    # The .fc request and all width measurements must agree, even if
    # both default control characters occur in numeric fields and spans.
    for reserved in (b"\x02", b"\x03", b"\x02\x03", b"\x02\x03\x05\x06\x07",
                     b"\x02\x03\x05\x06\x07!%&#/?,:;<=>@`^~_{}+-*"):
        check(table("l n", b"row\t1.2" + reserved) + table("l c"))
        check(table("l s,l r", b"wide" + reserved + b"\nleft\tright"))
    check(table("l l", b"T{\n\x02text\nT}\tplain"))
    check(table("l", reserved + b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"))
    check(b"", "missing")
    check(b"", ".")
    check(b"", "-ms")
    check(b"", "-mm")

    for spec in ("s l", "^ l", "lS,s l", "l\ns", "l. bad", "", "lp42",
                 "lf(abc)", "l?", "x l", "box;\n^ l", "center; s l",
                 "CENTER,linesize(3),junk;\nl", "Box;\nl", "centre;\nl",
                 "boxx;\nl", "l'", "box;\nl? r"):
        check(b"prefix\n" + table(spec, b"x\ty"))
    # findcol stops at punctuation outside parentheses, while readspec
    # consumes up to two font bytes and stops after the first digit.
    for spec in ("lf(A,) l", "lf(,) l", "lf(1) l", "lf(J2) l", "lf(12) l",
                 "lf(1a) l", "lf(B|) l", "lf|l", "lf l", "lfB,l", "lfB.r",
                 "lfR", "lw(1,2) l", "lw(1.2,3) l", "lw(1234567890) l",
                 "lw(12345678901) l", "lw12345678901 l"):
        check(table(spec, b"aaa\tbbb"))
    for size in (199, 200, 201):
        check(table("box;\nl" + " " * (size - 2) + "l"))
    check(b".TS\nl\n.TE\n")
    check(b".TS\nl.\nabc\n.T&\nl\n.TE\n")
    check(table("tab (;);\nl r", b"foo;bar"))
    check(table("TAB (:), LINESIZE (3); l r", b"foo:bar"))
    check(table("l r, l r", b"foo\tbar\n.T&\n? l.\nmore\ttext"))
    check(b".TS\nl.\nT{\nalpha\nbeta\n.TE\n")
    check(b".TS\nl.\nT{\nalpha\n")
    check(b".TS\nl l.\na\tT{\nline\n")

    for number in (b"1", b"1.2", b".5", b"1\\&two"):
        for count in (2, 3, 4):
            left = number + b"\ta" + b"\n\\^\tb" * (count - 1)
            right = b"a\t" + number + b"\nb\t\\^" * (count - 1)
            check(table("n l", left + b"\ne\tf") + table("l n", right + b"\ne\tf"))
        check(table("n n", number + b"\t2.3\n\\^\t\\^\n\\^\t\\^\ne\tf"))
        for spec in ("n l, ^ l", "n l, ^t l", "n l, ^d l"):
            check(table(spec, number + b"\ta\n\tb\n\tc"))

    # gets1 reads only newline-terminated records. At EOF gettbl still
    # emits completed data rows and advances the physical line counter.
    for suffix in (b"", b"partial", b"one\n", b"one\n.TE", b"one\n_\n",
                   b"one\n=\n", b".nr x 3\n", b"T{\ntext\nT}\n"):
        check(b"before\n.TS\nl.\n" + suffix)
    check(b"before\npartial")
    check(b".TS\nl\n")
    check(table("l", b"T{\n.TS\nl.\nx\n.TE\nT}"))
    check(table("l", b".TS\nl.\nx\n.TE"))

    # Brdline and the smaller buffers in main, getcomm, gettext and
    # gettbl have distinct limits. Keep partial output and line numbers.
    for size in (5119, 5120, 8191, 8192):
        check(b"before\n" + b"x" * size + b"\nafter\n")
    for size in (199, 200):
        check(b".TS\n" + b" " * (size - 2) + b"l.\nx\n.TE\n")
    for size in (4095, 4096, 8192):
        check(table("l", b"T{\n" + b"x" * size + b"\nT}"))
    for prefix, space in ((b"", 2000), (b"hi\n", 1997), (b".sp 3\n", 1994),
                          (b"x" * 1699 + b"\n", 300), (b"x" * 1700 + b"\n", 2000)):
        for size in (space - 1, space):
            check(table("l", prefix + b"x" * size))

    # readspec takes the maximum gap over all requests for a column.
    # Defaults are committed at each dot, so .T& may widen a gap only.
    for options in ("", "box; ", "expand; "):
        for spec in ("l8b3 r", "l8 r,l2 r", "l0 r,l r", "l r,l1 r",
                     "l r,l", "l,l r", "l r,r|", "l r|,l"):
            check(table(options + spec, b"a\tb\nx\ty"))
        for spec, changed in (("l r", "r"), ("l", "l r"), ("l r", "l n r"),
                              ("l r", "l1 r"), ("l4 c", "l1 r"), ("l0 c", "l1 r")):
            check(table(options + spec, b"a\tb\n.T&\n" + changed.encode() + b".\nx\ty\tz"))
    check(table("l", b"x\n.T&\nl r n.\nx\ty\tz"))
    check(table("lp-1v-1", b"x\n.T&\nl c l r.\nx\ty\tz\tend"))
    check(table("l4 c", b"a\tb\n.TC\nl1 r.\nx\ty"))

    # tbl quotes cell contents into roff macros before eqn expands inline
    # and display equations. Exercise both stages under each dispatch mode.
    equations = (table("delim($$); l n", b'item\t$size "12pt" x$ 12.4') +
                 table("lw(12) l", b'T{\n.EQ\nup "  012pt" x\n.EN\nT}\tend'))

    def preprocess(tbl, eqn):
        data = subprocess.run(tbl, input=equations, cwd=tmp, capture_output=True,
                              check=True, timeout=10).stdout
        return subprocess.run([*eqn, "-d$$"], input=data, cwd=tmp, capture_output=True,
                              check=True, timeout=10).stdout

    expected = preprocess([reference], [reference.with_name("eqn")])
    assert preprocess([nine, "tbl"], [nine, "eqn"]) == expected
    assert preprocess([nine.with_name("tbl")], [nine.with_name("eqn")]) == expected

    # A rule-only format inserts a row before the next non-request line.
    # Mixed weights need partial strokes. A trailing rule repeats with
    # left-aligned data, while successive rules can consume data and warn.
    for option in ("", "box; ", "allbox; "):
        for spec in ("l l,_ =,l l", "l l,- _,l l", "l l,= _,r c", "l l,_ _",
                     "l l,_ _,= =,l l", "l l,- l,l l", "l l,= =,l l"):
            data = b"".join(table(option + spec, b"a\tb\n" + sep + b"c\td\ne\tf")
                            for sep in (b"", b"_\n", b".sp\n"))
            check(data)
            check(data, "-TX", "-")
    check(table("l l", b"a\tb\n.T&\n_ =,r c.\nc\td"))
    check(table("l l", b".\na\tb"))
    for spec in ("l l,^ ^,l l", "l l,- ^,l l", "l l,^ =,l l", "l l,^ -",
                 "l l,^ ^", "l l,= ^,r c"):
        check(table(spec, b"a\tb\nc\td"))

    # .T& and .TC advance by one style. Any remaining styles in the
    # original specification run before the newly appended styles.
    for request in (b".T&", b".TC"):
        for prefix in (b"", b"a\n", b"a\nb\n", b"a\nb\nc\n"):
            changed = prefix + request + b"\nn.\n1.2\n3.4\n5.6"
            check(table("l,r,c", changed))
            check(table("l,r,l,c", b".T&\nr.\n" + changed))
        check(table("l,r,c", request + b"\nl r.\na\tx\nb\ty\nc\tz"))

    # T{ opens a diversion only at the end of a physical row, including
    # when a preceding T} has supplied the rest of that row.
    for rows in (b"T{\ty", b"T{\t", b"x\tT{\t", b"T{\tx\nfoo\nT}\ty",
                 b"T{\tT{\nabc\nT}", b"T{\nabc\nT}\tT{\t",
                 b"T{\n.TS\nl.\nabc\n.TE\nT}\tb"):
        check(table("l l", rows))
        check(table("tab(:); l l", rows.replace(b"\t", b":")))

    # gets1 switches files in the middle of a row sequence or text
    # diversion. The filename requests appear at the point of the read.
    first = Path(tmp, "first")
    second = Path(tmp, "second")
    Path(tmp, "empty").write_bytes(b"")
    for left, right in (
        (b"before\n", table("l", b"x")),
        (b"before\n", table("?", b"x")),
        (b"before\n.TS\n", b"box; l.\nx\n.TE\n"),
        (b".TS\nbox;\n", b"l.\nx\n.TE\n"),
        (b"one\ntwo\n.TS\nl.\na\n", b"b\n.TE\nafter\n"),
        (b".TS\nl.\na\npartial", b"b\n.TE\n"),
        (b".TS\nl.\na\n", b".T&\nr.\nb\n.TE\n"),
        (b".TS\nl.\na\n", b"b\n"),
        (b".TS\nl l.\nx\tT{\nblock\n", b"continued\nT}\n.TE\n"),
        (b".TS\nl l.\nT{\n.TS\nl.\n", b"inside\n.TE\nT}\ttail\n.TE\n"),
        (b".TS\nl.\nT{\n", b"unfinished\n"),
        (b".TS\nl.\n", b"T{\nunfinished\n"),
    ):
        first.write_bytes(left)
        second.write_bytes(right)
        check(b"", "first", "second")
        check(right, "first", "empty", "-")
        check(left, "-", "second")
    first.write_bytes(b".TS\nbox; l.\nx\n")
    second.write_bytes(b"y\n.TE\n")
    check(b"", "first", "-TX", "second")
    check(b"", "first", "missing")
    first.write_bytes(b".TS\nl.\nT{\ntext\n")
    check(b"", "first", "missing")

    # A short row has no right half for a missing alphabetic field.
    # A trailing separator creates an explicitly empty split field.
    for spec in ("l a", "l a n", "l a,l n", "l n,l a", "l a,l l"):
        for rows in (b"", b"first", b"first\t", b"first\nnext\tword",
                     b"first\t\nnext\tword", b"first\tword\nnext\t12.3"):
            check(table(spec, rows))
    check(table("tab(:); l a n", b"first\nnext:word:1.2\nlast::3"))
    check(table("l a", b"x\\\ty\nword\\\nnext"))
