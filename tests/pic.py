"""Compare pic layouts, file transitions and diagnostics across all three devices."""
from pathlib import Path
import os
import subprocess
import tempfile

reference = Path(os.environ["PLAN9"]).resolve() / "bin"
nine = Path(os.environ.get("NINE", "zig-out/bin/9")).absolute()
# Standalone strings stack using textht. The explicit ht attribute sets
# the whole stack height. Intervening placement changes how flags combine.
labels = [
    '"one" "two"', '"one" "two" ht 1', '"one" ljust "two" rjust "three"',
    '"one" above below', '"one" below above', '"one" ljust rjust',
    '"one" rjust ljust', '"one" ljust center', '"one" spread',
    '"one" above at 0,0 ljust', '"one" above at 0,0 ljust rjust',
    '"one" ljust at 0,0 above', '"one" invis', '"one" "two" invis',
    '"one" above "two" below with .nw at 0,0',
    '"one" above "two" below ht .5 with .ne at 0,0',
    '"one" at 1,1 "two"', 'box "one" above below',
    'box "one" ljust center', 'box "one" ljust at 0,0 above',
    '"one" "" "three"', '"one" rjust spread "two" ljust',
]

# Scalar attributes can omit the direction. Explicit directions are
# applied when the primitive is built, after attributes have been read.
lengths = [
    "line 2*linewid", "move 1.5 then up 2", "up\narrow 1.5",
    "line up 1 -> 2", "line up 1 then 2", "move up then 2",
    "line right ->", "line right <->", "line up sqrt(4)",
    "line right 1 then min(1,2)", "line up !0",
    "A: box wid 1\nline up A.wid", "A: box wid 1\nline up last box.wid",
    "A: circle rad .25\nline A.rad", "x=0\nline up x then right 1",
    "box wid ht", "box size 3", "ellipse down 1", "circle left 1",
    "up\nbox right 1\nline 1", "arc up 1", "arc clockwise", "arc cw ccw",
]
# Only a space after .PS enables numeric scanning. A single width
# preserves the aspect ratio. Pic and svgpic enforce both page limits.
sizes = [
    " 4i 9", " 4 3i", " 3+1", " 4.5", " 2e0 1e0", " x 3",
    "\t4 3", "4 3", "  2.5 3.5", " -2 1", " 0 1", " 3 0",
    " 12 10", " 12 20", " 10 13", " 1 13", " 8.5 11",
]
# circgen saves the dimensions before warning. A bad radius skips
# the picture and consumes a physical line of diagnostic context.
radius_warnings = [
    "circle rad 0", "ellipse ht -1", "circle rad -1\nbox",
    "box\nellipse wid -1 ht -2", "circle rad", "ellipse diam",
    "circle rad 0; print Here", "ellipse diam 0\nprint Here\nbox",
    "circle rad 0\n.PE\n.PS\nbox", "circle rad 0\n.PE\n.PS\ncircle same",
    'copy "warn"\nprint 2', 'copy "warn_eof"\nprint 2',
    "A: ellipse wid 3 ht 0", "print 42\ncircle diam -2.5",
]
# The warning consumes the physical line after one token of lookahead.
# Completed expressions can still print or assign a fallback result.
expression_warnings = [
    "print 1/0", "print 4%0", "print -3%0", "print 3%-.75", "print 8/(4-4)",
    "print 1/0 + 2", "print 1/0+2", "print 1/0; print 3", "print 1/0\nprint 2",
    "print 1+(3/0)*3", "print 3 + 2/0", "print 1/0 # comment",
    "x=4/0\n.PE\n.PS\nprint x", "box ht 1/0 wid 3", "box\nprint 1/0",
    "print 1/z", "print 3%(a)", "print z", "print z+2", "print 2+a", "print (a)+3", "print sqrt(a)",
    "b=a\n.PE\n.PS\nprint b", "box wid a", "line up a",
]
# Component selection reduces before yacc requests the next token.
# Short and long spellings differ in the scanner's newline lookahead.
components = [
    "A: box\nprint A.rad", "A: arc\nprint A.wid", "A: arc\nprint A.width",
    "A: arc\nprint A.ht", "A: arc\nprint A.radius", "A: circle\nprint A.n.rad",
    "A: circle\nprint A.n.wid", "A: spline\nprint A.ht", "A: move\nprint A.wid",
    "A: arrow\nprint A.rad", "A: 1,2\nprint A.wid", "A: 1,2\nprint A.rad",
    "A: box\nprint A.foo", "A: [box]\nprint A.foo", "A: [box]\nprint A.bad+2",
    "A: [foo=2;box]\nprint A.foo+2", "A: box\nprint A.rad; print 3",
    "box\nprint last box.rad", "A: box\nprint 2*A.rad", "A: box\nprint A.rad+4",
    "A: box\nx=A.rad\n.PE\n.PS\nprint x", "A: box\nbox at A.rad,2",
    "A: box\nprint (A.rad)", "print Here.wid", "print Here.rad",
]
# sprintgen clears its argument index but retains five numeric slots.
# New calls overwrite only the supplied arguments, even across pictures.
formats = [
    'print sprintf("%g")', 'print sprintf("%g %g",1)',
    'print sprintf("%g",1,2)\nprint sprintf("%g %g",3)',
    'print sprintf("x",1,2,3,4,5,6)\nprint sprintf("%g %g %g %g %g")',
    'print sprintf("%%",1,2)\nprint sprintf("%g %g")',
    'print sprintf("%%g",2)\nprint sprintf(sprintf("%%g"),42)',
    'print sprintf(sprintf("x=%%.1f"))',
    'print sprintf(sprintf("x=%g y=%%.1f",2),3.5)',
    'print sprintf(sprintf(sprintf("%%%%g")),42)',
    'print sprintf("%g",3)\n.PE\n.PS\nprint sprintf("%g")',
    'box sprintf("x",3)\nbox sprintf("%g")',
    '[print sprintf("%g",4,5);box]\nprint sprintf("%g %g",2)',
    'print sprintf("%.2lf",1.25)', 'print sprintf("%F",2.5)',
    'print sprintf("%g %g %g",sqrt(-1),log(0),exp(500))',
    'print sprintf("%+08G %08f %-8F",exp(500),log(0),sqrt(-1))',
    'print sprintf("a",1,2,3,4,5,foo=7)\nprint foo',
    'print sprintf("%g",1/0)',
]
# copythru stores the newline on the template and retains the last
# anonymous definition as nameless, including across picture boundaries.
thru_reuse = [
    'copy thru {print $1} until "END"\n1\nEND\nnameless(3)',
    'copy thru {print $1} until "END"\n1\nEND\n.PE\n.PS\nnameless(3)',
    'copy thru {print $1} until "END"\nEND\ncopy thru nameless until "STOP"\n4\nSTOP',
    'copy thru {print $1} until "END"\n1\nEND\ncopy thru {print $1+2} until "END"\n2\nEND\nnameless(3)',
    'define nameless {print 4}\ncopy thru @print $1@ until "END"\n1\nEND\nnameless(3)',
    'define row {box wid $1}\ncopy thru row until "END"\n1\nEND\nrow(2) "label"',
    'copy thru {box wid $1} until "END"\n1\nEND\nnameless(2) "label"',
]
# Scanner history includes a macro's name and the pushed replacement.
# A thru row contributes only its expanded text to the diagnostic.
macro_warnings = [
    # If the warning fires inside the replacement, eprint starts reading
    # at the call's closing parenthesis. A bare name has one byte pushed
    # back, so an immediate newline also consumes the following line.
    'define wrap {print $1}\nwrap(1/0+7)',
    'define val {0}\ndefine wrap {print $1}\nwrap(1/val+7)',
    'define bad {print 1/0; print 22}\nbad(3); print 6',
    'define bad {print 1/0+7}\nbad',
    'define bad {print 1/0+7}\nbad # hello',
    'define bad {circle rad 0; print 2}\nbad; print 6',
    'define bad {circle rad $1}\nbad(0)', 'define bad {print $1/0}\nbad(2)',
    'define bad {print 1/0}\nbad', 'define bad {print 1/0}\ndefine outer {bad}\nouter',
    'define bad {print $1/0}\nbad(5); print 3', 'define val {0}\nprint 3/val',
    'define val {0}\nprint 3/val + 7', 'define val {0}\ncircle rad val',
    'define bad {print $1/0}\ncopy thru bad until "END"\n4\nEND',
    'copy thru {print $1/0} until "END"\n4\nEND',
]
documents = [
    *(f"before\n.PS\n{body}\nprint 4\n.PE\nafter\n" for body in macro_warnings),
    *(f"before\n.PS\n{body}\n.PE\nafter\n" for body in thru_reuse),
    *(f"before\n.PS\n{body}\n.PE\nafter\n" for body in formats),
    *(f"before\n.PS\n{body}\n.PE\nafter\n" for body in components),
    *(f"before\n.PS\n{body}\n.PE\nafter\n" for body in expression_warnings),
    ".PS\nprint sqrt(-1)\nprint log(0)\nprint exp(500)\nprint -4%2\n.PE\n",
    *(f"before\n.PS\n{body}\n.PE\nafter\n" for body in radius_warnings),
    "".join(f".PS{opts}\nbox wid 2 ht 1\n.PE\n" for opts in sizes),
    ".PS\nline right 13\n.PE\n.PS\nline up 14\n.PE\n",
    ".PS\nmaxpswid=3\nmaxpsht=2\nbox wid 10 ht 12\n.PE\n",
    ".PS\nscale=2\nbox wid 18 ht 4\n.PE\n",
    ".PS\nmaxpswid=0\nbox\n.PE\n",
    ".PS\nmaxpsht=0\nbox\n.PE\n",
    ".PS 3\nline up 1\n.PE\n.PS 3 1\nline up 1\n.PE\n.PS 3 2\nline right 1\n.PE\n",
    "".join(f".PS\ntextht=.25\ntextwid=1\nup\nA: {body}\nprint A.ht\nprint Here\n.PE\n"
            for body in labels),
    "".join(f".PS\n{body}\nprint Here\n.PE\n" for body in lengths),
    # Place aliases retain geometry. Corners and offsets are fresh points.
    """.PS
A: B: box wid 2 ht 1
C: (A)
D: last box
E: A.n
F: B+(1,0)
print C.wid
print D.e
print E.wid
print F.ht
print B.n.wid
line from C.w to D.s
.PE
""",
    '.PS\nA: circle rad 1\nB: A\nprint B.rad\n.PE\n',
    '.PS\nA: B: line up 1 then right 2\nL: last line\nprint L.end\nprint A.start\n.PE\n',
    '.PS\nZ: [A: B: [C: box wid 2 ht 1]] at 3,3\nT: Z.A\nprint T.C\n.PE\n',
    '.PS\nZ: [A: box wid 2 ht 1] at 3,3\nB: Z.A\nline from B.e to B.n\n.PE\n',
    '.PS\nZ: [A: B: box wid 2 ht 1] with .A.n at 3,3\nprint Z.B.n\n.PE\n',
    '.PS\nA: (1,2)\nZ: [box wid 2 ht 1] with A at 3,3\nprint Z\n.PE\n',
    '.PS\nZ: [box wid 2 ht 1] with (0,0) at 3,3\nprint Z\n.PE\n',
    '.PS\nZ: [box wid 2 ht 1] from 3,3\nprint Z\n.PE\n',
    '.PS\nZ: [circle rad .25] with 1,1 at 3,3\nprint Z\n.PE\n',
    '.PS\nZ: box with (1,1) at 3,3\nprint Z\n.PE\n',
    # The generators remember sizes and displacements even across .PS
    # boundaries. The three stroke kinds share the last segment only.
    """.PS
line right 1 then up .75
arrow same
print Here
.PE
.PS
line same
print Here
.PE
""",
    """.PS
spline right 1 then up .75
line same
print Here
.PE
""",
    """.PS
box wid 2 ht 1
circle wid 1
ellipse rad .75 ht .5
.PE
.PS
box same
circle same
ellipse same
print Here
.PE
""",
    '.PS\nlinewid=2\nup\nline same\nprint Here\n.PE\n',
    '.PS\nline right 1 then\nprint Here\n.PE\n',
    '.PS\nmove same\nprint Here\n.PE\n',
    '.PS\nmove right 2 then by 1,2\nmove same\nprint Here\n.PE\n',
    '.PS\nmove up 1\nline right 1\n.PE\n.PS\nline same\nmove same\nprint Here\n.PE\n',
    '.PS\nellipse diam 1.5 ht .5\nprint Here\n.PE\n',
    '.PS\nboxwid=2\nbox same\nprint Here\n.PE\n',
    '.PS\narc rad 1\narc same\nprint Here\n.PE\n',
    """.PS
A: box wid 2 ht 1 at 4,5
B: box at 2,1
line from A-B-(1,1) to (A.wid/4)<A,B>
line from A.wid,A.ht to (A.x/8) between A and B
.PE
""",
    # Position offsets associate left, and both interpolation forms
    # accept fractions built from scalar place components.
    """.PS
A: (10,11)
B: (2,3)
C: (1,1)
print A-B-C
print A-B+C
print A-(2,3)-(1,1)
print A-(B.x,C.y)+B
print (1/2)<A,B>
print (1/2) between A and B
print A.x/20 between B and C
print (A.x/20)<B,C>
print A.wid,B.ht
print ((A.x+B.x)/2),0
print max(1,2),min(3,4)
i=0
print (i=i+1,2)
print ((i=i+1),3)
print i
.PE
""",
    'before\n.PS <outer trailing fields\nafter\n',
    '.PS\nprint pid\n.PE\n',
    '.PS\ncopy "missing"\n.PE\n',
    '.lf 78 book\n.PS\nprint 1\ninclude "missing"\nprint 2\n.PE\n',
    '.PS\ncopy "missing"; print "after"\n.PE\n',
    '.PS\ncopy "missing" thru {print $1}\n.PE\n',
    '.PS\ncopy "missing" thru @print $1@\n.PE\n',
    '.PS\nprint 1\n  copy "good"\nprint 3\n.PE\n',
    '.PS\nprint 3; copy "good"; print 1\n.PE\n',
    '.PS\ncopy "good"\ncopy "missing"\n.PE\n',
    '.PS\ncopy "nested"\n.PE\n',
    '.PS\ncopy "nested_eof"\n.PE\n',
    '.PS\ncopy "good"\n',
    '.PS\n',
    '.PS\nbox',
    '.PS\nbox\n',
    '.PS\nbox\n.PE',
    '.PS\nprint 2\n.PE\n.PS\nprint 3\n',
]


def run(command, source, *args):
    with subprocess.Popen([*command, *args], cwd=tmp, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, text=True) as proc:
        try:
            out, err = proc.communicate(source, timeout=5)
        except subprocess.TimeoutExpired:
            proc.kill()
            raise
    err = err.replace(f"{command[-1]}:", "pic:").replace(f"/{proc.pid}/", "/PID/")
    if source == '.PS\nprint pid\n.PE\n':
        assert f"{proc.pid:g}\n" in out, out
        out = out.replace(f"{proc.pid:g}\n", "PID\n", 1)
    return proc.returncode, out, err


with tempfile.TemporaryDirectory() as tmp:
    Path(tmp, "outer").write_text("before outer\n.PS <inner\nafter outer\n")
    Path(tmp, "inner").write_text("before inner\n.PS\nprint 10\n.PE\nafter inner\n")
    Path(tmp, "warn").write_text("ellipse ht 0\nbox\nprint 8\n")
    Path(tmp, "warn_eof").write_text("circle rad 0\n")
    Path(tmp, "good").write_text("print 4\n")
    Path(tmp, "bad").write_text('print 5\ncopy "missing"\nprint 6\n')
    Path(tmp, "nested").write_text('copy "bad"\nprint 7\n')
    Path(tmp, "bad_eof").write_text('copy "missing"\n')
    Path(tmp, "nested_eof").write_text('print 2\ncopy "bad_eof"\n')
    # Assignment is an expression even in a high-precedence operand.
    # The complete RHS is evaluated, including comparisons and side effects.
    for expr in ("1+x=2*3", "2*x=3+4", "3^x=2+1", "2==x=2", "-x=2+3",
                 "0||x=2+3", "0&&x=5", "1||x=7", "2+x=3<4", "1+x=y=3",
                 "1+x=2&&0", "1+(x=2)*3", "1+x=2,4", "x=1<3,4",
                 "(1<2)<3", "1<(2<3)", "1<2&&3<4", "1<2||3<4"):
        documents.append(f".PS\nx=9\ny=8\nprint {expr}\nprint x\nprint y\n.PE\n")
    # A second, unparenthesized comparison is a syntax error at that token.
    for op in ("<", ">", "<=", ">=", "==", "!="):
        documents.append(f".PS\nprint 1<2{op}3\nprint 7\n.PE\n")
    documents.append(".PS\nprint 1+scale=2\nprint boxwid\nbox\n.PE\n")
    # Forward block searches visit children in opening order. Reverse
    # searches and all shape searches jump across completed blocks.
    for query in ("first []", "2nd []", "3rd []", "last []", "2nd last []",
                  "last last []", "2nd [].wid", "2nd [].P", "2nd [].k",
                  "first box", "last box"):
        documents.append(f".PS\nA: [B: [k=7; P: box wid 2]; circle] at 3,4\n"
                         f"C: [box] at 8,9\nbox at 5,5\nprint {query}\n.PE\n")
    documents.append(".PS\n[[[box wid 2]; circle]; box]; [box]\n"
                     "print first []\nprint 2nd []\nprint 3rd []\nprint 4th []\n.PE\n")
    for query in ("last move", "first move", "last move.wid", "last text",
                  "last block", "last [ ]"):
        documents.append(f".PS\nmove 1\n[box]\nprint {query}\nprint 7\n.PE\n")
    # A block may contain statements without anything extending its
    # bounds. Both its dimensions and the origin of named points differ
    # between the TeX and troff implementations.
    for block in ("[ ]", "[a=1]", "[print 12]", "[if 0 then {box}]", "[[a=1]]",
                  "[a=1] wid 2", "[a=1] at 2,3", "[move right 2]"):
        documents.append(f".PS\nA: {block}\nprint A.wid\nprint A.ht\nprint A.x\nprint Here\n.PE\n")
    documents.append(".PS\nA: [P: (2,3)]\nprint A.P\nprint A.wid\nprint A.ht\n.PE\n")
    for statement in ("[]", "A: []", "[]; print 6", "box; []", "[ ]\nprint last [].wid"):
        documents.append(f".PS\n{statement}\nprint 1\n.PE\n")
    # Branch definitions affect only the selected arm and subsequent
    # statements. Each loop iteration sees the previous definitions.
    Path(tmp, "warncircle").write_text("if 1 then {circle rad 0}\nprint 2\nprint 3\n")
    Path(tmp, "warnif").write_text("if 1 then {print 1/0}\nprint 2\nprint 3\n")
    Path(tmp, "warnelse").write_text("if 1 then {print 1/0} else {print 4}\nprint 2\nprint 3\n")
    Path(tmp, "warnfor").write_text("for i=1 to 2 do {print 1/0}\nprint 2\nprint 3\n")
    Path(tmp, "nestedif").write_text('if 0 then {copy "missing"} else {define mark {print 5}}\nmark\n')
    Path(tmp, "nestedcopy").write_text('copy "nestedif"\nmark\n')
    Path(tmp, "rows").write_text("0\n1\n0\n")
    Path(tmp, "branchcopy").write_text("define mark {print 4}\nmark\n")
    for case in (
        'copy "warncircle"',
        'copy "warnif"',
        'copy "warnelse"',
        'copy "warnfor"',
        'copy "nestedif"\nmark',
        'copy "nestedcopy"\nmark',
        'if 1 then {copy "nestedif"}\nmark',
        'copy "rows" thru {if $1 then {define mark {print 4}} else {define mark {print 2}}\nmark}\nmark',
        'copy thru {if $1 then {print 1} else {copy "missing"}} until "END"\n1\n1\nEND',
        'if 1 then {print 1/0}',
        'if 1 then {print 1/0} else {print 6}',
        'if 0 then {print 6} else {print 1/0}',
        'for i=1 to 2 do {print 1/0}',
        'if 1 then {if 1 then {print 1/0}}',
        'define bad {print 1/0}\nif 1 then {bad}',
        'if 1 then {circle rad 0}',
        'if 1 then {print 1/0}; print 6',
        'define mark {print 1}\nif 0 then {define mark {print 2}}\nmark',
        'define mark {print 1}\nif 1 then {define mark {print 2}} else {define mark {print 3}}\nmark',
        'if 0 then {copy "missing"}\nprint 2',
        'if 1 then {copy "branchcopy"}\nmark',
        'define mark {print 1}\nif 0 then {copy "branchcopy"}\nmark',
        'if 1 then {copy "missing"}\nprint 2',
        'if 1 then {define mark {print 2}\nmark}\nmark',
        'for i=1 to 2 do {if i==1 then {define mark {print 1}} else {define mark {print 2}}\nmark}\nmark',
        'define pick {if $1 then {define mark {print 1}} else {define mark {print 2}}\nmark}\npick(1)\nmark',
        'define mark {print 2}\nif 0 then {undef mark}\nmark',
        'define mark {print 2}\nfor i=3 to 2 do {define mark {print 4}}\nmark',
        'define mark {print 1}\n[box; if 1 then {define mark {print 2}}\nmark]\nmark',
        'define mark {print 1}\n[box; if 0 then {define mark {print 2}}\nmark]\nmark',
        'if 1 then {copy "branchcopy"} else {copy "missing"}\nmark',
        'if 1 then {copy "missing"} else {print 4}',
        'if 0 then {print 4} else {copy "missing"}',
        'if 0 then {copy "missing"}\ncopy "missing"',
        'if 0 then {copy "missing"}\nprint 1/0',
        'if 1 then {define foo {print 3}}\nprint 1/0',
        'for i=1 to 2 do {copy "branchcopy"}\nmark',
        'if 1 then {copy "branchcopy"}\ncopy "branchcopy"\nmark',
        'define mark {print 1}\nif 1 then {define mark {print 2}}\n.PE\n.PS\nmark',
        'if 0 then {copy "missing"}\nbox',
        'define foo {if 1 then {define mark {print 4}}\nmark}\nfoo\nmark',
        'if 0 then {copy "missing"} else {copy "branchcopy"}\nmark',
        'if 1 then {if 0 then {copy "missing"} else {define mark {print 1}}}\nmark',
        'define mark {print 1}\nif 0 then {define mark {print 2}}; mark',
    ):
        documents.append(f"before\n.PS\n{case}\nprint 7\n.PE\nafter\n")
    # The first diagnostic consumes a physical line. A copied file then
    # resumes after the corresponding template row, even if it was blank.
    for i, data in enumerate(("0\n2\n3\n4\n", "0\n\n3\n", "0\n2\n", "0\n", "2\n0\n", "1\n\n0\n",
                              "0\n2\nEND\nprint 8\n", "0\nEND\nprint 8\n",
                              "0\nEND\n3\nEND\nprint 8\n", "0\nEND\n3\n4\n")):
        Path(tmp, f"rows{i}").write_text(data)
        for template in ("print 1/$1", "print $1/0", "circle rad $1", "print 1/$1;print 42"):
            documents.append(f'before\n.PS\ncopy "rows{i}" thru {{{template}}} until "END"\nprint 4\n.PE\nafter\n')
    for i, case in enumerate((
        "print 1/0 + 7", "print 1/0; print 10", "define val {0}\nprint 3/val + 7",
        "print 1/0\nprint 8\nprint 3/0\nprint 6",
        'define bad {print $1/0}\ncopy thru bad until "END"\n4\nEND',
        'copy thru {print $1/0} until "END"\n1\n2\n3\nEND',
        'copy thru {circle rad $1} until "END"\n0\n2\n3\nEND',
        'copy thru {print $1} until "END"\n1/0\n2\n3\nEND',
    )):
        Path(tmp, f"recover{i}").write_text(f"print 1\n{case}\nprint 8\nprint 7\n")
        documents.append(f'before\n.PS\ncopy "recover{i}"\nprint 4\n.PE\nafter\n')
    # eprint consumes one physical line while the remaining macro text
    # stays on the input stack. A bare name has read one byte ahead.
    for i, (pending, call, following) in enumerate((
        ("print 9;", "bad", "print 8"),
        ("print 9; print 10;", "bad(5); print 3", "print 8"),
        ("print 9; print 10", "bad", "print 8"),
        ("print 9; print 10", "bad(5)", "print 8"),
        ('print "yes"', "bad", "print 8"),
        ("print Here", "bad", "print 8"),
        ("x=2", "bad", "print 8"),
        ("print 9;", "bad", "hello(3); hello"),
        ("print 9; print 10;", "bad; hello", "print 8"),
        ("print 9", "bad(5)", "+ 5"),
        ("print 9", "bad(5)", "50"),
    )):
        Path(tmp, f"pending{i}").write_text(
            f"define hello {{print 12345}}\nprint 1\ndefine bad {{print 1/0;{pending}}}\n"
            f"{call}\n{following}\nprint 7\n")
        documents.append(f'before\n.PS\ncopy "pending{i}"\nprint 4\n.PE\nafter\n')
    for name in ("pic", "svgpic", "tpic"):
        # Only tpic bounds the result of sprintgen with snprintf.
        extra = ['.PS\nprint sprintf("%1000g",2)\n.PE\n'] if name == "tpic" else [
            ".PS\nbox noedge\n.PE\n", ".PS\ncircle noedge fill .3\n.PE\n",
            ".PS\nA: circle rad .25\nline right 1 chop A\n.PE\n",
        ]
        for source in [*documents, *extra, None]:
            args = ("missing",) if source is None else ()
            expected = run((reference / name,), source, *args)
            for command in ((nine, name), (nine.with_name(name),)):
                actual = run(command, source, *args)
                assert actual == expected, (command, source, expected, actual)
        # The C parser prints a warning then dereferences a null place.
        # Verify the warning and safe document recovery in the port.
        for body, message in (
            ("print Missing", "no such place as Missing"),
            ("box at last circle", "there is no 1th last"),
            ("print 2nd box", "there is no 2th "),
            ("A: [box]\nprint A.X", "there is no .X in that []"),
        ):
            for command in ((nine, name), (nine.with_name(name),)):
                status, output, diagnostic = run(command, f".PS\n{body}\n.PE\nafter\n")
                assert status == 1 and output.endswith("after\n"), (body, status, output)
                assert diagnostic.startswith(f"pic: {message} near "), (body, diagnostic)
        # The C implementation dereferences a failed fopen while reporting
        # this diagnostic. Exercise the bounded failure only in the port.
        for command in ((nine, name), (nine.with_name(name),)):
            status, _, diagnostic = run(command, ".PS <missing\n")
            assert status == 1 and diagnostic.startswith("pic: can't open missing"), diagnostic
