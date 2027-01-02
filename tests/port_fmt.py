"""Check all fmt options, paragraph boundaries, Bio output and diagnostics."""


def exercise(run):
    def check(*args, **kwargs):
        kwargs.setdefault("env", {"tabstop": None})
        run(*args, **kwargs)

    usage = b"usage: fmt [-j] [-i indent] [-l length] [file...]\n"
    for args in (["-?"], ["-jz"], ["-i"], ["-w"], ["-jl"], ["-λ"]):
        check(args, b"ignored\n", b"", 1, usage)
    for width in ("", "0", "-1", "08", "xyz", "-0x20", "2147483648",
                  "9223372036854775808", "-9223372036854775809"):
        check(["-l", width], b"unused\n", b"", 1, b"fmt: line length<=indentation\n")

    # Numeric options use lib9 atoi (base zero, prefix parse, signed int).
    for width, output in (
        ("010", b"a b c d\ne f\n"),
        ("0x5", b"a b c\nd e f\n"),
        ("  +4x", b"a b\nc d\ne f\n"),
        ("4294967297", b"a\nb\nc\nd\ne\nf\n"),
        ("-2147483649", b"a b c d e f\n"),
    ):
        check(["-w", width], b"a b c d e f", output)
    check(["-l2", "-jw5", "-i", "0x2"], b"a b c\nd e\n", b"  a b c\n  d e\n")
    check(["-i1", "-i4", "-l2"], b"long a\n", b"    long\n    a\n")
    check(["-i2", "-l2147483646"], b"one two\nthree", b"  one\n  two\n  three\n")
    check(["-i-3"], b" a b\n     c d", b"a b\n  c d\n")
    check([], b"", b"")
    for n in (68, 69, 70, 71):
        word = b"x" * n
        check([], word + b" y", word + (b" " if n == 68 else b"\n") + b"y\n")

    text = b"abc   def\nghi\n\tjk  lm\n        nop\n   q rs"
    check([], text, b"abc def ghi\n\tjk lm nop\n   q rs\n", env={"tabstop": None})
    check(["-j"], text, b"abc def\nghi\n\tjk lm\n\tnop\n   q rs\n", env={"tabstop": "8"})
    check(["-jl4", "-i3"], text, b"   abc\n   def\n   ghi\n\t   jk\n\t   lm\n\t   nop\n      q\n      rs\n",
          env={"tabstop": "8"})
    for tab, indent in (("1", b"\t" * 4), ("0x4", b"\t"), ("4294967299", b"\t "),
                        ("010", b"    "), ("0", b"    "), ("-1", b"    "), ("junk", b"    ")):
        check(["-l14"], b"    alpha beta gamma\n", indent + b"alpha beta\n" + indent + b"gamma\n",
              env={"tabstop": tab})
    check(["-l18"], b"\tfirst\n\t\tsecond\n \tthird\n", b"\tfirst\nsecond\nthird\n",
          env={"tabstop": "2147483647"})

    # printwords handles the first empty word separately, then folds
    # subsequent ones with an indent of -1 and a space between each.
    check([], b"\n" * 6, b"\n    \n")
    check(["-j"], b"\n" * 6, b"\n" * 6)
    check(["-i3", "-j"], b"\n" * 6, b"\n  \n" * 3)
    check([], b"a\n\n \t\n\n\nb", b"a\n\n  \nb\n")
    check([], b"abc\0xyz\n\0z\n q\0r", b"abc\n\n q\n")
    check([], b"one\rtwo\vthree\fmore\r\nlast", b"one\rtwo\vthree\fmore\r last\n")

    # utflen counts malformed bytes that the print conversion can drop.
    check(["-l7"], "日 本\n語 text\n".encode(), "日 本 語\ntext\n".encode())
    check(["-l4"], "éé 🌍 z\n".encode(), "éé 🌍\nz\n".encode())
    check([], b"\xed\xa0\x80\n", b"\xed\xa0\x80\n")
    check([], b"\xffx\n\xf5\n", b" \n")
    check(["-l4"], b"\x80a t\xc0\xaf f\xffq\n", "�a\nt�\nf\n".encode())
    check(["-l4"], b"word\vword x\xff z\xf8a\n", b"word\vword\nx\nz\n")
    for n in (8191, 8192, 8193, 20000):
        word = b"x" * n
        check([], word, word + b"\n")

    files = {"a": b"one\ntwo", "b λ": b"red blue\n", "empty": b"", "-": b"dash", "-j": b"flag"}
    first = b"one two\n"
    second = b"red blue\n"
    check(["a", "b λ"], b"unused", first + b"\n" + second, files=files, expected_files=files)
    check(["empty", "a", "empty"], b"", b"\n" + first + b"\n", files=files)
    check(["a", "-j"], b"", first + b"\nflag\n", files=files)
    check(["--", "-j", "-"], b"", b"flag\n\ndash\n", files=files)
    check(["-", "-j"], b"", b"dash\n\nflag\n", files=files)
    check([".", "a", "."], b"", b"\n" + first + b"\n", files=files)
    missing = b"fmt: can't open missing: No such file or directory\n"
    check(["missing", "a", "missing", "b λ", "missing"], b"",
          first + b"\n" + second + b"\n", 1, missing * 3, files=files)
    check([""], b"unused", b"", 1, b"fmt: can't open : No such file or directory\n")


def exercise_posix(command):
    import os
    from pathlib import Path
    import resource
    import select
    import signal
    import subprocess
    import tempfile

    name = os.fsencode(command[-1])
    with tempfile.TemporaryDirectory() as tmp:
        path = Path(tmp, "input")
        # stdout and stderr share a descriptor. Each Bprint must flush
        # complete runes, leaving the final block until after diagnostics.
        diagnostic = name + b": can't open missing: No such file or directory\n"
        for before, suffix in ((8190, b""), (8191, b""), (8192, b""), (8193, b"x"),
                               (8190, "界".encode()), (8191, "🌍".encode()), (16383, b"abc")):
            word = b"x" * before + suffix
            path.write_bytes(word)
            proc = subprocess.run([*command, "input", "missing"], cwd=tmp, stdout=subprocess.PIPE,
                                  stderr=subprocess.STDOUT, timeout=10)
            data = word + b"\n\n"
            cut = (len(data) - 1) // 8192 * 8192
            if before < cut < len(word) and word[cut] & 0xc0 == 0x80:
                cut = before
            assert proc.returncode == 1 and proc.stdout == data[:cut] + diagnostic + data[cut:], (command, before, suffix)

        proc = subprocess.run([*command, b"bad\xff", "input/sub"], cwd=tmp, capture_output=True, timeout=10)
        expected = (name + b": can't open bad: No such file or directory\n" +
                    name + b": can't open input/sub: Not a directory\n")
        assert (proc.returncode, proc.stdout, proc.stderr) == (1, b"", expected), proc

        path.write_bytes(b"symlink\ntarget")
        Path(tmp, "link").symlink_to("input")
        proc = subprocess.run([*command, "link"], cwd=tmp, capture_output=True, timeout=10)
        assert (proc.returncode, proc.stdout, proc.stderr) == (0, b"symlink target\n", b""), proc
        if Path("/dev/fd/0").exists():
            proc = subprocess.run([*command, "/dev/fd/0"], input=b"from\npipe", capture_output=True, timeout=10)
            assert (proc.returncode, proc.stdout, proc.stderr) == (0, b"from pipe\n", b""), proc

        # Bterm does not close a borrowed file. With 12 slots there is
        # room for stdin, stdout, stderr and nine successful opens.
        path.write_bytes(b"a")
        proc = subprocess.run([*command, *(["input"] * 12)], cwd=tmp, capture_output=True,
                              preexec_fn=lambda: resource.setrlimit(resource.RLIMIT_NOFILE, (12, 12)), timeout=10)
        expected = (name + b": can't open input: Too many open files\n") * 3
        assert (proc.returncode, proc.stdout, proc.stderr) == (1, b"a\n\n" * 9, expected), proc

        def small_file():
            signal.signal(signal.SIGXFSZ, signal.SIG_IGN)
            resource.setrlimit(resource.RLIMIT_FSIZE, (3, 3))

        path.write_bytes(b"x" * 10000)
        with tempfile.TemporaryFile() as dest:
            proc = subprocess.run([*command, "input", "missing", "input"], cwd=tmp,
                                  stdout=dest, stderr=subprocess.PIPE, preexec_fn=small_file, timeout=10)
            dest.seek(0)
            assert (proc.returncode, dest.read(), proc.stderr) == (1, b"xxx", diagnostic), proc

    # The file is completely consumed before any output appears.
    with subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE) as proc:
        try:
            proc.stdin.write(b"word\n" * 1800)
            proc.stdin.flush()
            assert not select.select([proc.stdout], [], [], 0.1)[0], command
            line = b" ".join([b"word"] * 14) + b"\n"
            tail = b" ".join([b"word"] * 8) + b" last\n"
            assert proc.communicate(b"last", timeout=10) == (line * 128 + tail, b""), command
            assert proc.returncode == 0, command
        finally:
            if proc.poll() is None:
                proc.kill()

    # Brdstr keeps an unterminated final line on a nonblocking read error.
    r, w = os.pipe()
    try:
        os.set_blocking(r, False)
        os.write(w, b"one\ntwo")
        proc = subprocess.run(command, stdin=r, capture_output=True, timeout=10)
        assert (proc.returncode, proc.stdout, proc.stderr) == (0, b"one two\n", b""), proc
    finally:
        os.close(r)
        os.close(w)

    for restore, status in ((True, -signal.SIGPIPE), (False, 0)):
        r, w = os.pipe()
        os.close(r)
        try:
            proc = subprocess.run(command, input=b"text", stdout=w, stderr=subprocess.PIPE,
                                  restore_signals=restore, timeout=10)
            assert (proc.returncode, proc.stderr) == (status, b""), proc
        finally:
            os.close(w)
