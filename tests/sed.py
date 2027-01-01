"""Compare sed logical lines, file boundaries and diagnostics to plan9port."""
import os
from pathlib import Path
import subprocess
import tempfile

reference = Path(os.environ.get("PLAN9", "../plan9port")).resolve() / "bin/sed"
nine = Path(os.environ.get("NINE", "zig-out/bin/9")).absolute()


def check(*options, data=b"abc\n123\n", existing=None):
    def run(*cmd):
        output = Path(tmp) / "out"
        if existing is not None:
            output.write_bytes(existing)
        result = subprocess.run([*cmd, *options], cwd=tmp, input=data,
                                capture_output=True, timeout=10)
        return result.returncode, result.stdout, result.stderr, output.read_bytes() if existing is not None else None

    expected = run(reference)
    for cmd in ((nine, "sed"), (nine.with_name("sed"),)):
        actual = run(*cmd)
        if expected != actual:
            raise AssertionError((cmd, options, expected, actual))


with tempfile.TemporaryDirectory() as tmp:
    pattern = Path(tmp) / "script"
    for args in ([], ["-"], ["-f"], ["-n"], ["-e"], ["-l"], ["-f", "missing"],
                 ["-q"], ["-ep"], ["-fscript"], ["-x", "p"], ["p", "missing"],
                 ["p", "-"], ["-n", "-e", "s/a/A/p", "-e", "2p"]):
        check(*args)

    # argv gets a synthetic newline. An unterminated line in -f is discarded.
    for script in (
        "w missing/test", "s/a/b/w missing/test", "r missing", "//p", "s//y/",
        "1", "!!p", "p;?", "1;2p", "a", "a\\", "a\nx", "a\\\nx", "s/a/x\\\ny/",
        "a\\\nx\\\n y", "a\\\n", "a\n", "p\\\nq", "p;\\\nq", "#ignore\\\np", "#n\np",
        "s/abc/a\\nb/", "s/a/a\\", "/a\\\nb/p", "#x\\\np\np", ":x\\\ny", "q\nxyz",
        "i\\\n café\\\n  two", "c\\\n text\\\\\np", "s✓b✓β✓g", "s/(a)/\\1\\1/",
    ):
        check(script)
        for ending in ("", "\n"):
            pattern.write_bytes((script + ending).encode())
            check("-f", pattern)

    for script in ("w ", "s/a/A/w ", "s/a/A/pw  "):
        check(script)
    for count in (18, 19, 20):
        for command in ("a\\\nx\n", "r missing\n"):
            check(command * count)
            check("a\\\nfirst\n" + command * count)

    # The pending queue resets on n and N. Count mixed commands together,
    # including on later input lines, and preserve output before an error.
    (Path(tmp) / "extra").write_bytes(b"tail\x00\n")
    mixed = "r extra\na\\\nλ\n" * 9 + "r missing\n"
    for op in ("n", "N", "d", "q"):
        check(mixed + op + "\n" + mixed)
    for overflow in ("a\\\nmore", "r extra"):
        check("2{\n" + mixed + overflow + "\n}")

    # A separate 10,000-rune pool holds command text and replacements,
    # including a terminator per string. Match the exact failing line.
    for count in (4998, 4999):
        pattern.write_text("a\\\n" + "β" * 5000 + "\n")
        for op in ("a\\\n", "i\\\n", "c\\\n", "r ", "s/a/"):
            arg = op + "λ" * count + ("/" if op == "s/a/" else "")
            check("-f", pattern, "-e", arg, data=b"")
        check("-f", pattern, "-e", "s/a/" + "\\n" * 2499 + "x" * (count - 4998) + "/", data=b"")

    # dosub warns on the 8192nd output rune, including in the untouched
    # suffix. A global substitution checks every intermediate result.
    for n in (8191, 8192):
        check("s/a/λ/", data=b"a" * n + b"\n")
        check("s/(a)/\\1&/", data=b"a" * (n - 1) + b"\n")
        check("s/z/Z/g", data=b"b" * (n - 2) + b"zz\n")
        check("s/z/ZZ/g", data=b"b" * (n - 4) + b"zz\n")
        check("s/λ/🐈/", data=("λ" * n + "\n").encode())

    # w and s///w share buffered files. Only -l makes short writes
    # visible to a queued read of the same file before sed exits.
    for script in ("w out", "s/a/A/w out", "2w out", "w out\ns/a/λ/w out",
                   "w out\n?", "w out\ns/a/\\1/", "w out\nr out", "r out\nw out"):
        check(script, existing=b"old")
        check("-l", script, existing=b"old")

    # y processes \n specially, but other backslashes occupy a position
    # of their own in both alphabets. Duplicate source runes use the last
    # mapping, and all runes are translated simultaneously.
    for script in (
        "y", "y/", "y//", "y///", "y/aa/12/", "y/abc/bca/", "yλabλβγλ",
        r"y/ab/\t/", r"y/a/\t/", r"y/\t/ab/", r"y/\t/a/", r"y/ab/\\/",
        r"y/ab/\nZ/", r"y/ab/\n/", r"y/a/\n/", r"N;y/\n/!/", r"y/ab/\//",
        "y/β🐈/🐈β/;p",
    ):
        check(script, data="abc\\tn\nβ🐈\n".encode())

    # Branches and definitions share one table across script fragments.
    # Allocation happens on the first reference, including forward jumps.
    for script in (
        ":x p", ":x #note", ":x#note", ":x\t", ":\tx", ": x;p",
        "b\tx\n:x", "b    x\n:x", "b x\n:x;p", ":x;:x", ":\n:",
        "b λλλλλλλ\n:λλλλλλλ", "t λλλλλλλλ", "t x\nb y\n:y",
    ):
        check(script)
    for count in (48, 49):
        definitions = "\n".join(":x" + str(i) for i in reversed(range(count)))
        for op in ("t", "b"):
            refs = "\n".join(op + " x" + str(i) for i in range(count))
            check(refs)
            check("-e", refs, "-e", definitions)
        check("-e", "t x0\n" * 60, "-e", definitions)

    # The regular expression buffer counts bytes, including escapes.
    for pattern_text in ("a" * 511, "a" * 513, "β" * 255, "β" * 257,
                         r"\n" * 255, r"\n" * 257):
        check("/" + pattern_text + "/p")
        check("sλ" + pattern_text + "λXλ")

    # Global searches resume after the replacement. The prefix may be
    # empty, may end in a new newline, or may have lost an old newline.
    for script, text in (
        ("s/^a//g", "aaabc"), ("s/^λ//g", "λλλab"),
        ("s/a|^b/\\\n/g", "abc"), (r"N;s/\n|^b/Q/g", "a\nb"),
        (r"N;s/^|x/./g", "λx\nβ"), (r"s/(^a)|(b)/X/g", "aaab"),
        (r"s/(a*)(a*)/[\1][\2]/", "aa"),
        (r"s/[a-b-d]+/X/g", "abcde"), (r"s/[^-a]+/X/g", "!Ab"),
    ):
        check(script, data=(text + "\n").encode())
    for pattern_text in ("a" * 32, "λ" * 32):
        check("/[" + pattern_text + "]/p")
    for flags in ("p", "P", "pP"):
        check("-n", "N;s/a/A/" + flags + "w out", existing=b"old")

    # G and H count runes, including the separating newline. At the
    # boundary putline omits the last copied rune, while a copy sees it.
    for unit in ("a", "λ", "🐈"):
        for n in (4095, 4096):
            data = (unit * n + "\n").encode()
            for script in ("h;G", "h;G;h;g", "h;G;G", "H;H;g", "h;G;p"):
                check(script, data=data)
            check("h;G;w out", data=data, existing=b"")
        for n in (8190, 8191, 8192):
            check("H;g", data=(unit * n + "\n").encode())
    check("h;G;y/a/λ/", data=b"a" * 4096 + b"\n")
    check("1h;2G", data=("λ" * 98 + "\n" + "a" * 8100 + "\n").encode())

    # rline stores through lbend, consuming the rest of a logical line
    # even if a continuation or embedded NUL hides its remaining bytes.
    for script in (
        " " * 8192 + "p", " " * 8193 + "p\n=",
        "a\\\n" + "λ" * 8200, "i\\\n" + "🐈" * 8190 + "tail",
        "i\\\n" + "x" * 8189 + "\\\nignored\np",
        "s/a/" + "λ" * 8189 + "/", " " * 8193 + "\\\n?\np",
    ):
        check("-n", script, data=b"a\n")
        pattern.write_bytes((script + "\n").encode())
        check("-n", "-f", pattern, data=b"a\n")
    for source in (
        b"p\0q\n=\n", b"s/a/\0/g\n", b"\0p\n=\n", b"i\\\ntext\0ignored\n",
        b"p\0\\\n?\n=\n", b"s/a/\xff/gp\n", b"i\\\nf\xc3o\n", b"z\xff\np\n",
        b"i\\\nfoo\xff\n", b"i\\\nfoo\xff\np\n",
    ):
        pattern.write_bytes(source)
        check("-n", "-f", pattern)

    # cpcom writes the low byte of each rune. Ordinary p writes UTF-8.
    data = "aéλ日😀\na🐈\n".encode()
    for script in ("P", "p;P", "N;P", "s/a/λ/P", "N;s/a/λ/pP", "s/a/λ/Pw out"):
        check("-n", script, data=data, existing=b"old")

    # gline reads an entire rune ahead. A truncated last rune acts as
    # EOF for $, but a NUL is still a successful read.
    for tail in (b"\xe2", b"\xe2\x82", b"\xff", b"\x80", b"\0", b"\0x", b"\xc0x"):
        check("-n", "$p;=", data=b"one\ntwo\n" + tail)
    (Path(tmp) / "incomplete").write_bytes(b"one\n\xe2")
    for files in (("incomplete",), ("incomplete", "extra"), (".", "incomplete")):
        check("-n", "=;$p", *files)
    check("r .\nr extra")

    # Under -l, w flushes the marker file. Once that happens, the first
    # cycle has finished and P, i, c, a should still be buffered on stdout.
    if os.name == "posix":
        import select
        import time

        check("p", b"bad\xffname")
        script = "1P\n1i\\\ninsert\n1a\\\nappend\n1c\\\nchange\n2w ready\n3p"
        marker = Path(tmp) / "ready"
        for cmd in ((reference,), (nine, "sed"), (nine.with_name("sed"),)):
            marker.unlink(missing_ok=True)
            child = subprocess.Popen([*cmd, "-n", "-l", script], cwd=tmp,
                                     stdin=subprocess.PIPE, stdout=subprocess.PIPE)
            try:
                child.stdin.write(b"first\nsecond\nt")
                child.stdin.flush()
                deadline = time.monotonic() + 5
                while not marker.exists() or marker.read_bytes() != b"second\n":
                    assert child.poll() is None and time.monotonic() < deadline, cmd
                    time.sleep(0.01)
                assert not select.select([child.stdout], [], [], 0)[0], cmd
                result, _ = child.communicate(b"hird\n", timeout=5)
                assert (child.returncode, result) == (0, b"first\ninsert\nchange\nappend\nthird\n"), cmd
            finally:
                if child.poll() is None:
                    child.kill()
                    child.wait()

    # ARGBEGIN consumes one rune per option, even in a group. lib9 %c
    # displays only a complete single-byte character for unknown flags.
    for flag in ("-λn", "-日", "-😀", "-š", "-🐈", "-λnp"):
        check(flag, "p")
    check("-λnep", "extra")
    # The script reader may need another buffer in the middle of a rune
    # or between the backslash and newline of a continued command.
    for head, tail in ((b"s/a/", "🐈/p\n"), (b"a", "\\\ncontinued\n"), (b"i", "\\\nλ\n")):
        prefix = b"#" + b"." * (8191 - len(head) - 2) + b"\n"
        pattern.write_bytes(prefix + head + tail.encode())
        check("-n", "-f", "script")
    check("-f", ".")
    check("-f", ".", "-e", "p")
    if os.name == "posix":
        check("-f", b"missing\xff")
        check("-f", b"bad\xffname")
        # A syntax error on the first logical line must be diagnosed
        # without waiting for the writer of a pattern file to close it.
        fifo = Path(tmp) / "stream"
        os.mkfifo(fifo)
        for cmd in ((reference,), (nine, "sed"), (nine.with_name("sed"),)):
            fd = os.open(fifo, os.O_RDWR | os.O_NONBLOCK)
            try:
                os.write(fd, b"p\n?\n")
                result = subprocess.run([*cmd, "-f", "stream"], cwd=tmp, input=b"",
                                        capture_output=True, timeout=5)
                assert (result.returncode, result.stdout, result.stderr) == (
                    1, b"", b"sed: Unrecognized command: ?\n"), cmd
            finally:
                os.close(fd)
