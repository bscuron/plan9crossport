"""Compare shell wrappers with their native commands on temporary files."""
import os
from pathlib import Path
import subprocess as sp
import sys
import tempfile

ref = Path(os.environ["PLAN9"]).resolve() / "bin"
port = Path(sys.argv[1] if len(sys.argv) > 1 else "zig-out/bin").resolve()
env = dict(os.environ, PLAN9=str(ref.parent), PATH=str(ref) + os.pathsep + os.environ["PATH"])


def compare(cmd, *args, data=b"", normalize_program=False):
    def run(argv):
        p = sp.run([*argv, *args], cwd=root, env=env, input=data, capture_output=True, timeout=10)
        err = p.stderr
        if normalize_program:
            err = err.replace(os.fsencode(argv[0]) + b": ", os.fsencode(cmd) + b": ", 1)
        return p.returncode, p.stdout, err
    expected = run([ref / cmd])
    for invocation in [[port / cmd], [port / "9", cmd]]:
        got = run(invocation)
        assert got == expected, (invocation, args, expected, got)
    return expected[1]


with tempfile.TemporaryDirectory() as home:
    root = Path(home)
    compare("g")
    compare("g", "-c", "hello")
    compare("g", "-L", "hello")
    for name in ["hello.c", "hello.go", "hello.ta.h", "hello.tab.c", ".hello.c", "hello.txt"]:
        (root / name).write_text("hello\n-world\n")
    compare("g", "hello")
    compare("g", "--", "-world")
    compare("g", "-c", "hello")
    compare("g", "-hci", "Hello")
    compare("g", "-L", "missing")
    compare("g", "-cl", "hello", "hello.c")
    compare("g", "-e", "hello", "hello.c")
    compare("g", "hello", "hello.txt", "hello.tab.c")
    for name in ["file name", "café"]:
        (root / name).write_text("hello\n-world\n")
    compare("lc")
    compare("lc", "-a")
    compare("lc", "-r", "hello.c", "hello.go")
    compare("lc", "nosuch")
    compare("nobs", data=b"A\x08A\n_\x08B\x08B\n")
    compare("nobs", data="é\x08e\n".encode())
    compare("nobs", data=b"z\x08x")

def terminal(cmd, *args, cols=22, pixels=(0, 0)):
    import fcntl
    import struct
    import errno
    import pty
    import termios

    def run(argv):
        pid, fd = pty.fork()
        if pid == 0:
            os.chdir(root)
            fcntl.ioctl(1, termios.TIOCSWINSZ, struct.pack("HHHH", 25, cols, *pixels))
            os.execve(argv[0], [*argv, *args], env)
        output = bytearray()
        try:
            while chunk := os.read(fd, 4096):
                output.extend(chunk)
        except OSError as ex:
            if ex.errno != errno.EIO:
                raise
        finally:
            os.close(fd)
        _, status = os.waitpid(pid, 0)
        return os.waitstatus_to_exitcode(status), bytes(output)

    expected = run([ref / cmd])
    for invocation in [[port / cmd], [port / "9", cmd]]:
        got = run(invocation)
        assert got == expected, (invocation, args, expected, got)


with tempfile.TemporaryDirectory() as home:
    root = Path(home)
    env["sysname"] = "example"
    env.pop("winid", None)
    terminal("label", "hello", "world")
    terminal("label", "α\nsecond")
    terminal("awd")
    terminal("awd", "custom")
    terminal("awd", "-invalid")
    (root / "words").write_text("one\ntwo\nthree\nfour\nfive\nsix\n")
    for name in ["one", "two", "three", "four", "five", "six"]:
        (root / name).touch()
    terminal("lc")
    terminal("mc", "words")
    terminal("mc", "-8", "words")
    terminal("mc", "words", cols=5)
    terminal("mc", "words", cols=80)

    env["termprog"] = "9term"
    env["font"] = str(ref.parent / "font/lucsans/unicode.8.font")
    env["tabstop"] = "4"
    terminal("mc", "words", pixels=(200, 300))
    terminal("mc", "words", pixels=(200, 301))
    env["font"] += "," + str(ref.parent / "font/lucm/latin1.9.font")
    terminal("mc", "words", pixels=(200, 301))
    env["font"] = env["font"].split(",")[0]
    env["tabstop"] = "2"
    terminal("lc", pixels=(140, 300))

# Both mc implementations read a headless Acme server in a private namespace.
with tempfile.TemporaryDirectory() as home:
    import time
    root = Path(home)
    env.update(NAMESPACE=home, winid="1", PLAN9_DISPLAY="off", tabstop="4")
    env.pop("DISPLAY", None)
    words = b"one\ntwo\nthree\nfour\nfive\nsix\n" * 12
    (root / "words").write_bytes(words)
    editor = sp.Popen([port / "acme", "-f", env["font"], "words"], cwd=root,
                      env=env, stdin=sp.DEVNULL)
    try:
        for _ in range(100):
            if (root / "acme").is_socket():
                break
            assert editor.poll() is None, "private Acme exited before serving"
            time.sleep(.05)
        assert (root / "acme").is_socket(), "missing private Acme socket"
        assert b"\t" in compare("mc", data=words)
        compare("mc", "-30", data=words)
    finally:
        editor.terminate()
        editor.wait(timeout=10)

# Run the original rc scripts with a synthetic installation. Only the
# executables, rc startup script and font declarations come from the reference.
with tempfile.TemporaryDirectory() as home:
    root = Path(home)
    (root / "rcmain").symlink_to(ref.parent / "rcmain")
    (root / "bin").symlink_to(ref, target_is_directory=True)
    for path in ["tmac", "troff"]:
        (root / path).symlink_to(ref.parent / path, target_is_directory=True)
    man = root / "man"
    man.mkdir()
    (man / "fonts").symlink_to(ref.parent / "man" / "fonts")
    for section in ("1", "2", "3p", "10"):
        d = man / ("man" + section)
        d.mkdir()
        (d / "INDEX").write_text(f"item item.{section}\nwrong lost.{section}\n")
        for page in [f"item.{section}", f"local.{section}", "alternate.5x"]:
            (d / page).write_text("test\n")
    env.update(PLAN9=home, PATH=str(root / "bin") + os.pathsep + os.environ["PATH"])
    for opt in [(), ("-j",), ("--",), ("-w", "-x")]:
        compare("man", *opt)
    for names in [("item",), ("2", "item"), ("3p", "item"), ("10", "item"),
                  ("local",), ("1", "alternate"), ("wrong",), ("--", "item")]:
        compare("man", "-w", *names)
    compare("lookman", "alpha")
    (man / "lookman.index").write_text(
        f"alpha\t{man}/man1/foo.1\nalpha\t{man}/man3p/custom.3p\n"
        f"alpha\tother/hello.3p\nbeta\t{man}/man1/foo.1\nbeta\tunknown\ntest last\n")
    compare("lookman", "Alpha!")
    compare("lookman", "alpha", "be")
    compare("lookman", "beta")
    compare("lookman", "test")
    (man / "man1" / "demo.1").write_text(
        ".TH DEMO 1\n.EQ\ndelim $$\n.EN\n.SH NAME\ndemo \\- some math\n.PP\n"
        "Inline $x + y$ gives $z$.\n")
    compare("man", "demo")
    compare("eqn", data=b'.EQ\ndelim $$\n.EN\n$font L "$$" )$.\n')
    compare("eqn", data=b".EQ\nfont CW text + font B x\n.EN\n")
    accents = ["x vec", "f hat", "alpha bar", "x sup {y bar}", "y under",
               "x utilde", "x highbar", "x lowbar", "x dotdot", "i dot",
               "x dyad", "x tilde", "x vec = y dyad", "up 25 x back 10 y down 25 z fwd 5 x"]
    compare("eqn", data="".join(f".EQ\n{x}\n.EN\n" for x in accents).encode())
    limits = ["sum from 0 to n x sub i", "lim from {n -> inf} sum from 0 to n x sub i",
              "x from 1", "y to 3", "prod from {i = 1} to n {x + y} bar"]
    compare("eqn", data=("".join(f".EQ\n{x}\n.EN\n" for x in limits)
                         + ".EQ\ndelim $$\n.EN\nInline $x to y$ and $sum from i to j$.\n").encode())
    piles = ["pile {a above b above c}",
             "matrix { lcol { x sub i above y sub 2 } ccol { 1 above 2 } }",
             "rpile 25 {a + b above c}", "cpile {a above b}",
             "x + lpile {x above y above z} + y", "matrix {col {1 above 2} rcol {x above y} }"]
    compare("eqn", data="".join(f".EQ\n{x}\n.EN\n" for x in piles).encode())
    scripts = ["x sub i sup 2", "x sup 2 sub i", "a sup {b sup 2}",
               "x sub 0 sup prime = f(t) bar + g(t) under", "e sup { x sup 2 + y sup 2 }",
               "f sub i sup 2", "x sub i sub j", "x sub i sup j sup k",
               "x sup 2 over y", "sqrt { x sup 2 + y }"]
    compare("eqn", data="".join(f".EQ\n{x}\n.EN\n" for x in scripts).encode())
    integrals = ["int sub 0 sup inf x", "int sub alpha", "int sup n", "fat x + fat y"]
    compare("eqn", data="".join(f".EQ\n{x}\n.EN\n" for x in integrals).encode())
    sizes = ["size +2 x", "size 12 {x sup 2}", "size 14 x sup 2", "size -2 {size 12 y}",
             "size 9 {size 15 x}", "gsize +1", "x sub i sup 2", "gsize 15", "gfont B",
             "x sup 3", "size +2 x", "sqrt { x sup 2 + y }", "sum from i to n x sub i",
             "int sub 0 sup inf x"]
    data = "".join(f".EQ\n{x}\n.EN\n" for x in sizes).encode()
    for flags in [(), ("-p2",), ("-s12",), ("-s15", "-p4"), ("-Tutf", "-m8"), ("-Tcat",), ("-Taps",)]:
        compare("eqn", *flags, data=data)
    compare("eqn", data=b".EQ\ngsize 12\ndelim $$\n.EN\n$x$ plus $y$.\n")
    displays = ["left ( x right )", "left [ x over y right ]", "left { x right }", "left none x right |",
                "left floor x right floor", "left ( x", "left ( x right none",
                "left ( left | a right | + b right )", "left { pile {a above b above c above d} right }",
                "x mark = y", "lineup = 2", "x lineup = z", "x", "lineup", "lineup x",
                "space 3m mark {x over y}", "lineup = 2"]
    data = "".join(f".EQ\n{x}\n.EN\n" for x in displays).encode()
    compare("eqn", data=data)
    compare("eqn", "-Tutf", "-s12", data=data)
    macros = ["ifdef post !x! ifdef utf !y!", "post utf", "tdefine tst !x! ndefine n !y! tst n",
              "define frac /{ $1 } over { $2 }/ frac(a, frac(b,c))",
              'define pair ! $2 + $1 ! pair("x,y",f(a,b))', "ifdef frac !frac(a,b)!",
              "define sq !{ $1 } sup 2! sq(x + 1)", "define last !$10! last(a,b,c,d,e,f,g,h,i,j)",
              'x "abc" roman "r" bold "b" italic "i"', 'gfont B x "abc"']
    data = "".join(f".EQ\n{x}\n.EN\n" for x in macros).encode()
    compare("eqn", data=data)
    compare("eqn", "-Tutf", "-fB", data=data)
    # A bare -d traces the scanner and layout. A separate -dxy still
    # selects inline delimiters, including when debugging is enabled.
    for expressions in (accents, limits, piles, scripts, integrals, sizes, displays, macros):
        compare("eqn", "-d", data="".join(f".EQ\n{x}\n.EN\n" for x in expressions).encode())
    compare("eqn", "-d", "-Tutf", "-s12", data=data)
    compare("eqn", "-d", "-d$$", data=b'inline $x + "test" ~ ^ y$ and $sum to n$.\n')
    compare("eqn", "-d", data=b".EQ\ndefine a /$1 + 2/ define b /a($1)/ b(x)\n.EN\n")
    accents = "vec dyad hat tilde dot dotdot utilde".split()
    operators = "sum union inter prod int".split()
    tuning = [f"ifdef {name}_def !x!" for name in accents + operators]
    tuning += [f"define {name}_def !custom {name}! x {name}" for name in accents]
    tuning += [f"define {name}_def !custom {name}! {name}" for name in operators]
    tuning += ["ifdef Subbase !z! ifdef Supshift !w!",
               "define Subbase !.4! define Supshift !.5! x sub i sup j",
               "tdefine Supshift ! +.12! x sup 2", "define Subbase !-.12! x sub i",
               "x sub i sup n", "int sub i sup n", "sum from i to n", "Subbase Supshift"]
    data = "".join(f".EQ\n{x}\n.EN\n" for x in tuning).encode()
    for flags in [(), ("-s12",), ("-Tutf",), ("-p4",)]:
        compare("eqn", *flags, data=data)
    scripts = ["x sub i", "x sup n", "x sub i sup j", "int sub 1 sup 2",
               "sum sub 2", "x sup {y sub z}", "{x over y} sup 2", "x sup {x over y}"]
    for amount in (".2", ".3", ".65", "0", ".12", "+.1", "-.1", "1.2"):
        data = "".join(f".EQ\ndefine Subbase !{amount}! define Supshift !{amount}! {x}\n.EN\n"
                       for x in scripts).encode()
        compare("eqn", data=data)
    ordering = ["sum define sum_def !ALT! sum define sum_def !NEW! sum",
                "x hat define hat_def !ALT! y hat", "int define int_def !II! int",
                "x sub i define Subbase !.5! y sub j", "x sub i + define Subbase !.5! y sub j",
                "x sup j + define Supshift !+.1! y sup 2 + define Supshift !-.2! z sup 2",
                "x gfont B y gfont I z", "x gfont B {y + gfont I z} q",
                "x gsize 14 y sub i gsize 10 z sup j", "x sup 2 gsize 14 y sup 2"]
    for expression in ordering:
        compare("eqn", data=f".EQ\n{expression}\n.EN\n".encode())
    (root / "eqdefs").write_text(".EQ\ndefine frac /{ $1 } over { $2 }/\n.EN\n")
    (root / "eq defs").write_text("define fun !y!\n")
    (root / "nested.eq").write_text('include eqdefs\ninclude "eq defs"\n')
    (root / "term.eq").write_text("x sub i\n")
    (root / "size.eq").write_text("gsize 14\nx\n")
    (root / "expressions.eq").write_text(
        '.EQ\ninclude nested.eq\nfrac(fun,b)\n.EN\n.EQ\nfrac(c,d)\n.EN\n')
    compare("eqn", "expressions.eq")
    compare("eqn", "-d", "expressions.eq")
    for expression in ('include "eqdefs" frac(a,b)', 'include term.eq', 'a + include term.eq',
                       'include term.eq + y', 'include size.eq', 'define F !include "term.eq"! F'):
        compare("eqn", data=f".EQ\n{expression}\n.EN\n".encode())
    # getstr can cross file boundaries without encountering whitespace.
    (root / "middle.eq").write_text("include fragment.eq\nph")
    for fragment, expression in (
        ("x sub i", 'include "fragment.eq" sup 2'),
        ("x", 'a + include "fragment.eq"^z'),
        ("abc", "include fragment.eq\nxyz"),
        ("sq", "include fragment.eq\nrt x"),
        ("al", "include middle.eq\na"),
        ("alpha", 'include "fragment.eq"\ninclude "fragment.eq"'),
        ('"a b', 'include fragment.eq\nc d"'),
        ('"a\\', 'include fragment.eq\n"word"'),
        ("frac", "include eqdefs\ninclude fragment.eq\n(a,b)"),
        ("fra", "include eqdefs\ninclude fragment.eq\nc(a,b)"),
        ("frac(a, ", "include eqdefs\ninclude fragment.eq\nb)"),
        ("define xy /z/\nxy", 'include "fragment.eq"'),
    ):
        (root / "fragment.eq").write_text(fragment)
        compare("eqn", data=f".EQ\n{expression}\n.EN\n".encode())
    (root / "fragment.eq").write_text("x sub i")
    for fragment, continuation in (
        ("define ", "fun /abc/ fun"), ("define fu", "n /abc/ fun"),
        ("define fun ", "/abc/ fun"), ("define fun /ab", "c/ fun"),
        ("ifdef post !x +", "y! z"), ("gsize 1", "4 x"), ("gfont ", "B x"),
        ("space 1", "2 x"), ("include ter", "m.eq"), ('include "ter', 'm.eq"'),
    ):
        (root / "fragment.eq").write_text(fragment)
        compare("eqn", data=f".EQ\ninclude fragment.eq\n{continuation}\n.EN\n".encode())
    (root / "fragment.eq").write_text('include "ter')
    compare("eqn", "-d", data=b'.EQ\ninclude fragment.eq\nm.eq"\n.EN\n')
    (root / "fragment.eq").write_text("delim $")
    compare("eqn", data=b".EQ\ninclude fragment.eq\n$\n.EN\n$x$\n")
    (root / "fragment.eq").write_text("abc")
    for expression in (b"include fragment.eq\n.EN\nnext\n.EN\nafter",
                       b"include fragment.eq\n.EN", b"include fragment.eq\n.EN tag",
                       b"x .EN tag\nafter", b"x\n.END\ny\n.EN"):
        compare("eqn", data=b".EQ\n" + expression + b"\n", normalize_program=True)
    compare("eqn", "-d$$", data=b'here $include "fragment.eq"$.\n')
    compare("eqn", "-d$$", data=b'here $include "eqdefs" frac(A,B)$.\n')
    compare("eqn", data=b".lf 42 example\n.EQ\ninclude term.eq\n.EN\n")
    compare("eqn", "-d$$", data=b"left $x +\ny$ and $z$\nnext\n")
    compare("eqn", "-d[]", data=b".lf\t42\tchapter extra\n[a\n+\nb\n= c] and [d]\n")
    compare("eqn", "-d$$", data=b".lf8\n$x +\ninclude term.eq\n$.\n")
    compare("eqn", "-s12", "-d$$", data=b"$x\n+\ny$ then $z\nover 3$.\n")
    compare("eqn", "-d$$", data=b"one $x$ at EOF")
    compare("eqn", data=b"complete\nunfinished")
    compare("eqn", "-", data=b"stdin\n", normalize_program=True)
    compare("eqn", "-d$$", data=b'word $"A\\"$B"\t+\n\tx$.\n')
    compare("eqn", "-Q", data=b".EQ\nx\n.EN\n", normalize_program=True)
    previous = env.get("TYPESETTER")
    env["TYPESETTER"] = "cat"
    data = b".EQ\nifdef cat !sqrt x! ifdef post !y!\n.EN\n"
    compare("eqn", data=data)
    compare("eqn", "-Tpost", data=data)
    if previous is None:
        del env["TYPESETTER"]
    else:
        env["TYPESETTER"] = previous
    # Fatal diagnostics include the lexer lookahead and preserve troff
    # requests that were emitted before the failing token.
    for expression in (
        "delim", "delim x", "delim x y", "delim +\t z", "delim \x01b",
        "x sub i + delim", "delim " + "x" * 1000, "include", 'include ""',
        'include "missing name', "define f /abc", "ifdef f /xy", "define",
        "define f", "x + define f /" + "abc" * 10, "define f /$1/\nf(1,2",
        "gfont " + "x" * 20, "gsize " + "9" * 30, "define f /" + "x" * 1000 + "/",
        "x" * 1000, '"' + "x" * 1000 + '"', "x" * 998, "|" * 60,
        "bold " * 10 + "x", "bold " * 9 + "bold\nx", "a + " + "font B " * 10 + "x",
    ):
        compare("eqn", data=f".EQ\n{expression}\n.EN\n".encode(), normalize_program=True)
    compare("eqn", data=b".EQ\ndelim $$extra\n.EN\n$x$\n.EQ\ndelim of\n.EN\n$x$\n")
    compare("eqn", data=(".EQ\n" + "bold " * 9 + "x\n.EN\n").encode())
    compare("eqn", "absent.eq", normalize_program=True)
    for expression in ('include absent.eq', 'include "missing name"', 'x include absent.eq y'):
        compare("eqn", data=f".EQ\n{expression}\n.EN\n".encode(), normalize_program=True)
    (root / "middle.eq").write_text("define term !x!\ninclude bad.eq\n")
    for body in ("include absent.eq\n", 'include "absent.eq"\n', "x + include absent.eq y\n",
                 "include absent.eq\nnext"):
        (root / "bad.eq").write_text(body)
        for parent in ("include middle.eq", 'include "bad.eq"'):
            compare("eqn", data=f"preface\n.EQ\n{parent}\n.EN\n".encode(), normalize_program=True)
    # Error context after a macro comes from lexer pushback followed
    # by the physical file, skipping unused replacement text.
    (root / "bad.eq").write_text('define bad !include "absent"!\nbad + y\n')
    (root / "baddefs.eq").write_text('define bad !include "absent"!\n')
    for expression in (
        'define bad !include "absent"!\nbad', 'define bad !include "absent" + b!\nbad xyz',
        'define bad !include absent!\n{bad} next', 'define bad !include "$1"!\nbad(absent)',
        'define bad !include $1!\nbad(absent)\nnext', 'define bad !delim x!\nbad',
        'define bad !delim $1!\nbad(x)', 'define bad !delim $1 !\nbad(x) abc',
        'define bad !include "$1"! define call !bad($1)!\ncall(absent) + y',
        'define bad !include "absent"! define nest !bad!\nnest(1)',
        'define bad !include "absent"! define nest !bad!\nifdef post !nest!',
        'define bad !include "absent"! define nest !x + bad + y!\nnest',
        'define bad !delim $1! define pass !bad($1) z! pass(x)',
        'define bad !gfont abcdefghijklmnopqrstuvwxyz!\nbad z',
        'ifdef post !include "absent"! xyz', 'ifdef post !delim x! xyz',
        'include bad.eq', 'include baddefs.eq\nbad z', 'define inc !include "bad.eq"!\ninc end',
    ):
        compare("eqn", data=f".EQ\n{expression}\n.EN\n".encode(), normalize_program=True)
    for expression in ('define bad !include "absent"! bad + y',
                       'define bad !include "$1"! bad(absent)', 'define bad !delim x! bad + y'):
        compare("eqn", "-d$$", data=b"before $" + expression.encode() + b"$ after\n",
                normalize_program=True)
    # Parser diagnostics follow the expanded word and its lookahead.
    deep = "bold " * 10 + "x"
    wide = "|" * 64
    (root / "bad.eq").write_text(deep + "\n")
    (root / "expr.eq").write_text(f"define bad !{deep}!\nbad + z\n")
    (root / "outer.eq").write_text("include expr.eq\n")
    (root / "long.eq").write_text(wide + "\n")
    for expression in (
        f"define bad !{deep}!\nx + bad + y", f"define bad !{deep}!\nbad(x) + y",
        f"define bad !{deep}! define nest !bad($1)!\nnest(x)",
        "define b !bold! " + "b " * 10 + "x",
        "define b !bold! " + "b " * 9 + "font B z",
        f"ifdef post !{deep}! y", "include bad.eq", "include outer.eq", "include long.eq",
        f"define bad !{wide}!\nbad", f"define bad !$1!\nbad({wide}) + y",
        f"define bad !{deep}!\nbad + include absent",
        f"define bad !{wide}!\nbad + delim x",
        "define bad !x over! bad", "define bad !$1 sub! bad(x)", "sqrt", "{ x",
    ):
        compare("eqn", data=f".EQ\n{expression}\n.EN\n".encode(), normalize_program=True)
    compare("eqn", data=b".EQ\ndefine bad !x sub! bad\n.EN\ncontext\nfollowing\n",
            normalize_program=True)
    # getstr treats EOF as data once a word has started. At a word
    # boundary it is a warning and eqn inserts a safety .EN instead.
    (root / "partial.eq").write_text("abc")
    for expression in (
        b".EN", b"x\n.EN", b"x .EN", b"x sub\n.EN", b"x\n.EN\\", b"x\n.EN\r\n",
        b"include partial.eq\n.EN", b"define a /x/\na\n.EN",
        b"x", b"x + y", b"x sub\n", b"{ x\n", b"sqrt\n",
        b"gsize 12", b"gfont B", b"space 4m", b"define a", b"define a ",
        b"include absent", b"delim $$", b"define ", b"include ", b"delim ",
        b"gsize ", b"gfont ", b"x + space ", b'"abc', b'"a\\"b',
        b'x + "abc\n.EN\nfollowing\n', b'"abc\ncontext\nfollowing\n', b'"abc\n',
        b"x sub\n.EN tag\nfollowing\n",
        b"x\n.EN\n.EQ\nx sub\n", b"x over y\n.EN\n.EQ\nsqrt\n.EN\n",
        b"x\n.EN\n.EQ\n.EN\n.EQ\nx sub\n",
    ):
        compare("eqn", data=b".EQ\n" + expression, normalize_program=True)
    # At the field limit the failure belongs to the included file.
    # One byte earlier, getstr or cstr resumes in the parent.
    for keyword, limit in (
        ("define ", 1000), ("define x /", 1000), ("ifdef ", 100),
        ("space ", 1000), ("delim ", 1000), ("gfont ", 20), ("gsize ", 20),
    ):
        for size in (limit - 1, limit, limit + 1):
            (root / "part.eq").write_text(keyword + "a" * size)
            compare("eqn", data=b".EQ\ninclude part.eq\nbcdef/ trailing\n.EN\n",
                    normalize_program=True)
    for fragment, rest in (
        ("define f /ab\nc", "d" * 1000 + "/ tail\n.EN\n"),
        ("define f /", "a" * 999 + "/ x\n.EN\n"),
        ("define f ", " " * 2300 + "/x/ f\n.EN\n"),
        ("define f /ab", "cd\n.EN\n"), ("define f /ab", "cd"), ("gfont 1", "2"),
        ("delim ", "x\n.EN\n"), ("include abc", "def\n.EN\n"),
        ('include "abc', 'def" + x\n.EN\n'),
        ('include "' + "a" * 90, "a" * 9 + '" tail\n.EN\n'),
        ("ndefine f /" + "a" * 999, "btail/ x\n.EN\n"),
        ("ifdef foo /" + "a" * 999, "btail/ x\n.EN\n"),
        ("ifdef post /" + "a" * 999, "btail/ x\n.EN\n"),
    ):
        (root / "part.eq").write_text(fragment)
        compare("eqn", data=b".EQ\ninclude part.eq\n" + rest.encode(), normalize_program=True)
    (root / "part.eq").write_text("define f /" + "a" * 997)
    (root / "middle.eq").write_text("include part.eq\nbc")
    compare("eqn", data=b".EQ\ninclude middle.eq\nde/ x\n.EN\n", normalize_program=True)
    tables = [
        ("c s l, l l l", "header\tend\na\tb\tc"),
        ("c s s, l n l", "wide heading\nb\t2.3\tc"),
        ("expand; c s s, l n l", "large header\nx\t55\ty"),
        ("c s s", "header"),
        ("l l c, l c s", "a\tb\tc\nd\tsecond"),
        ("r s s r, l c s l", "first\tnext\nx\tsecond\tz"),
        ("le ne cw(9)", "a\t3.5\txyz\nlonger\t3\tzz"),
        ("lw10 c rwe", "a\tb\tc"),
        ("n s, l l", "header\na\tb"),
    ]
    for spec, rows in tables:
        compare("tbl", data=f".TS\n{spec}.\n{rows}\n.TE\n".encode())
    blocks = [
        ("l l", "X\tT{\nA bit of text\nmore words\nT}\na\tb"),
        ("cbw(12) r", "T{\none\nT}\tT{\ntwo\nT}"),
        ("c s l, l l l", "T{\nheader\nT}\tpost\na\tb\tc"),
        ("box; l l", "a\tb\nT{\ntest\nT}\tc"),
        ("l r", "a\tT{\nfirst\nT}\nb\tT{\nsecond\nT}"),
        ("tab(:); l c r", "a:T{\nfoo\nT}:z"),
    ]
    compare("tbl", data="".join(f".TS\n{spec}.\n{rows}\n.TE\n" for spec, rows in blocks).encode())
    vertical = [
        ("l l, ^ l, l l", "A\tB\n\tC\nD\tE"),
        ("r l", "A\tB\n\\^\tC\n\\^\tD"),
        ("l l l, ^ ^ l", "a\tb\tc\n\t\td"),
        ("lb l, ^t l", "A\tB\n\tC"),
        ("n l, ^ l, n l", "3.5\tB\n\tC\n10.5\tD"),
        ("l l, ^ l", "T{\nA\nT}\tB\n\tC"),
        ("l r, l ^", "A\tB\nC\nD"),
    ]
    compare("tbl", data="".join(f".TS\n{spec}.\n{rows}\n.TE\n" for spec, rows in vertical).encode())
    options = [
        ("cbp12 lv14p+3", "T{\none\nT}\tT{\ntwo\nT}\ntext\tword"),
        ("CENTER,TAB(,),LINESIZE(3); lp-2 cf(BI) r", "a,b,c"),
        ("delim($$); l n", "a\t$1.2$\nb\t2.3.4\nc\t3.4$5.5$"),
        ("lfBI rf3", "left\tright"),
        ("doublebox,linesize(2); l c", "A\tB\nC\tD"),
        ("DOUBLEFRAME; l c", "a\tb\nc\td"),
        ("box,linesize(2); l c", "a\tb\n_\nc\td"),
    ]
    compare("tbl", data="".join(f".TS\n{spec}.\n{rows}\n.TE\n" for spec, rows in options).encode())
    rules = [
        ("l c r", "A\t_\tx\n=\tb\t_\nq\t\\R.\t_"),
        ("l l l, _ _ _, l l l", "a\tb\tc\na\tb\tc"),
        ("l l l", "a\tb\tc\n_\t_\tx\nx\t=\t=\n_\t_\t_\n\\_\t\\=\tq"),
        ("l l l, l _ l, l l l", "a\tb\tc\na\t\tc\nx\ty\tz"),
        ("box; l l l", "a\tb\tc\n_\td\t_\n_"),
        ("box; l l", "_\na\tb"),
        ("l l", "a\tb\n.T&\nr r.\nc\td"),
    ]
    compare("tbl", data="".join(f".TS\n{spec}.\n{rows}\n.TE\n" for spec, rows in rules).encode())
    compare("troff2html", data=b"""x T utf
x res 720 1 1
x font 1 R
x font 2 I
x font 3 CW
x X html manhead SAMPLE 1
H720
f2
cA
x X html href page
cB
f1
cC
x X html /href
cD
n120 0
H1044
x X html <H4>
f2
cA
x X html </H4>
cB
f1
n120 0
H720
x X html manref start CP (1)
f2
cc
cp
f1
c(
c1
c)
c,
x X html manref end CP (1)
n120 0
H720
x X html href link
f3
cM
x X html /href
cN
f1
cO
x X html manPP
n120 0
x X html <H4>
x X html </H4>
f2
cA
x X html <P>
cB
n120 0
H720
f1
c`
c`
cA
c'
c'
c,
wc'
f2
c'
n120 0
""")
    compare("troff2html", data=b'x font 1 R\nx font 5 CW\nH1044\nf5\ncA54 54 54 f1\ncB\nC"\nC<-\nn120 0\n')
    compare("troff2html", "-ddd", data=b"x font 1 R\nx font 2 I\nf2\ncA\nf1\nn110 0\n")
    # Device commands share lib9 quoting and numeric-prefix parsing.
    compare("troff2html", "-d", data=b"""x T 'utf'
x res 0x2d0 1 1
x font 1 R
x font 02suffix 'I'
x X html manhead 'TEST PAGE' 1
x X html manhead ignored
x X html href 'reader''s guide'
f2
cA
x X html /href
f1
x X html manref start INVALID (1) extra
cB
n120 0
""")
    compare("troff2html", "-d", data=b"x font 1\nx X html href\nx X html\ncA\n")
    compare("troff2html", data=b"cA\nn120 0cB\nc\ncC\nn120 0\n")
    compare("troff2html", data=b"x T utf", normalize_program=True)
    (root / "first.tr").write_bytes(b"x font 1 R\nx font 2 I\nf2\ncA\n")
    (root / "second.tr").write_bytes(b"f2\ncB\nf1\ncC\n")
    compare("troff2html", "-d", "first.tr", "second.tr")
    for invalid in ["cA cB", "cA\n# comment", "D Ω\nZ", "n120 0cBZ", "cAwΩ", "c'Ż"]:
        compare("troff2html", data=(invalid + "\n").encode())
    compare("troff2html", "-Q")
    compare("troff2html", "-t")
    compare("troff2html", "missing-device-input", normalize_program=True)
    for bad in ["x T post", "x res 360", "x font 11 R", "f12", "s0", "H20000", "n120 10000",
                "10a\n3z", "cΩ\nZ"]:
        compare("troff2html", data=(bad + "\n").encode(), normalize_program=True)
