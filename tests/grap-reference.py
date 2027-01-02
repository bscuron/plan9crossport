"""Compare grap error context, document recovery, diagnostics and exit status."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile

reference = Path(os.environ["PLAN9"]).resolve() / "bin/grap"
tools = Path(sys.argv[1]).resolve() / "bin"
cases = [
    'define foo { print "$1" }\nfoo( hello )',
    "print 2/0", "print 3%0", "print 2/0+3", "print 1/0; print 2",
    "print 1/0\nprint 3", "print a=3\nprint a", "a=1/0", "print z",
    "print x", "print z+2", "print tan(1)", "a=1\na+=2\nprint a",
    "a=2\nprint a++", "print 1+", "print (2+3", "print 1+\nprint 2",
    "frame bad", "ticks x at 1,2", 'label left up .1 "test"',
    "coord log\n1 1\n2 2", "coord log x\n0 1", "coord log y\n1 0",
    "coord log x x 0,100 y 1,10\n1 1\n10 10", "coord log x\nplot 0 at 0,1",
    "coord log x\nticks bottom at 0,1", "coord log y\nticks left at -1,2",
    "coord log x\nticks bottom from 0 to 4", "coord log x\nticks bottom at 0,1 in .2",
    "coord log y\ngrid left at 0; print 4", "coord log x\nticks bottom at 0\nprint 2",
    "coord log x\nticks at 0", "coord log x\nticks left at 0\n1 1",
    "ticks bottom from 1 to 200", "ticks bottom from 1 to 201", "grid y from 1 to 222 by 1",
    "ticks bottom from 1 to 201 by 1 in .2", "ticks left from 1 to 205; print 7",
    "ticks bottom from 1 to 5 by 0", "ticks bottom from 0 to 4 by * 2",
    "ticks bottom from 2 to 1 by / 1",
    "coord A x 0,10\ncoord A log x\nframe", "coord A x 0,10\ncoord A log x\nframe\ngraph B\n1 2",
    "1 0\ncoord log y", "0 1\ncoord log x", "coord log x log x\n1 2",
    "coord log log x 1,100 y 1,100\n1 1\n10 10",
    "print sqrt(-1)\nprint log(0)\nprint exp(500)",
]


def run(exe, prefix, source, flags=("-l",)):
    with subprocess.Popen([exe, *prefix, *flags], cwd=cwd, text=True, stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE) as proc:
        try:
            out, err = proc.communicate(source, timeout=5)
        except subprocess.TimeoutExpired:
            proc.kill()
            raise
    err = err.replace(str(exe) + ":", "grap:")
    # Verify the actual process ID before comparing the two invocations.
    err = err.replace(f"define pid /{proc.pid}/", "define pid /PID/")
    if source.startswith(".G1\nprint pid\n"):
        assert err.startswith(f"\t{proc.pid:g}\n"), err
        err = err.replace(f"\t{proc.pid:g}\n", "\tPID\n", 1)
    if "-d" in flags:
        digits = "".join(f" <{ch}>" for ch in str(proc.pid))
        out = out.replace(f"define pid /{proc.pid}/", "define pid /PID/")
        out = out.replace(f"{digits} </>delimstr definition / <{proc.pid}>",
                          " PID </>delimstr definition / <PID>")
        out = out.replace(f"installing pid as \x60{proc.pid}'", "installing pid as \x60PID'")
    return proc.returncode, out, err


with tempfile.TemporaryDirectory() as cwd:
    documents = [f"before\n.G1\n{case}\n.G2\nafter\n" for case in cases]
    documents.extend([
        ".G1\n0 1\ncoord log x\n.G2\n",
        ".G1", ".G1\n", ".G1\nprint 2\n", ".G1\n2 2", ".G1\n1 1\n.G2",
        ".G1\n1\t2\n", ".G1\n1 2\n\n", ".G1\nprint 1\n.G2\n.G1\nprint 2\n",
        ".G1\nprint 1/0\n", ".G1\nprint z\nprint 2\n", ".G1\ncoord log x\n0 1\n",
        ".G1\nprint pid\n.G2\n", ".G1\ndefine pid /42/\n.G2\n.G1\nprint pid\n.G2\n",
    ])
    Path(cwd, "values").write_text("print 1\nprint 1/0\nprint 8\n")
    Path(cwd, "nested").write_text('copy "values"\nprint 3\n')
    Path(cwd, "good").write_text("1 2\n2 4\n3 6\n")
    Path(cwd, "badlog").write_text("coord log y\n1 0\n2 3\n")
    Path(cwd, "missing").write_text('copy "absent"\nprint 2\n')
    for filename in ("absent", "missing", "values", "nested", "badlog", "good"):
        documents.append(f'before\n.G1\nprint 1\ncopy "{filename}"\nprint 4\n.G2\nafter\n')
    documents.append('before\n.G1\ncopy "good"\nprint 3/0\n.G2\nafter\n')
    for i, case in enumerate((
        "if 1 then {print 1/0}", "if 0 then {print 3} else {print 1/0}",
        "for i=1 to 2 do {print 1/0}", "if 1 then {if 1 then {print 1/0}}",
        "define bad {print $1/0}\nif 1 then {bad(5)}",
        'define bug {if 1 then {copy "absent"}}\nbug',
        'define row {if $1 then {print 1/0} else {copy "absent"}}\ncopy thru row until "STOP"\n1\nSTOP',
    )):
        Path(cwd, f"inner{i}").write_text(f"print 2\n{case}\nprint 8\n")
        Path(cwd, f"outer{i}").write_text(f'copy "inner{i}"\nprint 3\n')
        documents.append(f'before\n.G1\nprint 1\ncopy "outer{i}"\nprint 4\n.G2\nafter\n')
        documents.append(f"before\n.G1\nprint 1\n{case}\nprint 4\n.G2\nafter\n")
    Path(cwd, "data").write_text("10\n20\n30\n")
    for case in (
        "define bad { print $1/0 }\nbad(4)",
        "define bad {print 1/0}\ndefine outer {bad}\nouter\nprint 4",
        "define row {print $1/0}\nrow(10); print 99\nprint 4",
        "define bad {print $1/0}\ncopy thru bad\n10\n20\n30",
        'define bad {print $1/0}\ncopy "data" thru bad\nprint 8',
        "define x1 {1}\nprint x1/0\nprint 6",
        "define trouble { print tan(5) }\ntrouble\nprint 4",
    ):
        documents.append(f"before\n.G1\n{case}\n.G2\nafter\n")
    graphs = (
        "graph One\n1 2\n3 4\ngraph Two with .sw at One.se + (1,0)\n5 6\n7 8",
        "graph A\nframe ht 3 wid 4\ngraph B\nframe",
        "graph A.B at 1,2    \nframe", "graph\tA at 1,2 # comment\nframe",
        'graph A at B.ne; copy "nonexistent"\nframe',
        "define foo {abc}\ngraph Z at foo\nframe",
        "graph A\n1 2\ngraph B\n3 4\ngraph C\n5 6",
        "graph A\nframe dashed\ngraph B\nframe\n.G2\n.G1\nframe",
    )
    # A generated default coordinate survives reset, but the first
    # declaration in the initial graph still refers to the literal gg.
    coordinates = (
        "coord x 0,10\ncoord y 0,10\n1 2\n.G2\n.G1\n1 2",
        "coord x 0,10\ncoord y 0,10\n1 2\ngraph B\n1 2",
        "coord x 0,10\ncoord y 0,10\n1 2\n.G2\n.G1\ncoord x 0,10\ncoord y 0,10\ncoord x 1,2\n1 2",
        "coord x 0,10\ncoord y 0,10\n1 2\n.G2\n.G1\ncoord A x 1,10\ncoord B x 1,10\ncoord y 0,10\n1 2",
        "coord A log x\ncoord A\n10 2\n20 4",
        "coord log x x 1,100 log y y 1,100\n10 10",
        "coord log x log y x 1,100 y 1,100\n10 10",
        "coord log x x 0,10 log y\n10 10",
        "coord log x\nframe", "coord log x\nticks off\nframe",
        "coord log y\nticks bottom at 1,2", "coord log x\nticks left at 1,2",
    )
    rows = (
        'draw "o"\n1 2\ncoord A\n2 3', 'draw dashed "X"\n1 2\ncoord A\n3 4',
        'draw dashed "X"\nnext at 1,2\ncoord A\n3 4',
        'draw "x"\n1\n2\nnew "y"\n3', 'draw solid "x"\n1 2 3\n4 5\nnew dotted\n1 2',
        'draw A dashed\nnext A at 1,2\nnext A at 3,4 dotted',
        "1,2 3,4", "-1,+2,+3", ".1 .2.3 -4e-1 +.5i", "1i 2i",
        "1 2 # annotation", "1,2,", "1,,2", "1 2 x", "1 2 a 3", "1 2*3", "1 2 -",
        "draw", "draw A", "new", "draw dashed dotted", 'draw "x" "y"', 'draw "x" dashed "y"',
        "next 1,2", "next A 1,2", "next at 1 2", "next at 1,2,3",
    )
    # Continue the last columns on a fresh line so the original's
    # diagnostic buffer wrap does not depend on the PID's digit count.
    for n in (199, 200, 201):
        body = " ".join(["1"] * 199) + " \\\n" + " ".join(["1"] * (n - 199))
        documents.append(f"before\n.G1\n{body}\n.G2\nafter\n")
    labels = (
        "pointsize=12\n1 2 3", 'pointsize=12\ndraw "x"\n1 2 3',
        'pointsize=12\ndraw solid "x"\n1 2 3', "pointsize=12\nplot 2 at 1,2",
        'pointsize=10\nlabel left "abc" size +2 "def"',
        'pointsize=11.9\nlabel top "a" "b" size -2.5 "c" size /2 "d"',
        'pointsize=13\nlabel top "x" size *2 "y"\n"z" at 1,2',
        "pointsize=9\n1 2\npointsize=11\n2 3", "pointsize=10\n1 2\n.G2\n.G1\n1 2",
        'ticks left wid 2 at 1,2\nlabel "a"\nlabel "b"',
        'grid y wid 1 at 3\n.G2\n.G1\nlabel left "x"',
        'label left "X" top 2', 'label left "X" bottom 2',
        'label "abc" wid -.00001', 'label left "x" "y" above rjust below',
        'label top "abc" up 1 down .5 right .25 left .1',
    )
    formats = (
        'print sprintf("a",1)', 'print sprintf("%g",1,2,3)', 'print sprintf("%%",1,2)',
        'print sprintf("%g %g %g %g",1,2,3,4,5)', 'label top sprintf("%g",1,2,3,4,5)',
        'print sprintf("%g",1,2,3,4,5) size 11', 'print sprintf("%g",1,2,3,4,5); print 9',
        '"hello" sprintf("%g",1,2,3,4,5) at 2,2', 'label top "X" bad',
    )
    for body in (*labels, *formats, *rows, *coordinates, *graphs, "graph\nframe", "graph \nframe", "graph lower at 1,2\n1 2",
                 "graph A\n1 2\ngraph b\n3 4"):
        documents.append(f"before\n.G1\n{body}\n.G2\nafter\n")
    comparisons = [(source, ("-l",)) for source in documents]
    comparisons.extend((f".G1\n{body}\n.G2\n", ("-d", "-l")) for body in (*labels, *coordinates, *graphs))
    comparisons.append(("text only\n", ("-d",)))
    for case in ("", "print 1+2*3\nprint \"hello\"", "a=2\nprint a", "1 2\n3 4",
                 "frame ht 2 wid 4", "ticks off\n1 2", "# test\nprint 3; print 4",
                 "print 2\n.G2\n.G1\nprint 4", 'label left "abc"', "print -1.3e-2",
                 "1 2 3", "frame", "coord x 0,10 y 0,10\n1 2",
                 "coord A x 0,10 y 0,20\n1 2", "coord log log x 1,100 y 1,100\n1 1\n10 10",
                 "coord x from 0 to 2 y from 2 to 4\n1 2", "coord x (0,2) y (1,3)\n1 2",
                 "coord x 0,1\ncoord y 0,1\n1 2", "coord A x 0,1\ncoord B y 0,1\n1 2",
                 "draw A dashed\nnext A at A 1,2\nnext A at A 3,4",
                 "line from 0,0 to 2,2 dashed", "circle at (1,2)", "plot 2 at 2,3",
                 "draw solid\nnext at 1,2\nnext at 3,4", 'ticks bottom from 1 to 8 by * 2 "%.1f"',
                 "ticks bottom at 2,4 in .2 at 5,6", "grid left at 2,4",
                 "grid x ticks off dashed from 0 to 10 by 2", "draw dashed\n1 2\n.G2\n.G1\n3 4",
                 "if 0 then {print 2}", "if 1.5 then {print 4}", "if 1 then {}",
                 "if 0 then {print 1} else {print 3}", "if 2 then {print 7} else {print 3}",
                 "if 1==1 then {print 1}", "if 1 then { 1 2 }", "if 1 then {print 1}; print 3",
                 "for i=1 to 2 do {print i}", "for i from 2 to 1 do {print i}",
                 "for i from 1 to 8 by * 2 do { print i }", "for i=1 to 3 do {next at i,i*i}",
                 "for i=1 to 2 do { if i>1 then {print i} }",
                 "for i=1 to 3 do {for j=1 to 2 do { print i+j }}",
                 "define foo {print 3}\nfoo", "define two /2/\nprint two+two",
                 "define row {$1 $2}\nrow(1,2)\nrow(3,4)", "define twice { $1+$1 }\nprint twice(15)",
                 "define sum {$1+$2}\nprint sum((3*2), 5)", 'define foo { print "$1" }\nfoo( hello )',
                 "define val {4}\ndefine item {print val}\nitem",
                 "define f {$1+1}\ndefine g {print f($1)}\ng(4)",
                 "define add {$1+$2}\ndefine result {print add($1,$2)+$2}\nresult(12,34)",
                 "define foo {$1+1}\ndefine bar {foo($1)}\ndefine baz {print bar($1)}\nbaz(34)",
                 "define two {2}\ndefine add {$1+$2}\nprint add(two,two)",
                 "define foo {2}\ndefine bar {foo}\ndefine baz {print bar}\nbaz",
                 "define row {$1 $2}\nif 1 then {row(1,2)}",
                 "define row {print $1}\nfor i=1 to 2 do {row(i)}",
                 "define val {4}\nif 0 then {print val} else {print val}",
                 "define val {4}\nfor i=1 to 2 do { print val }",
                 "define val {4}\nfor i=1 to 2 do {print val}",
                 "define item {print $1}\nif 1 then {item(5); item(6)}",
                 "define row {print $1}\nfor i=1 to 2 do { if i>1 then {row(i)} }",
                 "define foo {print $1}\nfor i=1 to 2 do {for j=1 to 3 do {foo(i+j)}}",
                 "if 0 then {define mark @2@}\nprint 2",
                 "if 1 then {define mark @2@}\nprint mark",
                 "if 1 then {define mark @2@} else {define mark @3@}\nprint mark",
                 "define mark @1@\nif 1 then {define mark @2@}\nprint mark",
                 "for i=1 to 2 do {define mark @2@}\nprint mark",
                 "define foo {if $1 then {define mark @2@}}\nfoo(1)\nprint mark",
                 "define foo {if $1 then {define mark @2@} else {define mark @3@}}\nfoo(1)\nprint mark",
                 "define mark @1@\nfor i=1 to 2 do {if i>1 then {define mark @2@}\nprint mark}",
                 "define mark @1@\nif 1 then {print mark} else {define mark @2@}",
                 'if 1 then {print 2} else {copy "missing"}',
                 'if 0 then {copy "missing"}\nprint 3',
                 "if 1 then {define val @4@\nprint val}\nprint val",
                 "if 1 then {if 1 then {define val @4@}}\nprint val",
                 "if 1 then {if 0 then {define val @5@} else {define val @4@}}\nprint val",
                 "if 1 then {define val @4@};print val",
                 "define foo {if 1 then {print $1}}\nfoo(4)",
                 "define foo {print $1}\ndefine go {if 1 then {foo($1)}}\ngo(4)"):
        comparisons.append((f".G1\n{case}\n.G2\n", ("-d", "-l")))
    # Each row and call fills a fresh 100-slot frame. Unused slots still
    # push empty strings in the trace, even after a longer invocation.
    fields = [str(i) for i in range(1, 101)]
    for case in (
        'define pair {print $1$2}\npair(1,3)\npair(1)',
        'define row {print "$1$2"}\ncopy thru row until "END"\n1 2\n3\nEND\nrow(4)',
        'copy thru {print $2$1} until "END"\n1\n2 3\nEND\nnameless(5)',
        'define high {print $33+$100}\nhigh(' + ','.join(fields) + ')',
        'copy thru {print $33+$100} until "END"\n' + ' '.join(fields) + '\nEND',
        'copy thru {print $1} until "END"\n1\nEND\nnameless(3)',
        'copy thru {print $1} until "END"\n1\nEND\n.G2\n.G1\nnameless(3)',
        'copy thru {print $1} until "END"\n1\nEND\ncopy thru {print $1+2} until "END"\n2\nEND\nnameless(3)',
        'copy thru {print $1} until "END"\nEND\ncopy thru nameless until "STOP"\n4\nSTOP',
        'define row {print $1}\ncopy thru row until "END"\n1\nEND\nrow(2)',
        'define row {print $1}\ncopy thru row until "END"\n1\nEND\nrow(2) + 3',
        'define nameless {print 4}\ncopy thru @print $1@ until "END"\n1\nEND\nnameless(3)',
    ):
        for flags in (("-l",), ("-d", "-l")):
            comparisons.append((f".G1\n{case}\n.G2\n", flags))
    # The final name of a suspended macro may read its arguments from
    # a caller after the branch installs a new definition.
    for case in (
        'define foo {if $1 then {define mark @2@}\nprint mark}\nfoo(1)\nprint mark',
        'define foo {if 1 then {define mark @2@}}\nfoo\nprint mark',
        'define foo {if 1 then {define mark @2@}\nprint mark}\nfoo\nprint mark',
        'define foo {if 1 then {define mark @print $1@}\nmark}\nfoo(1)(2)',
        'define foo {if 1 then {define mark @2@}\nprint $1}\nfoo(4)',
        'define show {print $1}\ndefine foo {if 1 then {define mark @2@}\nshow}\nfoo(1)(4)',
        'define foo {if 1 then {define mark @2@} else {define mark @3@}}\nfoo\nprint mark',
        'define foo {if 1 then {define mark @2@}\nprint mark+1}\nfoo\nprint mark',
        'define foo {if 1 then {define mark @2@}\nprint 3}\nfoo(1)\nprint mark',
        'define foo {if 1 then {define mark @2@}\nprint mark}\ndefine outer {foo(1)}\nouter(2)\nprint mark',
        'define foo {if 1 then {define mark @2@}\nprint mark}\ndefine outer {foo(1)}\nouter\nprint mark',
        'define show {print $1}\ndefine foo {if 1 then {define mark @2@}\nshow}\nfoo(1)(4); print 7',
        'define show {print $1}\ndefine foo {if 1 then {define mark @2@}\nshow}\nfoo(1)(4)+3',
        'define foo {if 1 then {define mark @2@}\nif 1 then {define mark @3@}\nprint $1+mark}\nfoo(4)',
        'define foo {if 1 then {define mark @2@}\nprint mark}\nfor i=1 to 2 do {foo(i)}',
        'define show {print $1}\ndefine foo {if 1 then {define mark @2@}\nshow}\nfoo(1)("abc")',
    ):
        for flags in (("-l",), ("-d", "-l")):
            comparisons.append((f".G1\n{case}\n.G2\n", flags))
    Path(cwd, "simple").write_text("print 2\n")
    Path(cwd, "chain").write_text('copy "simple"\nprint 3\n')
    Path(cwd, "rows").write_text("3\n")
    Path(cwd, "suffix").write_text("1\nEND\nprint 5\n")
    for case in (
        'copy "simple"', 'copy "simple"\nprint 6', 'copy "chain"',
        'copy "simple"\ncopy "simple"\nprint 5', 'if 1 then {copy "simple"}\nprint 4',
        'copy "absent"', 'copy thru {print $1} until "END"\n3\nEND',
        'copy until "END" thru {print $1}\n3\nEND', 'copy thru {print $1}\n3',
        'copy "rows" thru {print $1}', 'copy "rows" thru {print $1}\nprint 5',
        'define row {print $1}\ncopy "rows" thru row',
        'define row {print $1}\ncopy thru row until "END"\n3\nEND\nprint 4',
        'copy thru {print $1} until "END"\n3\n\n4\nEND',
        'copy thru {print $1+$2} until "END"\n1 2\nEND',
        'copy thru {$1 $2} until "END"\n1 2\n3 4\nEND',
        'copy "suffix" thru {print $1} until "END"\nprint 6',
        'copy "good" thru {$1 $2}', 'copy thru {print $1} until "END"\n"hello"\nEND',
        'copy thru {print $1} until "END"\n3\nEND\ncopy thru {print $1} until "END"\n4\nEND',
        'copy thru {if $1 then {print $1}} until "END"\n1\nEND',
    ):
        comparisons.append((f".G1\n{case}\n.G2\n", ("-d", "-l")))
    comparisons.append((".G1\n1 2\n3 4\n.G2\n", ("-d",)))
    for source, flags in comparisons:
        expected = run(reference, [], source, flags)
        for exe, prefix in ((tools / "grap", []), (tools / "9", ["grap"])):
            actual = run(exe, prefix, source, flags)
            if expected != actual:
                raise AssertionError((source, flags, exe, expected, actual))
    print(f"grap matched {len(comparisons)} documents")
