"""Compare ed's rune limits, recovery, diagnostics and file effects."""
import os
from pathlib import Path
import subprocess
import tempfile

reference = Path(os.environ.get("PLAN9", "../plan9port")).resolve() / "bin/ed"
nine = Path(os.environ.get("NINE", "zig-out/bin/9")).absolute()


def check(script, *args, seekable=False):
    def run(*cmd):
        dest = Path(tmp) / "dest"
        dest.unlink(missing_ok=True)
        with tempfile.TemporaryFile() as f:
            f.write(script)
            f.seek(0)
            source = dict(stdin=f) if seekable else dict(input=script)
            env = os.environ.copy()
            env["PATH"] = str(cmd[0].parent) + os.pathsep + env["PATH"]
            result = subprocess.run([*cmd, *args], cwd=tmp, capture_output=True, env=env,
                                    timeout=10, **source)
        return (result.returncode, result.stdout, result.stderr,
                dest.read_bytes() if dest.exists() else None)

    expected = run(reference)
    for cmd in ((nine, "ed"), (nine.with_name("ed"),)):
        actual = run(*cmd)
        if expected != actual:
            raise AssertionError((cmd, args, len(script), script[:32],
                                  repr(expected)[:128], repr(actual)[:128]))


with tempfile.TemporaryDirectory() as tmp:
    # The shell and editor share stdin. After a child reads one line, ed
    # must see the following command on both pipes and regular files.
    for seekable in (False, True):
        check(b"!read\nword\n=\nQ\n", seekable=seekable)
        check(b"!cat\nremaining input\nQ\n", seekable=seekable)
    check(b"a\nline\n.\ng/line/!read\nfor child\np\nQ\n")
    check(b"!echo hi\0;echo ignored\n!echo next\nQ\n")
    check(b"!echo yes >dest\n!exit 7\n=\nQ\n", "-")
    check(b"first\n.\n!echo child\np\nQ\n", "-o")
    check(b"!echo no-newline")
    check(b"!echo hi >\n=\nQ\n")
    check(b"a\nword\n.\n1!echo rejected\np\nQ\n")
    for n in (499, 500, 501, 502):
        check(b"!echo " + b"a" * n + "界tail\n=\nQ\n".encode())

    src = Path(tmp) / "src"
    for char in (b"a", "界".encode()):
        for n in (4093, 4094, 4095, 4096, 4097):
            line = char * n
            check(b"a\nhead\n" + line + b"\n.\n=\nw dest\nQ\n")
            src.write_bytes(b"head\n" + line + b"\ntail\n")
            check(b"=\nw dest\nQ\n", "src")
            check(b"r src\n=\nQ\n", "-")
            src.write_bytes(line)
            check(b"=\nQ\n", "src")

    long_line = b"x" * 4094
    check(b"a\nhead\n" + long_line + b"\n.\n=\nQ\n", seekable=True)
    check(b"head\n" + long_line + b"\n.\nw\nQ\n", "-o")
    check(b"a\nstart\n.\nc\nfoo\n" + long_line + b"\n.\n=\nQ\n")
    check(b"a\nfoo\0bar\n.\np\nQ\n")
    check(b"a\nunterminated")
    for data in (b"unterminated", b"abc\0def\n", b"bad\x80text\n", b"foo\xe2\x82"):
        src.write_bytes(data)
        check(b",p\nw dest\nQ\n", "src")
    for cmd in (b"r missing", b"w missing/file", b"W missing/file", b"f a b",
                b"f ", b"f " + b"x" * 122, b"f " + b"x" * 123):
        check(cmd + b"\nf\nQ\n")
    check(b"a\nabc\x80X\nfoo\xffbbbbar\n.\n,p\nQ\n")
    check(b"r .\nQ\n")

    for char in (b"x", "界".encode()):
        for n in (4094, 4095, 4096):
            check(b"a\n" + char * 2000 + b"\n" + char * (n - 2000)
                  + b"\n.\n1,2j\n=\nw dest\nQ\n")
            check(b"a\n" + char * (n - 4) + b"\n.\ns/./&&&&&/\nw dest\nQ\n")
        for n in (1023, 1024):
            check(b"a\nx\n.\ns/x/" + char * n + b"/\nw dest\nQ\n")
        for n in (253, 254):
            check(b"a\nx\n.\ng/x/s/x/" + char * (n - 5) + b"/\nw dest\nQ\n")
    for command in (rb"s/a/\0\9/", rb"s/(a)/\1\2/", rb"s/(b)?a/\1/",
                    rb"s/(a)/\1\&\q&/", rb"s/a/\8/", rb"s/a/\//"):
        check(b"a\na\n.\n" + command + b"\np\nQ\n")
    check(b"a\na\n.\n/a/p\n/" + b"a" * 257 + b"/p\n//p\nQ\n")

    # Substitutions advance every mark on the replaced record. Undo
    # restores the old record without moving those marks back.
    src.write_bytes(b"a\nb\naba\n")
    for command in (
        "1ka\n1kb\n1s/a/A/\n'ap\n'bp\n1u\n'ap\n'bp",
        "1s/a/A/\n1ka\n1u\n'ap", "1s/a/A/\n2u\n1up\n1up",
        "1ka\n1s/a/A/\n1m3\n3u\n'ap", "1ka\n1s/a/A/\n1t3\n4u\n1u\n'ap",
        "1ka\n1s/a/A\\\nZ/\n1u\n'ap", "1,3s/a/A/\n1u\n3u",
        "1s/a/A/\n1s/n/N/\n1u", "1s/a/A/\n1s/A/Z/\n1u\n1u",
        "1s/a/A/\nE src\n1u", "2ka\n1kax\n'ap", "1m0\nq", "1,2m0p\nq",
        "g/a/1,3s/a/A/p\n3u", "g/a/1,3m0p", "g/a/,p", "g/a/1,3t0",
        "1;2;3p", "1;2,3p", "1,2;3p", "1;2;3", "1+ 2p", "1 2p",
        "1+/a/p", "3-?b?p", "2- /a/p", "1/a/p", "1?b?p", "1++p",
        "3--p", "3- -1p", "0-1=", "1-2+2p", "1,3ln", "1,3nl",
        "0w dest", "0,2g/a/p", "1,3b-+1",
    ):
        check((command + "\n.=\n,p\nw dest\nQ\n").encode(), "src")

    # Only global scripts and replacement text quote physical newlines.
    # A global command supplies the final newline for append/change input.
    more = b"\\\n"
    for command in (
        b"g/a/a" + more + b"HELLO", b"g/a/c" + more + b"foo" + more + b"bar",
        b"v/b/i" + more + b"hi" + more + b"." + more + b"p",
        b"g/a/s/a/X" + more + b"Y/", b"g/a/s/a/X" + more + b"Y",
        b"g/a/s/a/X/" + more + b"p", b"g/a/s/a/X\\\\\np",
        b"g/a/p" + more, b"g/a/p" + more + b"=", b"p" + more + b"=",
        b"s/a/FOO\\\\\n=", b"s/a/FOO" + more + b"=", b"/a" + more + b"=",
        b"g/a/a" + more + b"x" * 251, b"g/a/a" + more + b"x" * 252,
    ):
        check(b"a\na\nb\na\n.\n" + command + b"\n,n\nw dest\nQ\n")

    for n in (1020, 1021, 1022, 1023):
        check(b"a\na\n.\ns/a/" + b"x" * n + more + b"=/\n=\nQ\n")

    # Numbered substitutions can count an empty match more than once.
    # Later matches see any new beginning of line created by dosub.
    for command in (
        b"s2/^/X/", b"s2/$/X/", b"s3/x*/X/g", b"s3/a*/X/g", b"s2/a/X/g",
        b"s/^a//g", b"s/^a/" + more + b"/g", b"s/a|^b//g", b"s/a|^b/X/g",
        b"s/a|^b/" + more + b"/g", b"s/^(.)/\\1" + more + b"/g",
        b"s/^./_/g", b"s/^//g", b"s2/b*/X/g",
    ):
        check(b"a\naaba\n.\n" + command + b"\n,n\nw dest\nQ\n")
    check("a\n日月星\n.\ns/^(.)/\\1\\\n/g\n,n\nw dest\nQ\n".encode())

    # Plain global deletion uses gdelete. A single removal preserves
    # dot unless it would be past the end. A suffix uses ordinary d.
    src.write_bytes(b"a\nb\nc\nd\n")
    for cmd in ("1p\ng/c/d", "4p\ng/b/d", "2p\ng/a|c/d", "1p\ng/a|d/d",
                "3p\ng/b/dp", "3p\nv/a|b|d/d", "2,3g/./d", "g/no/d",
                "1ka\n3kb\ng/b/d\n'ap\n'bp", "g/./d", "v/no/d"):
        check((cmd + "\n.=\n,p\nw dest\nQ\n").encode(), "src")

    # Searches, global selections and substitutions share libregexp
    # class syntax, fixed parser limits and equal-length capture order.
    for cmd in ("/[a-b-d]/p", "g/[a-b-d]/n", "v/[^-a]/p",
                ",s/[a-b-d]+/X/g", r"1s/(a*)(a*)/[\1][\2]/",
                "g/[" + "x" * 32 + "]/p", "/" + "(" * 20 + "x" + ")" * 20 + "/p"):
        check((cmd + "\n.=\n,p\nw dest\nQ\n").encode(), "src")

    # Browse keeps both the page size and the format. An empty buffer
    # rejects b before parsing either setting.
    check(b"b1n\na\none\ntwo\nthree\n.\n1b\nQ\n")
    src.write_bytes(b"a\tb\none\ntwo\nthree\nfour\nfive\n")
    for cmd in ("1b1n\nb\nb-\n1b0", "1b2l\n3b-\n1bp\nb", "1b1n\n1b2z\n1b",
                "1,5b-3n\n2b+\n1b-0l\n1b", "1b1l\n0b3n\n1b"):
        check((cmd + "\n.=\nQ\n").encode(), "src")

    # putchr flushes at 64 bytes and wraps after column 64. A numbered
    # listing inherits the previous column for its escaped prefix.
    for n in (61, 63, 64, 65, 66, 125, 126):
        src.write_bytes((b"x" * (n - 1) + b" \n") * 2 +
                        ("界" * 10 + "\t \n").encode())
        check(b",l\n,nl\n1l\n2ln\n1l\n=l\n1b2l\nQ\n", "src")

    # getchr reads fullrune bytes even for a bad lead, which can swallow
    # delimiters or physical newlines in commands as well as typed lines.
    for cmd in (b"s/a/\x80Y/p", b"s/a/hi\x80\nthere/p", b"s/a/\xffabc/gp",
                b"s/a/X\\\n\xe2ab/p", b"g/a/s/a/\x80Z/p", b"f bad\x80Y\nf",
                b"s/a/hi\\\0x/p", b"s/a\0b/hi/p", b"s/\0a/hi/p",
                b"s/a/abc\0xyz/gp", b"g/a/p\0n", b"f name\0suffix\nf",
                b"f \0suffix\nf", b"f name\0bad space\nf"):
        check(b"a\nabab\n.\n" + cmd + b"\n,p\nw dest\nQ\n")
    check(b"a\nabab\n.\nw dest\0suffix\nf\nQ\n")
    check(b"a\n\x80z\n.\n/\x80y/p\ns/\x80y/X/p\nQ\n")

    # Bare EOF is accepted for some commands, but never terminates
    # an explicit file name, a display suffix or a global script.
    for cmd in (b"1", b",", b"1,", b"1p", b"1pl", b"1dp", b"1d",
                b"1s/a/z", b"1s/a/z/", b"1s/a/z/p", b"1s/a/z/g",
                b"1s/a/z\\\nz/", b"1s/a/z\\\nz", b"w dest", b"wq dest",
                b"W dest", b"f dest", b"f", b"r dest", b"E dest",
                b"g/a/p", b"g/a/", b"g/a/p\\\np", b"/ab", b"/ab/",
                b"bn", b"1b1", b"Qp", b"Q", b"f dest\nw", b"f dest\nwq"):
        check(b"a\nab\ncd\n.\n" + cmd)
    for cmd in (b"1", b"1dp", b"w dest", b"g/a/p", b"1s/a/X/p"):
        check(b"a\nab\ncd\n.\n" + cmd, seekable=True)

    # ARGBEGIN ignores unknown flags, accepts grouped o, and leaves a
    # lone dash for the separate quiet-mode test even after --.
    for filename in ("src", "-x", "-o", "--"):
        (Path(tmp) / filename).write_bytes(b"one\ntwo\n")
    for args in (("-x", "src"), ("-s", "-", "src"), ("-Z",), ("--", "-o"),
                 ("--", "--"), ("--", "-", "-x"), ("-", "-o"), ("-x", "--", "-x")):
        check(b"f\n,p\nw dest\nQ\n", *args)
    for args in (("-o",), ("-xo", "src"), ("-oo",), ("-x", "-o", "-"),
                 ("-o", "--", "src"), ("-λo", "-x")):
        check("α\nβ\n.\nf\n,p\nw\n1w dest\nQ\n".encode(), *args)

    # Initial filenames are copied as bytes, then printed rune by rune,
    # including when the savedfile limit cuts through the final rune.
    check(b"f\nr\nQ\n", "x" * 126 + "λ")
    if os.name == "posix":
        for name in (b"bad\xff", b"bad\xe2\x82", b"bad\x80name"):
            check(b"f\nr\nQ\n", name)
            try:
                (Path(tmp) / os.fsdecode(name)).write_bytes(b"one\n")
            except OSError:
                continue
            check(b"f\nr\n,p\nw dest\nQ\n", name)

    # compsub stores U+FFFF for an escape. A literal marker therefore
    # quotes the following rune too, including a second escape marker.
    src.write_bytes(b"aba\nbbb\nccc\n")
    for rhs in ("\uffff1", "\uffff2", "\uffff&", "\uffffx", "\uffff", "\uffff\uffff",
                "\\\uffff1", "\uffff\\1", "\uffff\\&", "\\\\1", "\uffffλ"):
        check(("1s/(a)/" + rhs + "/p\n,n\nw dest\nQ\n").encode(), "src")

    # getnum is shared by substitution counts, addresses and browse.
    for count in (2147483648, 2147483649, 4294967295, 4294967296, 4294967297,
                  4294967298, 18446744073709551618):
        check(f"1s{count}/a/X/gp\n,n\nw dest\nQ\n".encode(), "src")
    for cmd in ("4294967297p", "1+4294967295=", "2-4294967295p", "3+4294967295p",
                "1b4294967297n", "1b1n\n1b4294967295"):
        check((cmd + "\n.=\nQ\n").encode(), "src")
