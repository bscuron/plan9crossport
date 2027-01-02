"""Compare terminal manual block lines and table rules with the reference tbl and nroff pipeline."""
import os
from pathlib import Path
import subprocess
import tempfile

reference = Path(os.environ.get("PLAN9", "../plan9port")).resolve()
man = Path(os.environ.get("NINE", "zig-out/bin/9")).absolute().with_name("man")


def check(spec, text, before="", *, block=True, after=""):
    rows = f"T{{\n{text}\nT}}" if block else text
    source = (f".TH BLOCK 1\n.SH TABLE\n{before}.TS\n{spec}.\n"
              f"{rows}\n.TE\n{after}.SH END\n").encode()
    page.write_bytes(source)

    def run(program, *args, data=None, root=reference):
        return subprocess.run([program, *args], input=data, capture_output=True,
                              env=dict(os.environ, PLAN9=str(root)),
                              timeout=10, check=True).stdout

    devices = run(reference / "bin/tbl", data=source)
    original = run(reference / "bin/troff", "-N", "-man", "-rL1000i", data=devices)
    # bin/man donroff collapses repeated blank lines after reverse motion.
    original = run(reference / "bin/sed", r"""${
/^$/p
}
//N
/^\n$/D""", data=original)
    actual = run(man, "-n", "1", "block", root=tmp)

    def body(document):
        # Include reverse line feeds and spacing between diversion passes.
        return document.split(b"     TABLE\n", 1)[1].split(b"     END\n", 1)[0]

    if body(original) != body(actual):
        raise AssertionError((spec, text, before, body(original), body(actual)))


with tempfile.TemporaryDirectory() as tmp:
    page = Path(tmp, "man/man1/block.1")
    page.parent.mkdir(parents=True)
    for spec in ("l", "l l", "l l l", "l s l", "lw(12)", "lw8"):
        check(spec, "one two three four five\nsix seven eight nine ten")
        check(spec, "x " * 32 + "end")
    check("l", "one\ntwo three.\nFour")
    check("l", "one\n.br\ntwo\nthree")
    check("l", "one two\n\nthree")
    check("l", "one\n  indented\nmore")
    check("l", ".nf\nraw\nlines\n.fi\nnow\njoined")
    check("lw(8)", "one two three\nfour five", ".nf\n")
    check("lw(12)", "one    two    three four")
    check("l", "one two three four five six", ".ll 24n\n")
    check("l", "one two\n.\\\" comment\nthree")
    check("l", "short\\ word longer\\ word")

    for spec in ("l l", "l2 l", "l4 l", "l5 l"):
        for rule in ("_", "=", "_\tX", "X\t_", "=\tX", "X\t=", "_\t_", "=\t=",
                     "\\_\tX", "X\t\\_", "_\t=", "=\t_"):
            check(spec, f"left\tright\n{rule}\na\tb", block=False)
    for spec in ("l l,_ _,l l", "l l,= =,l l"):
        check(spec, "left\tright\na\tb", block=False)
    for rule in ("_", "=", "x\t_\ty", "x\t=\ty", "_\t_\tz", "x\t=\t="):
        check("l l l", f"left\tright\tend\n{rule}\na\tb\tc", block=False)

    for spec in ("l|l", "l||l", "|l l", "l l|", "|l|l|", "box; l l",
                 "box; l|l", "doublebox; l l", "allbox; l l", "doublebox; l|l"):
        for rows in ("left\tright", "left\tright\na\tb", "a\tb\nc\td\ne\tf",
                     "_\na\tb", "a\tb\n_", "a\tb\n=\nc\td", "=\na\tb\n="):
            check(spec, rows, block=False)

    for spec in ("l|l,l l", "l||l,l l", "|l|l|,l l", "l|l,l||l",
                 "l l,l|l,l l", "l|l,l l,l|l", "l|l,l|l,l l", "l||l,l||l,l l",
                 "|l|l|,|l|l|,l l", "box; l|l,l l", "allbox; l||l,l l"):
        for rows in ("a\tb\nc\td\ne\tf", "left\tright\n_\na\tb\nend\tmore",
                     "left\tright\n=\na\tb", "left\tright\na\tb"):
            check(spec, rows, block=False)
    for first, second in (("l|l", "l l"), ("l||l", "l|l"), ("|l|l|", "l l"),
                          ("l l", "l|l"), ("l|l", "l||l")):
        for prefix in ("a\tb", "a\tb\nc\td"):
            check(first, f"{prefix}\n.T&\n{second}.\nend\tmore", block=False)

    for spec in ("l l", "l|l", "box; l l", "allbox; l l", "doublebox; l l"):
        for rows in ("T{\nleft\nT}\tright", "left\tT{\nright\nT}",
                     "T{\nleft\n.br\nlong\nT}\tright", "left\tT{\nright\n.br\nmore\nT}",
                     "T{\nleft\nT}\tT{\nright\nT}", "a\tb\nT{\nleft\nT}\tright\n_\nx\ty",
                     "T{\nleft\n.br\na\nT}\tT{\nright\nT}", "T{\nleft\nT}\t_\nx\ty"):
            check(spec, rows, block=False)

    # Rounding a centered diversion affects later fields, rows and borders,
    # but the saved indentation is restored after the table.
    for spec in ("c l", "c c", "c r", "r c", "n c", "c|c", "box; c c", "allbox; c r"):
        for width in (5, 6):
            pair = "T{\na\nT}\tT{\nb\nT}\nx\ty"
            word = "a" * width
            check(spec, f"{word}\t{word}\n{pair}\n{pair}\n{pair}", block=False, after="After\n")

    # Vertical spans use the original row mark, including the heights of
    # other blocks in the span. allbox rules stop at continued fields.
    for spec in ("l l", "l|l", "box; l l", "allbox; l l"):
        for block in ("T{\nX\nT}", "T{\nX\n.br\nY\nT}", "T{\nX\n.br\nY\n.br\nZ\n.br\nQ\nT}"):
            check(spec, f"{block}\ta\n\\^\tb\ne\tf", block=False)
            check(spec, f"a\t{block}\nb\t\\^\nc\t\\^\ne\tf", block=False)
            check(spec, f"a\tb\n{block}\tc\n\\^\td\ne\tf", block=False)
        check(spec, "T{\nX\nT}\tT{\nY\n.br\nZ\nT}\n\\^\tb\ne\tf", block=False)
        check(spec, "T{\nX\nT}\tT{\nY\nT}\n\\^\t\\^\na\tb", block=False)
        check(spec, "T{\nX\nT}\ta\n\\^\tT{\nY\n.br\nZ\n.br\nQ\nT}\ne\tf", block=False)
    check("allbox; l l l", "a\tT{\nX\nT}\tb\nc\t\\^\td", block=False)
    for modifier in ("", "t", "d"):
        check(f"l l, ^{modifier} l", "T{\nX\nT}\ta\n\tb\n\tc", block=False)

    # Ordinary fields span physical lines, including diverted text above
    # and below the row mark. Motion can occur between adjacent fields.
    for spec in ("l l", "l|l", "box; l l", "allbox; l l"):
        for block in ("a", "T{\nA\n.br\nB\nT}", "T{\nA\n.br\nB\n.br\nC\n.br\nD\nT}"):
            for rows in (f"x\t{block}\n\\^\tb", f"{block}\tx\nb\t\\^",
                         f"x\ta\n\\^\t{block}", f"a\tx\n{block}\t\\^",
                         f"x\t{block}\n\\^\t{block}"):
                check(spec, rows + "\ne\tf", block=False)
        check(spec, "x\ty\n\\^\t\\^\n\\^\t\\^\na\tb", block=False)
    for spec in ("l l, ^ l", "l l, ^t l", "l l, ^d l"):
        check(spec, "x\tT{\nA\n.br\nB\nT}\n\tb\n\tc", block=False)
    for rows in ("a\tx\ta\nb\t\\^\tb\nc\t\\^\tc", "x\ty\ta\n\\^\t\\^\tb\n\\^\t\\^\tc",
                 "x\ta\ty\n\\^\tb\t\\^\n\\^\tc\t\\^"):
        check("l l l", rows, block=False)
    # Short rows can leave the visible baseline above the last field.
    for rows in ("X\n\\^", "X\n\\^\n\\^", "X\tT{\nA\nT}\n\\^",
                 "X\ta\n\\^\tT{\nA\n.br\nB\n.br\nC\n.br\nD\n.br\nE\n.br\nF\nT}\ny"):
        check("l l", rows, block=False)

    # The left half of a split number opens the span before the right
    # half updates centering. Include columns with only one half in use.
    for number in ("1", "1.2", ".5", "1\\&two"):
        for count in (2, 3, 4):
            labels = "abcd"[:count]
            left = number + "\ta" + "".join(f"\n\\^\t{x}" for x in labels[1:])
            right = "a\t" + number + "".join(f"\n{x}\t\\^" for x in labels[1:])
            for spec in ("n l", "box; n l", "allbox; n l"):
                check(spec, left + "\ne\tf", block=False)
            check("l n", right + "\ne\tf", block=False)
        for rows in (f"{number}\ta\n\\^\tT{{\nA\n.br\nB\nT}}",
                     f"{number}\tT{{\nA\n.br\nB\nT}}\n\\^\tb"):
            check("n l", rows + "\ne\tf", block=False)
        check("n n", f"{number}\t2.3\n\\^\t\\^\n\\^\t\\^\ne\tf", block=False)
        for spec in ("n l, ^ l", "n l, ^t l", "n l, ^d l"):
            check(spec, number + "\ta\n\tb\n\tc", block=False)

    # A diversion interprets its own requests before tbl measures the
    # cell. Paragraph macros can reset the narrower diversion line length.
    for text in (".in 2n\none two three four", ".ti 2n\none two three four",
                 ".ce 2\none\ntwo\nthree", "one\n.sp 2\ntwo",
                 ".ll 8n\none two three four", ".B bold\nplain",
                 ".hy 14\nprogramming languages and explanations",
                 "programming languages and explanations", ".if n yes\n.if t no",
                 ".ta 4n 8n\nA\tB\tC", ".ad r\none two\n.br\nthree four",
                 ".ds XX world\nHello \\*(XX", ".nr XX 5\nanswer \\n(XX",
                 ".ls 2\nfirst\n.br\nsecond", ".nf\nraw\\eshare\n.fi",
                 "a\\%bcdefghijklmn", ".IP x\none two three four",
                 "one\n.PP\ntwo three four five", ".HP 3\none two three four",
                 ".TP\nlabel\none two three four", ".RS\none two three four\n.RE\nnext"):
        check("lw(12)", text)
    for spec in ("l l", "box; l l", "allbox; l l"):
        check(spec, "T{\n.in 2n\none\n.sp\ntwo\nT}\tend\nx\ty", block=False)
        check(spec, "x\tT{\n.ce 2\none\ntwo\nT}\na\tb", block=False)

    # .ll changes the next line's width while a partially filled line
    # keeps its original space for wrapping and adjustment.
    for text in (".ll 6n\nplain\nlonger\n.ll 12n\nnew line",
                 "one\n.ll 5n\ntwo three four five six",
                 ".ll 6n\none\n.ll +6n\ntwo three four five",
                 ".ll 8n\none\n.ll 12n\n.ll 5n\ntwo three four five",
                 ".ll 6n\none\n.ll\ntwo three four five",
                 ".ad r\none\n.ll 5n\ntwo three four five six",
                 ".in 2n\none\n.ll -4n\ntwo three four five six",
                 "one\n.ll 6n\n.br\ntwo three four five"):
        check("lw(12)", text)
        check("box; lw(12) l", f"T{{\n{text}\nT}}\tend\nx\ty", block=False)

    # Each column's diversions execute together. State such as strings,
    # registers and tab stops persists, while macro 35 resets alignment.
    for first, second in (
            (".ds XX first\nfoo", "key \\*(XX"), (".ds AA foo", "\\*(AA"),
            (".nr XX 7 2\nfoo", "\\n+(XX then \\n(XX"),
            (".nr ZZ 3\nfoo", ".if \\n(ZZ yes"), (".nr PD 3\nfoo", "\\n(PD"),
            (".in 2n\nfoo", "one two three"), (".in 2n\nfoo", ".in\nbar"),
            (".nf\nfoo", "one\ntwo"), (".ad r\nfoo", "one two"),
            (".ll 5n\nfoo", "one two three"), (".ll 5n\nfoo", ".ll\none two three"),
            (".ta 4n 8n\nfoo", "a\tb\tc"), (".ls 2\nfoo", "one\n.br\ntwo"),
            (".hy 14\nfoo", "programming languages and explanations"),
            (".tr xy\nfoo", "fox"), (".ce 3\nfoo", "one\ntwo\nthree")):
        for spec, sep in (("lw(12)", "\n"), ("lw(12) lw(12)", "\t"), ("box; lw(12)", "\n")):
            check(spec, f"T{{\n{first}\nT}}{sep}T{{\n{second}\nT}}", block=False)
    counter = "T{\n\\n+(XX\nT}"
    check("lw(12) lw(12)", f"T{{\n.nr XX 1 1\n\\n+(XX\nT}}\t{counter}\n{counter}\t{counter}", block=False)
    for spec in ("lw(12) l", "box; lw(12) l", "allbox; lw(12) l"):
        for spacing in (2, 3):
            check(spec, f"T{{\n.ls {spacing}\nfoo\nT}}\tX\na\tb", block=False)
    for spec in ("l l", "box; l l"):
        check(spec, "T{\n.ds XX first\nfoo\nT}\tT{\n\\*(XX\nT}\n"
                    "T{\n.as XX next\nbar\nT}\tT{\n\\*(XX\nT}", block=False)

    # Execute the surrounding manual once. The counter reads both before
    # and after a diversion use the same number register as the block.
    for before, text, after in (
            (".ds XX first", "key \\*(XX", "after \\*(XX"),
            (".nr XX 7 2", "\\n+(XX then \\n(XX", "value \\n+(XX"),
            (".nr XX 7 2\nbefore \\n+(XX", "\\n+(XX", "value \\n+(XX"),
            (".in 2n", "one two three", "after"),
            (".ad r", "one two", ".na\nafter"),
            (".ll 5n", ".ll\none two three", "after"),
            (".ta 4n 8n", "a\tb\tc", "after"),
            (".hy 14", "programming languages and explanations", "after"),
            (".tr xy", "fox", "fox"),
            (".de XX\nhello world\n..", ".XX", "after"),
            (".ds XX first", ".as XX second\n\\*(XX", "\\*(XX"),
            (".nr ZZ 5", "number \\n(ZZ\n.nr ZZ +3", "number \\n(ZZ")):
        for spec in ("lw(12)", "box; lw(12)"):
            check(spec, text, before + "\n", after=after + "\n")
    next_table = ".TS\nl.\nT{\nsecond \\n+(XX\nT}\n.TE\n"
    for between in ("", "between \\n+(XX\n"):
        check("l", "first \\n+(XX", ".nr XX 1 1\n", after=between + next_table + "last \\n+(XX\n")

    # SH and SS include the space before every unused argument in the
    # adjustment width. A quoted multiword title uses only one argument.
    for adjustment in (".ad r", ".ad c", ".na"):
        for heading in ("SH", "SS"):
            for title in ("A", "one two", '"one two"', "one two three four five six seven",
                          "x" * 60, "x" * 61):
                after = f"after\n.{heading} {title}\ntext\n.br\n.na\n"
                check("lw(12)", "one two", adjustment + "\n", after=after)
        for before in (".ll 24n\n", ".in 2n\n", ".ll 24n\n.in 2n\n"):
            check("lw(12)", "one two", before + adjustment + "\n",
                  after="after\n.SH NEXT\ntext\n.br\n.na\n")

    for spec in ("l8 l,l2 l", "l l,l1 l", "l l,l", "l,l l"):
        check(spec, "a\tb\nx\ty", block=False)
    for spec, changed in (("l l", "l1 l"), ("l8 l", "l2 l"), ("l l", "l"), ("l", "l l")):
        check(spec, f"a\tb\n.T&\n{changed}.\nx\ty", block=False)

    for request in (".T&", ".TC"):
        check("l,r,c", f"{request}\nn.\n1.2\n3.4\n5.6", block=False)
        check("l,r,l,c", f"a\n{request}\nr.\nlong\nb\nc", block=False)
    check("l l", "T{\ty\nx\tT{\t", block=False)
    check("l l", "T{\tT{\nsecond\nT}", block=False)

    # A text block is a diversion. Page breaks cannot flush its partial
    # lines, and nroff explicitly emits the page offset for a title.
    for text in ("one\n.bp 5\ntwo", ".bp 8\npage \\n%", ".pn 7i\npage \\n%",
                 ".pc @\n.tl |@|%|@|", ".tl |%|%|%|"):
        check("lw(12)", text)
    for text in (".pc @\nhello", ".lt 12n\nhello", ".po 2n\n.tl |left|||"):
        check("lw(12)", text, after=".tl |@|%|@|\n.po 5n\n")

    for spec in ("l l,_ =,l l", "l l,- _,l l", "l l,= _,r c", "l l,_ _", "l l,= =,l l"):
        check(spec, "a\tb\nc\td\ne\tf", block=False)

    # Alphabetic data starts at the middle tab, set before w() expands
    # the column. Multiline fields use the same tab on replay.
    for spec in ("a l", "aw(12) l", "l a", "l a n", "l a l"):
        for data in ("a\nb\tfoo\tmore", "a\t\nb\tfoo\tmore", "a\tb\nc\t12.3"):
            check(spec, data, block=False)
    for spec in ("a l", "aw(12) l"):
        check(spec, "T{\nfoo\nT}\tbar\nx\ty", block=False)
    for spec in ("l a,l n", "l aw(12),l n", "l a l,l n l"):
        check(spec, "a\tword\tend\nc\t12.3\tend", block=False)
    for spec in ("ae le", "le ae", "l nw(12)", "l ne le"):
        check(spec, "a\t1.2\tlongword\nbcd\t12.3\tword", block=False)
    check("nz l, l l", "123456.7\tend\nx\ty", block=False)
