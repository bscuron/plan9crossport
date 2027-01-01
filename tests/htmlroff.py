"""Compare htmlroff escapes, styles and font maps with plan9port."""
from pathlib import Path
import os
import subprocess
import tempfile

plan9 = Path(os.environ.get("PLAN9", "../plan9port")).resolve()
nine = Path(os.environ.get("NINE", "zig-out/bin/9")).absolute()
env = dict(os.environ, PLAN9=str(plan9), PATH=str(plan9 / "bin") + os.pathsep + os.environ["PATH"])


def check(line, *files, environ=env, status=0):
    for options in ([], ["-u"]):
        def run(*command):
            result = subprocess.run([*command, *options, *files], input=(line + "\n").encode(),
                                    env=environ, capture_output=True, timeout=20)
            warning = b": trtab too small"
            stderr = result.stderr.replace(os.fsencode(command[-1]) + warning, b"htmlroff" + warning)
            stderr = stderr.replace(os.fsencode(command[-1]) + b": .ie overflow", b"htmlroff: .ie overflow")
            stderr = stderr.replace(os.fsencode(command[-1]) + b": .di overflow", b"htmlroff: .di overflow")
            return result.returncode, result.stdout, stderr

        expected = run(plan9 / "bin/htmlroff")
        assert expected[0] == status, expected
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

check(r"numbers \N'65' \N'65+8' \N'0' \N'233' \N'39' \N'34' \N'abc'")
check("x\ty" + r"\N'9'\N'-1'\N'8242'\N'60'\N'96'")
check(".nf\nx\ty" + r"\N'9'y\N'32'z")
check(r"xy\N!66!z")
check(r"abc\N'88c")

check("x\\N'65\n.abc\n'xyz\\(zz")
check("x\\N'65\nunterminated")
check("x\\N\ny\\(zz")
check("x\\w'abc\n•'y")
check("x\\w'abc\ny")
check("x\\w\ny")
check(r"x\w'\(em'y\w'\nX'z")
check("x\\w'" + "界" * 1024 + "'y")
check("x\\h'3m\n.ignored\n'y")
check(r"x\0\|\^y\h!ab!z")
check("x\\\ny\\(zz")

check("\\N'65\nunterminated")
check("\\h'3m\n'")
check("x\n\\h'3m\n'\ny")
check("x\n\\&\ny")

# Vertical motion accumulates in .dv. Paragraph breaks reset the offset.
check(r"x\u2\dy H\d2\uO")
check(r"x\ry\dz\da\u\ub\dc\dd")
check(r"x\uy\v'1m'z\v'-0.5m'a")
check(r"x\v'50'y\uz")
check(r"x\v'0.9'y\v'5x'z\ua")
check(r"x\v'2c'y\v'-566u'z")
check("x\\v'-50\n'y\\dz")
check(r"\u\dx\u\dy")
check("x\\uy\nz\\da")
check("x\\uy\n.br\nz\\da")
check(".nf\nx\\uy\nz\\da")
check("x\\uy\n\nz\\da")
check(r"\fB\ux\dy")
check(r"\u\fBx\dy")
check(r"x\uy\fBz\da\fPb")
check(r"x\fBy\uz\fPa\db")
check(r"x\fBy\uz\s12a\db")
check(r"x\uy\(plz\da")

# Raw HTML requests share the inline tag set with fonts and motions.
check(r"X \<b\>Y\</b\> \@amp; \-")
check(".html a <section>\nhello")
check(".html a <section>\nhello\n.html a")
check(".html a <section>\n.html b <div><h2>\nTitle\n.html a <footer>")
check('.html - <div class="box"><p>abc<br/>')
check('.html - <a href="a&b">⚡ é &#62; x\'y</a>')
check(r'.html - <p>\(em \fBtext\fP \"')
check(".html a   <p>  a  b   ")
check(".html x <p><br />yo</p>")
check(".html - <html><head><title>Hello</title></head><body>")
check(".ihtml a <b>\nhi\n.ihtml a\nend")
check(".ihtml a <b>\nx\n.ihtml b <i>\ny\n.ihtml a\nz")
check(".ihtml a <q>\n.ihtml b <b>\nabc\n.ihtml a <q>\nhello")
check(".ihtml a <em>\nx\\uy\n.ihtml a <strong>\nz\\da\n.br\nnext")
check(".ihtml a <u>\nx\\fBy\n.ihtml a\nz\\fP!")
check(".html x <blockquote>\n.ihtml y <i>\nhi\n.html x\nnext")

# htmlroff paragraph layout and vertical spacing have their own units.
check(".margin 0\n.in 1i\n.ti -0.5i\nhi\n.br\n.margin 1\nback")
check(".nr .paragraph 0\nx\n.br\ny\n.br\n.nr .paragraph 1\nz")
check(".nr .margin 0\nx\n.br\n.nr .margin 1\ny")
check(".rr .margin\nhi")
check("a\n.nf\nb\nc\n.fi\nd")
check(".ns\n.sp 2\nx\n.sp 4\nz")
check(".ns\n.sv 2\n.rs\n.sv 2\n.sp 6i\n.sp |3\n.sp -1")
check(".vs 20\n.ls 2\nx\n.br\n.vs\n.ls\ny")
check(".vs +2\nx\n.br\n.vs 0\ny")
check(".ad r\n.na\nx\n.br\n.ad\ny\n.br\n.ad 3\nz")
check(".ad 2\nx\n.br\n.ad 5\ny")
check(".ad R\nx")
check(".margin\nx\n.margin 0 1\n.br\ny")
check(".in 1i\n.ti +.5i\nx\n.in -2i\ny\n.in\nz")
check(".po +2\n.ll -2\nx\n.br\n.po\n.ll\ny")
check(".ti\nx\n.in 2 3 4\n.ll 3 4\ny")
check(".pl 2\n.pn 1\n.rt 0\n.bp\nx\n.bp\ny")
check("a\\ b\n.ce 2\n\ncentered\nnext")

# Font names, point sizes and their registers are read in input order.
check(r"x\f[BI]one\f(CWtwo\fPthree\f0four")
check(r"x\fπy\f(XXz\fP.")
check(".ft B\na\n.ft I\nb\n.ft\nc")
check(".fp 6 ItalicMono\n.ft ItalicMono\nx\\f[ItalicMono]y")
check(".fp 3 ZZ\nx\\f(ZZy\\fBz")
check(".ft 11\nx\n.ft X\nq\n.fp 0 Z\n.fp 4\nw")
check(".ss 1\n.cs 1\n.bd 1\nx\\C'abc'y")
check(".ps 2\nx\n.ps +10\ny\n.ps\nz\n.ps 500\na")
check(r"x\s+2y\s0z\s44y\s(44z")
check(r"x\s+(12y\s-(10z\s0q")
check(r"x\sxy\s(a7z\s+rx\s+(a5y")
check(r"x\s2ay")
check("x\\s1\ny")
check("x\\s+\ny")
check("x\\f\ny")
check(r"\n(.f \fB\n(.f \fP\n(.f \fP\n(.f")
check(r"\n[.s] \n[.f] \n[.f0] \n[.s0]")
check(r"\s+2\n(.s \fB\n[.f] \s0\n[.s0] \f0\n[.f0]")

check(r"x\fBq\f\n(.fy")
check(r"x\s12q\s\n(.sy")
check(r"x\s(44q\s\n(.sy")

# getname reads bracket contents literally, with room for 98 runes and ].
check("a\\f[X\ny]z\\(zz")
check("a\\f[XY\nunterminated")
check("a\\f[\n]z")
check("a\\f[XY\n\\n(.s]z")
check("a\\f[\\n(.f\nxy]z")
check("a\\f[" + "界" * 98 + "]z")
check("a\\f[" + "界" * 99 + "]z")
check(".de font\n.ihtml x <b>\n..\na\\fBzz\\fPq")
check('.de font\n.ihtml x <font size="\\\\n(.s" face="\\\\n(.f">\n..\na\\fBz\\s12q\\fPz')
check(".de font\n.ihtml x\n.if \\\\n(.f==3 .ihtml x <b>\n..\na\\fBzz\\fPq")
check(".de font\nfoo\n..\na\\fBzz\\fPq")
check(".de font\n.ihtml x <em>\n..\na\\fBzzz\\(plq")
check(".de font\n.ihtml x <f\\\\n(.f>\n..\na\\fBzzz\\(plq")
check(".rm font\na\\fBzzz\\fPq")
check(".am font\n.ihtml y <u>\n..\na\\fBzz\\fPq")
check(".de font\n.ihtml f <b>\n..\n.ft B\nabc\n.ft R\nxyz")
check(".rn font old\n.de font\n.old\n.ihtml extra <u>\n..\n.ft B\nhello")

# .ds/.as and .de/.am share their names and differ in trailing newlines.
check(".ds x hello\n.x\nworld")
check(".ds x hello\n.x")
check(".ds x hello\n.x\n.br\nok")
check(".ds X plain\n.am X\nbody\n..\n.X\nnext")
check(".de X\nbody\n..\n.as X tail\n.X\nnext")
check(".de X\nbody\n..\n.as X tail\na\\*Xb")
check(".de X\nbody\n..\na\\*Xb")
check(".de X\nbody\n..\n\\*X")
check(".de X\nbody\n..\n.ds X text\n.X\nnext")
check(".ds X word\n.de X\nline\n..\na\\*Xb")
check(".ds X hi\n.de Y\nx\n..\n.rn X Y\n.Y\n\\*Y")
check(".ds name abc\n\\*[name]\\.")
check(".ds x hi\n.ds y there\n.rm x y\n\\*x\\*y")
check(".ds x .ihtml y <strong>\n.x\ntext\nnext")
check(".ds X Hello \\\\$1\n.X world\n!")
check(".de X\nhello \\\\$1\n..\n\\*Xthere")
check(".de A\n.br\n..\nx\\*Ay")
check(".de A\n.br\n..\n\\*Ay")
check(".ds x \\fBbold\\fP\n.x\nend")
check('.ds x hello\n.as x " world\n\\*x')
check(".ds x hey\n.x\nworld\\(zz")
check(".de XY\nhi\n..\n.ds A hello\\*(XYworld\n\\*A")
check(".ds xx hello\n.rn dummy xx\n\\*(xx")
check(".ds Ω omega\nx\\*Ωy")

check(".ds X hello\n.X arg\n\\n(.$")
check(".ds X \\\\$1:\n.X one\n\\$1end")
check(".de X\nx\\(zz\n..\n\\*X\nend")
check(".de X END\nyes\nEND\n.X")
check(".de X\nhi\n.. extra\n.X")
check(".de X\nhi\n..\\}\n.X")
check("x\\cYabc")

# .rn and .rm affect raw and regular requests as well as user macros.
check(".rn br BREAK\na\n.br\nb\n.BREAK\nc")
check(".rn br sp\na\n.sp 3\nb")
check(".rn html write\n.write - <p>x")
check(".rn ihtml foo\n.foo a <b>\ntxt\n.foo a")
check(".rn ihtml inline\n.inline a <b>\ntxt\n.inline a")
check(".rn if cond\n.cond 1 abc\n.cond 0 nope")
check(".rn ds S\n.S x plain\n.S x tail\n\\*x")
check(".rn de define\n.define abc\nhi\n..\n.abc")
check(".ds br hello\na\n.br\nb\n\\*(br")
check(".de br\nword\n..\na\n.br\nb")
check(".rm br\na\n.br\nb\n.de br\nword\n..\n.br")
check(".rn br br\na\n.br\nb")
check(".rn none br\na\n.br\nb")
check(".rn pl p\n.p 1\nok")
check(".rn margin m\n.m\n.m 0 2\nhi")
check(".rn rm del\n.del br\na\n.br\nb")
check(".rn rn move\n.move br line\na\n.line\nb")
check(".rn ft f\n.f Z\nhi")
check(".rn sp gap\n.gap 1\nhi")
check(".rm sp\nx")
check(".rm eof\nx")
check(".de eof\nend\n..\nstart")
check(".ns\nx\n.ns")
check(".de Q\nend\n..\n.em Q\nstart")
check(".ex\nx")
check(".rm sp\na\n.sv 2\nb")
check(".rm html ihtml ft nf\n.html H <section>\n.ihtml I <em>\n.ft B\n.nf\nx\ny")
check(".rn br previous\n.de br\n.previous\ncalled\n..\na\n.br\nb")

# One-shot traps run synchronously, after a logical newline or before
# the first output character. The macro can install another trap.
trap = ".de TR\n<TR>\n..\n"
for body in (
    ".it 1 TR\none\ntwo",
    ".it 1 TR\n\nab",
    ".it 2 TR\n.br\none\n.ft B\ntwo\nthree",
    ".it 1 TR\nx\\c\ny\nz",
    ".it 1 TR\n.if 1 Hello\nok",
    ".it 1 TR\nx\\\ny\nz",
    ".it 1 TR\n.de M\nhello\n..\n.M\nok",
    ".it 1 TR\n.it\nx",
    ".it 1 TR\n.it 1\nx",
    ".it 1 TR\n.ds X Hi\n\\*X\na",
    ".it 1 TR\n.nf\nOne\nTwo",
    ".it 1 TR\n\\&\ny",
    '.it 1 TR\n.\\"hi\ny\nz',
    '.it 1 TR\n\\"hi\ny\nz',
    ".it 1 TR\n\\N'10'",
    ".it 1 TR\n.ce 1\nTitle\nBody",
    ".it 1 TR\n.de TR\nreplacement\n..\nX\nY",
    ".wh 0 TR\nx\ny",
    ".wh 0 TR\n\nx",
    ".wh 0 TR\n.html - <hr/>\nx",
    ".wh 0 TR\n.ch TR 10\nx",
    ".wh 0 TR\n.ch XX\nx",
    ".wh 0 TR\n.ch TR\nx",
    ".wh 0 TR\n.wh 0\nx",
    ".wh 1 TR\n.ch TR 0\nx\nx",
    ".it 1 TR\n.wh 0 TR\nx\ny",
    ".dt 1 TR\nx",
    ".de MORE\n.it 1 TR\n..\n.it 1 MORE\none\ntwo\nthree",
    ".de MORE\n.wh 0 TR\n..\n.wh 0 MORE\nabc",
):
    check(trap + body)
check(".de TR\nx\\(zz\n..\n.wh 0 TR\n.it 1 TR\nABC")
check(".de TR\nx\\(zz\n..\n.it 1 TR\nABC")

# The control, no-break and escape settings consume one rune each.
check(".cc !\na\n.br\nb\n!br\nc\n!cc\n.br\nd")
check(".c2 !\na\n'br\nb\n!br\nc\n!c2\n'br\nd")
check(".cc !\n!de X\nHi\n..\n!X\n!cc\n.X")
check(".cc !\nx\\. y\\e\n!cc")
check(".cc !\n!margin\n!ss 1\nx")
check(".cc §\n§br\nfoo\n§cc\n.br\nhi")
check(".cc !\n!if 1 !sp 1\n!cc\nx")
check(".cc !\n!ft B\nHello\n!cc")
check(".cc !\n!c2 ?\n?cc\n.br\na")
check(".cc !\n!em Q\n!de Q\nend\n..\nabc")
check(".cc !\n!html - <p>Hello\n!cc")
check(".cc !\n!rn br B\na\n!B\nb")
check(".eo\nx\\(zz\\fBy\\n(.s\\*z\n.ec\n\\(em")
check(".eo extra\nx")
check('.eo\n.\\" test\nx\\e')
check(".ec !\n.ds X hey\nS !*X \\*X !n(.s")
check(".ec !\n!(zz\n.ec\n\\(zz")
check(".ec §\nx§(em §e §&y")
check(".ec ~\na~eb~\\c~~d~&e~<f~>~@ \\\\g\\(em ~(em\n.ec\nabc\\(en")
check(".ec ~\n.ds x ~fBhey~fP\n.ec\n\\*x")
check(".ec ~\n.ds x ~fBhey~fP\n~*x")
check(".ec ~\nx~\nnew\nok")
check(".ec ~\n~sZ\n~C\n~N!a\n~(x\nabc")
check(".ec ~\n~fBx~fPy")
check(".ec ~\nx~s12y~s0z")
check('.ec ~\n~" comment\n.next\n.x\nhi')
check('.ec ~\n.~" comment\nhi')
check(".ec ~\n.ec \\\n\\(em")
check(".ec ~\n.ds X foo\n~*X ~n(.s\n.ec\n\\*X")

check(r'\! hi \fBraw\fP \& text\n(.s & <α>' + "\nnext")
check(r"x\X!abc!y" + "\nnext")
check(r"x\X!abd" + "\n.br\nnext")
check(r"\X!abc" + "\n.br\nnext")
check(".ec !\nHi!!abc\n.ec\nDone")
check(r"\! raw \t tab \a end" + "\nhello")
check(r'\! raw \" comment' + "\nnext")
check(r"\! abc \\n(.s" + "\nnext")
check(r'\X"hi"' + "\nnext")
check(".ec ~\nx~X!abcy\nz")
check(".cc #\n#de X\n#br\n..\n#X\n#cc\n.X")

# Definition input ends at the terminator or at final EOF, even if
# a .so file or a macro supplied the initial portion of the definition.
check(".de A\nabc")
check(".am A\nabc")
check(".ig X\nignored")
check(".ig X END\nignored\nEND\nok")
check(".de X END\nabc\n.END")
check('.de X "a b"\nabc')
check(".de X E'ND\nabc")
check(".de X END\nabc\n  END extra\n.X")
check('.de X END\nabc\nEND\\"comment\n.X')
check(".de X\nabc\n....\nok")
check(".rn de def\n.def A\nhi")
check(".cc !\n!de X\nabc")
check(".de eof\nhello\nworld")
check(".am eof\nhello\nworld")
check(".de eof\n  hello\n\tworld\n..")
check(".ds T done\n.de X \\*T\nhi\ndone\n.X")
check(".de A\n.de B\nline\n..\n.A\ncont\n..\n.B")

check(".de X END\nline\nEN\\\nD\n.X")
check(".de eof\na\\\n  b")
check('.de X "stop here"\nline\nstop here\n.X')
check('.de X "a""b"\nhi')
check('.de X ""\nabc')
check(".de eof\nalpha\\")
check(".de X\n..\\\nrest")

# Conditional tests consume only their own expressions. Skipped input
# stays raw, so a nested block cannot expand strings or change registers.
check(".if 1 \\{\nyes\n.\\}\nend")
check(".if 1 \\{\\\nyes\n.\\}\nend")
check(".if 1 \\{\\\n.if h yes\n\\}\nend")
check(".if 0 \\{\\\nno\n.\\}\nend")
check(".if 1 \\{hello\\}\nend")
check(".if 1 \\{.br\nhello\n.\\}\nend")
check(".if 0 \\{\nno\nend")
check(".ie 1 yes\n.el no")
check(".ie 0 yes\n.el no")
check(".el unmatched\nend")
check(".el .br\nend")
check(".if h html\n.if !n notn\n.if t troff\n.if o odd\n.if e even\n.if !!t yes")
check(".if \\n(.s==10 yes\n.if !0 another")
check(".if 'a b'a b' yes\n.if !'x'y' yes\n.if /a/a/ yay")
check(".if -1 neg\n.if !-1 notneg")
check(".if 0 hidden\n.if 1\nnext")
check(".if t\nnext\nend")
check(".if n\nnext\nend")
check(".if\nnext")
check(".ie 1 .ie 0 first\n.el second\n.el third")
check(".if 1 \\(zz\nend")
check(".if 1 \\{\\\n.br\n\\(zz\n.\\}\nnext\\(qq")
check(".if 1 \\{\\\n.sp 2\nhello\n.\\}\nend")
check(".if 1 \\{\\\n.de TR\nhello\n..\n.\\}\n.TR")
check(".ie 1 \\{\\\na\n.\\}\n.el \\{\\\nb\n.\\}\nend")
check(".if 1 \\{\\\n.if 0 \\{\\\nb\n.\\}\nkeep\n.\\}")
check(".if 0 \\{\\\n.if 1 \\{\\\nx\n.\\}\n.\\}\nend")
check(".if 1<2 hit\n.if 2>=2 hit\n.if 4=4 hit\n.if 1&0 no\n.if 0:1 yes")
check(".if 0 \\{\n.\\}\n\\(zz")
check(".cc !\n!el stuff\n!cc")
check(".nr X 10 1\n.if 0 \\{\\\n\\n+X\n.nr X 99\n.\\}\nvalue \\nX")
check(".ds A abc def\n.if '\\*A'abc def' ok\n.if !'\\*A'abc def' no")
check(".ie 0 ignored\n" * 20 + ".el yes")
check(".ie 0 ignored\n" * 21 + "end", status=1)

# Tabs advance to the next four-rune stop, including the zero-width
# escape that tmac.s uses at the beginning of an IP label.
check("\\w'abc'\tx")
check("\tx\nα\tβ\tz\nab\tb\nabc\tc\n\\&\ttag")
check(".nf\n\tindented\nx\t\ttwo tabs")
for document in (
    "plain\n.PP\nnext",
    ".PP\nfirst\n.PP\nsecond\n.LP\nflush",
    ".SH \"ignored\"\nHeading\nStill bold\n.LP\nbody",
    ".NH\nA\n.NH 2\nB\n.NH 3\nC\n.NH\nD\n.NH 0\nE\n.PP\ntext",
    ".QP\nfirst\n.LP\nbody\n.QP\nquote\n.IE\nrest",
    ".QS\nfirst\n.PP\nnext\n.QE\nend",
    ".LP\none\n.QS\nquote\n.QS\nnested\n.QE\nback\n.QE\nend",
    ".LP\nx\n.RS\n.QP\nsecond\n.RE\nplain",
    ".LP\nx\n.RS\n.SH\nsecond\n.RE\nplain",
    ".QS\nquote\n.QE\n.PP\nend",
    ".RS\n.PP\nnested\n.RE\n.PP\nback",
    ".IP alpha 10\ntext\n.IP beta\ntext\n.PP\nend",
    ".LP\nintro\n.IP α\none\n.IP xx\ntwo\n.IP abc\nthree\n.IP\nfour",
):
    check(document, "-ms")

# tmac.s saves the current font and accepts word, suffix, prefix.
# A title diversion is replayed only when the manuscript body begins.
for document in (
    '.LP\n.B word , prefix\n.I "italic text" !\n.R hello\nbody',
    '.LP\n.B "" , prefix\nbold\n.I\nhi\n.CW\ncw\n.R\nrom',
    '.LP\n.BI bold\n.CW "a variable" , (\n.R "roman text" ! ignored',
    ".LP\n.B\ntest\n.I italic\nmore\n.R roman\nend",
    '.LP\n.SM "little text" . pre\n.LG\nbig\n.NL\nnormal',
    ".PP\n.SM\nsmall\n.PP\nregular\n.LG\nbig\n.SH\nHeading\n.PP\nbody",
    ".B word\n.I italic\n.PP\nend",
    ".TL\nTitle\n.AU\nAuthor\n.AI\nPlace",
    ".TL\nFirst\nSecond\n.LP\nbody",
    ".TL\nTitle\n.AU\nAuthor\n.PP\ntext",
    ".TL\nTitle\n.AU\nFirst\nSecond\n.AI\nGroup\nInstitute\n.PP\nbody",
    ".TL\nTitle\n.AU First\nAuthor\n.AI\nWork\n.AU\nTwo\n.AI\nPlace\n.SH\nHeading\n.PP\ntext",
    ".TL\nTitle\n.AU\nAuthor\n.AI\nOld\n.AI\nNew\n.NH\nHeading\n.LP\nbody",
    ".TL Title\n.AU Author\n.AI Work\n.LP\nbody",
    ".AU\nAuthor\n.AI\nPlace\n.LP\nbody",
    ".LP\ntext\n.TL\nTitle\n.AU\nAuthor\n.AI\nAffiliation\n.PP\nbody",
):
    check(document, "-ms")

# AB diverts the abstract until the first paragraph or heading.
for document in (
    ".AB\nSummary\n.AE\n.PP\nbody",
    '.AB "Executive summary"\nSummary\n.AE\n.LP\nbody',
    ".AB -\nSummary\n.AE\n.LP\nbody",
    ".AB\nSummary\n.PP\nNext\n.LP\nLast\n.AE\n.LP\nBody",
    ".AB\nSummary\n.AE",
    ".AB\nSummary",
    ".TL\nTitle\n.AB no\nSummary\n.AE\n.PP\nbody",
    ".TL\nTitle\n.AU\nName\n.AB\nSummary\n.AE\n.PP\nbody",
    '.TL\nTitle\n.AU\nName\n.AI\nPlace\n.AB "Editor note"\n.B word\n.AE\n.SH\nHeading',
    ".LP\nintro\n.AB\nSummary\n.AE\n.PP\nbody",
):
    check(document, "-ms")

# DS uses a keep, while ID, LD and CD begin directly.
for display in ("DS", "DS L", "DS I 4", "DS I 1i", "DS C", "DS B", "LD", "ID 1i", "CD", "BD"):
    check(f".LP\nstart\n.{display}\na  b\nc\n.DE\n.PP\nend", "-ms")
for document in (
    ".DS\na\n.DE\n.DS\nb\n.DE\n.PP\nend",
    ".LP\nstart\n.DS\none\n.DS L\ntwo\n.DE\nthree\n.DE\nend",
    ".LP\nstart\n.RS\n.DS I 1i\na\n.DE\nback",
    ".LP\nstart\n.DS\nabc",
    ".LP\nstart\n.DS\n.B\nabc\n.DE\nend",
    ".BD\nfoo\n.DE\nend",
):
    check(document, "-ms")

# A diversion captures formatted HTML without firing the body output trap.
check(".di X\nα < &\n.di\nbefore\n.X\n.X\nend")
check(".di X\none\n.di\n.da X\ntwo\n.di\n.X")
check(".di X\none\n.di Y\ntwo\n.di\nthree\n.di\n.X\n.Y")
check(".di X\none\n.di\n.rn X Y\n.Y\n.rm Y\n.Y")
check(".di X\none\n.di\n.de X\nreplacement\n..\n.X")
check(".di X extra\none\n.di\n.X")
check(".di X\n" * 20 + ".di\n" * 20)
check(".di X\n" * 21, status=1)
check("before\n.ab stop here\nafter", status=1)

for document in (
    ".KS\nkeep\n.KE\nend",
    ".LP\ntext\n.KF\nfloat\n.KE\nend",
    ".LP\ntext\n.KS\nkeep\n.KS\nnested\n.KE\nagain\n.KE\nend",
    ".LP\ntext\n.KS\n.PP\npara\n.PP\npara2\n.KE\nend",
    ".LP\ntext\n.KS\n.DS\nexample\n.DE\n.KE\nend",
    ".LP\ntext\n.KS\nkeep",
    ".LP\ntext\n.FS\nNote\n.FE\nend",
    ".LP\ntext\n.FS\nNote\n.FE\n.FF\nend",
    ".LP\ntext\n.FS\n.tm note\n.ds X demo\n.FE\nend \\*X",
    ".IP tag\ntext\n.FS\nnote\n.FE\nend",
    ".FS\nfirst note\n.FE\n.FG\nbody",
    ".TL\nTitle\n.FS\nNote\n.FE\n.AU\nMe\n.PP\nstart",
    ".LP\nx\n.FS\nA\n.FE\n.PP\ny\n.FS\nB\n.FE\nz",
):
    check(document, "-ms")
check(".LP\ntext\n.FS\nnote", "-ms", status=1)
check(".LP\ntext\n.FS\none\n.FS\ntwo\n.FE\n.FE", "-ms", status=1)

# t7.c stores formatted diversions alongside ordinary macro source.
# Arguments are expanded on invocation, including after .da and .rn.
for document in (
    ".de X\narg \\\\$1\n..\n.da X\nsaved\n.di\n.X hey\nend",
    ".di X\nsaved\n.di\n.am X\narg \\\\$1\n..\n.X hello\nend",
    ".de X\nbefore\n..\n.da X\nsaved\n.di\n.am X\nlast\n..\n.rn X Y\n.Y\nend",
    ".di X\none\n.di\n.am X\ntwo\n..\n.da X\nthree\n.di\n.X\nend",
    ".ds X text\n.da X\ndiverted\n.di\n.X\nend",
    ".di X\none\n.di\n.as X appended\n.da X\nthree\n.di\n.X\nend",
    ".di X\none\n.di\n.as X appended\nbefore \\*X after",
    ".di AX\nsaved\n.di\nbefore \\*(AX after",
    ".di X\none\n.di\n.am X\nextra\n..\n\\*X\nend",
    ".di X\none\n.di\n.am X\nextra\n..\n.ds X replaced\n.X\nend",
    ".di X\none\n.di\n.am X\nextra\n..\n.rm X\n.X\nend",
):
    check(document)

# The first footnote increases dn. RQ inserts a break before fixed
# keeps and defers floating keeps to the page header at EOF.
for document in (
    ".LP\nstart\n.KS\nabc\n.FS\nnote\n.FE\nend\n.KE\nx y\nz",
    ".LP\nstart\n.KS\nabc\n.FS\nnote\n.FE\nend\n.KE\n.PP\nxyz",
    ".LP\nstart\n.FS\nnote\n.FE\n.KS\nexample\n.KE\nnext word\nline",
    ".LP\nstart\n.FS\nnote\n.FE\n.PP\nnext\n.DS\nexample\n.DE\nend",
    ".LP\nstart\n.KF\nabc\n.FS\nnote\n.FE\nend\n.KE\nx y\nz",
    ".LP\nstart\n.KF\nabc\n.FS\nnote\n.FE\nend\n.KE\n.PP\nxyz",
    ".LP\nstart\n.FS\nnote\n.FE\n.PP\nnext\n.KF\nexample\n.KE\n.KF\nsecond\n.KE\nend",
):
    check(document, "-ms")

with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    src = root / "doc"
    src.write_text("first\nnext\\(zz\n")
    check("", src)
    check(f".so {src}\nafter\\(xx")
    for doc in (".de X", ".de X\nabc", ".de X\nabc\n..", ".de eof\nhello\nworld"):
        src.write_text(doc)
        check("", src)
    src.write_text(".de XX\nfrom file\n")
    check(f".so {src}\nextra\n..\n.XX")
    check(f".so {src}\nmore")
    src.write_text(".de XX\nfrom file")
    check(f".so {src}\nextra\n..\n.XX")
    src.write_text(".de XX")
    check(f".so {src}\n\nfrom caller\n..\n.XX")
    custom = root / "troff/font/devutf/utfmap"
    custom.parent.mkdir(parents=True)
    custom.write_text("☃\tzz\tα\tzz\t!\tmi\n+\txy\nΩ\txx")
    check(r"test \(zz\(xy\(xx\(mi\(*a", environ=dict(env, PLAN9=tmp))
    for n in (192, 193, 194):
        custom.write_text("a\tzz\n" * n + "b\txx\n")
        check(r"test \(xx\(zz\(zz", environ=dict(env, PLAN9=tmp))
    check(r"test \(αβ", environ=dict(env, PLAN9=tmp))
