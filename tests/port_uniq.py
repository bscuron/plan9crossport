"""Fixtures for all paths through the pinned src/cmd/uniq.c."""


def exercise(check):
    check([], b"", b"")
    check([], b"no newline", b"")
    rows = b"a\na\nb\nc\nc\nc\nb\nb"
    plain = b"a\nb\nc\nb\n"
    counts = b"   2 a\n   1 b\n   3 c\n   1 b\n"
    check([], rows, plain)
    check(["-u"], rows, b"b\nb\n")
    check(["-d"], rows, b"a\nc\n")
    check(["-c"], rows, counts)
    check(["-c"], b"\n" * 10001 + b"x\nx\n", b"10001 \n   2 x\n")
    check(["-d"], b"a\nb\nb\nc\nc\nd\ne\ne\n", b"b\nc\ne\n")
    check(["-u"], b"\n\nabc\n\n", b"abc\n\n")

    # Only argv[i][1] sets the mode. Later modes replace it, including
    # unrecognized letters, a lone dash and a literal double dash.
    for args, output in ((["-cdu"], counts), (["-u", "-d"], b"a\nc\n"),
                         (["-d", "-uk"], b"b\nb\n"), (["-s", "-c"], counts),
                         (["-c", "-"], plain), (["-c", "--"], plain),
                         (["-d", "-unknown"], b"b\nb\n"), (["-u", "-z"], plain)):
        check(args, rows, output)

    # -s is asymmetric and retains the first representative. A shorter
    # key starts another group and an empty key covers the whole suffix.
    check(["-s"], b"ab\nab1\nab2\na\nab\n\nxyz\n", b"ab\na\n\n")
    check(["-s", "-1", "+1"], b"1 tag\n2 tags\n3 ta\n4 tap\n", b"1 tag\n3 ta\n")
    check(["-1", "-c"], b" aa a\nt a\nu  a\nv\tw\nl\tw\nf\nt \n \n\n",
          b"   2  aa a\n   1 u  a\n   2 v\tw\n   1 f\n   1 t \n   2  \n")
    check(["-1", "+1", "-c"], b"red A\nblue\tA\nc  A\nd A\ne\nf\n",
          b"   2 red A\n   1 c  A\n   1 d A\n   2 e\n")
    check(["-2", "-u"], b"a b c\nc d c\ne f g\nx\ny\n", b"e f g\n")
    check(["+1", "-c"], b"\xc2\xa2\n\xc3\xa2\n", b"   2 \xc2\xa2\n")
    check(["+1", "-d"], b"ab\ncb\ndd\nef\ngf\n", b"ab\nef\n")

    # Prefix counts use base-zero lib9 atoi, narrow to signed int, and
    # replace previous counts. Only a digit immediately after '-' selects
    # fields. A byte count also accepts whitespace and a second sign.
    for args in (["-1"], ["-0x1"], ["-01rest"], ["-2", "-1"], ["-4294967297"]):
        check(["-c", *args], b"1 x\n222 x\n3 y\n", b"   2 1 x\n   1 3 y\n")
    for args in (["+1"], ["+0x1"], ["++1"], ["+\v1x"], ["+2", "+1"], ["+4294967297"]):
        check(["-c", *args], b"ax\nbx\ncy\n", b"   2 ax\n   1 cy\n")
    for option in ("+", "+-1", "+09", "-09", "-2147483648", "+2147483648",
                   "+999999999999999999999999"):
        check(["-c", option], b"ab\nxb\n", b"   1 ab\n   1 xb\n")
    check(["+010"], b"aaaaaaa1x\nbbbbbbb2x\n", b"aaaaaaa1x\n")
    check(["-010"], b"a b c d e f g h x\na b c d e f g i x\n", b"a b c d e f g h x\n")
    check(["-1", "-0", "+1", "+"], b"ab\ncb\n", b"ab\ncb\n")

    # Comparison uses raw bytes through the first NUL. Bprint normalizes
    # the retained spelling separately, even when two rows render alike.
    check(["-c"], b"a\x00one\na\x00two\na\n\x00more\n\n", b"   3 a\n   2 \n")
    check([], b"a\r\na\r\na\n\x1a\n", b"a\r\na\n\x1a\n")
    check([], b"v\xffx\nv\x80x\nv\xc2\nv\xe1\x80\n\xed\xa0\x80\n",
          b"v\nv\xef\xbf\xbdx\nv\nv\n\xed\xa0\x80\n")
    check(["-d"], b"\x80a\n\x81a\n", b"")

    # gline tests the size including the newline, before NUL truncation.
    # A long terminated line is fatal until the full Brdline buffer
    # (8192 bytes without a delimiter) instead acts as EOF.
    longest = b"x" * 7997 + b"\n"
    check(["-c"], longest * 2, b"   2 " + longest)
    for size in (7998, 8191):
        check([], b"a\nb\n" + b"x" * size + b"\nc\n", b"a\n", 1, b"line too long\n")
        check([], b"a\nb\n" + b"x" * size, b"a\nb\n")
    check([], b"\x00" + b"x" * 7997 + b"\n", b"", 1, b"line too long\n")
    check(["-d"], b"a\na\n" + b"x" * 7998 + b"\n", b"", 1, b"line too long\n")
    check([], b"a\nb\n" + b"x" * 8192 + b"\nc\n", b"a\nb\n")
    check(["-c"], b"a\n" * 4095 + b"b\nb\n", b"4095 a\n   2 b\n")

    # Opening the first operand happens before the trailing-operand check.
    name = "λ rows"
    check(["-c", name], b"ignored\n", counts, files={name: rows})
    check(["./-u"], b"", plain, files={"-u": rows})
    check(["rows", "-c", "extra"], b"", b"", 1, b"unexpected argument -c\n", files={"rows": rows})
    check(["absent", "extra"], rows, b"", 1, b"cannot open absent\n")
    check([""], rows, b"", 1, b"cannot open \n")
    check(["."], rows, b"")
    check(["rows"], b"", b"", 1, b"line too long\n", files={"rows": b"x" * 7998 + b"\n"})


def exercise_posix(command):
    import os
    from pathlib import Path
    import resource
    import select
    import signal
    import subprocess
    import tempfile

    # Brdline treats a read error like EOF. Leave the writer open so
    # a nonblocking read must see EAGAIN after the incomplete record.
    reader, writer = os.pipe()
    try:
        os.set_blocking(reader, False)
        os.write(writer, b"x\nx\ny\ntail")
        proc = subprocess.run([*command, "-c"], stdin=reader, capture_output=True, timeout=5)
        assert (proc.returncode, proc.stdout, proc.stderr) == (0, b"   2 x\n   1 y\n", b""), command
    finally:
        os.close(reader)
        os.close(writer)

    # The input need not close before Brdline returns a full block.
    with subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE) as proc:
        try:
            proc.stdin.write(b"x" * 8192)
            proc.stdin.flush()
            assert proc.wait(timeout=5) == 0 and proc.communicate() == (b"", b""), command
        finally:
            if proc.poll() is None:
                proc.kill()

    # When the next rune will not fit, Bprint flushes before the rune.
    prefix = b"a" * 6000 + b"\n" + b"b" * 2189 + b"\n"
    tail = "🌍\nz\n".encode()
    with subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, bufsize=0) as proc:
        try:
            data = prefix + tail
            assert proc.stdin.write(data) == len(data)
            block = bytearray()
            while len(block) < len(prefix):
                assert select.select([proc.stdout], [], [], 5)[0], command
                part = os.read(proc.stdout.fileno(), len(prefix) - len(block))
                assert part, command
                block.extend(part)
            assert block == prefix and not select.select([proc.stdout], [], [], .05)[0], command
            assert proc.communicate(timeout=5) == (tail, b"") and proc.returncode == 0, command
        finally:
            if proc.poll() is None:
                proc.kill()

    # Bprint ignores failed writes, but the default SIGPIPE still kills
    # uniq. Inheriting Python's ignored SIGPIPE lets later input errors win.
    bad = b"x" * 7998 + b"\n"
    for restore, data, status, err in ((True, b"x\n", -signal.SIGPIPE, b""),
                                       (False, b"x\n", 0, b""),
                                       (False, prefix * 2 + bad, 1, b"line too long\n")):
        reader, writer = os.pipe()
        os.close(reader)
        try:
            proc = subprocess.run(command, input=data, stdout=writer, stderr=subprocess.PIPE,
                                  restore_signals=restore, timeout=10)
            assert (proc.returncode, proc.stderr) == (status, err), (command, proc)
        finally:
            os.close(writer)

    def limit_output():
        signal.signal(signal.SIGXFSZ, signal.SIG_IGN)
        resource.setrlimit(resource.RLIMIT_FSIZE, (2, 2))

    with tempfile.TemporaryFile() as dest:
        proc = subprocess.run(command, input=prefix * 2 + bad, stdout=dest,
                              stderr=subprocess.PIPE, preexec_fn=limit_output, timeout=10)
        dest.seek(0)
        assert (proc.returncode, dest.read(), proc.stderr) == (1, b"aa", b"line too long\n"), command

    with tempfile.TemporaryDirectory() as work:
        Path(work, "rows").write_bytes(b"a\na\nb\n")
        Path(work, "link").symlink_to("rows")
        for args, status, out, err in ((["link"], 0, b"a\nb\n", b""),
                                       ([b"x\xff"], 1, b"", b"cannot open x\n"),
                                       (["rows", b"a\x80b"], 1, b"", b"unexpected argument a\xef\xbf\xbdb\n")):
            proc = subprocess.run([*command, *args], cwd=work, capture_output=True, timeout=5)
            assert (proc.returncode, proc.stdout, proc.stderr) == (status, out, err), (command, proc)
