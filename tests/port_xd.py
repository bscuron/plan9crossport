"""Byte-exact xd fixtures for standalone executables and the 9 launcher."""

EMPTY = b"0000000 \n0000000 \n"
ROW = b" 61616161" * 4 + b"\n"
USAGE = b"usage: xd [-u] [-r] [-s] [-a{odx}] [-c|{b1w2l4v8}{odx}] ... file ...\n"
IO_ERROR = b"xd: i/o error\n"


def exercise(check):
    check([], b"", EMPTY)
    check([], b"abc", b"0000000  61626300\n0000003 \n")
    check([], b"a" * 16, b"0000000 " + ROW + b"0000010 \n0000010 \n")
    check(["-u", "-ad"], b"a" * 16, b"0000000 " + ROW + b"0000016 \n0000016 \n")

    # Both size alphabets and all radices, including a zero-padded tail.
    data = bytes.fromhex("ff00112233445566010203")
    for size, alias, widths in ((1, "b", (3, 3, 2)), (2, "w", (6, 5, 4)),
                                (4, "l", (11, 10, 8)), (8, "v", (22, 20, 16))):
        words = [int.from_bytes(data[i:i + size].ljust(size, b"\0"), "big")
                 for i in range(0, len(data), size)]
        for base, width in zip("odx", widths):
            fields = "".join(f" {v:0{width}{base}}" for v in words).encode()
            check(["-" + alias + base, "-" + base + str(size)], data,
                  b"0000000 " + fields + b"\n      0 " + fields + b"\n000000b \n")
    # Low word sign extension in fmt3, and the last size/base winning.
    check(["-1w48ox", "-vo", "-8d"], bytes.fromhex("0123456789abcdef"),
          b"0000000  ffffffff89abcdef\n      0  1777777777761152746757\n"
          b"      0  18446744071724322287\n0000008 \n")
    check(["-ad", "-c", "-ao", "-b", "-ax"], b"0123456789abcdef!",
          b"0000000   0  1  2  3  4  5  6  7  8  9  a  b  c  d  e  f\n"
          b"      0  30 31 32 33 34 35 36 37 38 39 61 62 63 64 65 66\n"
          b"0000016   !\n     20  21\n0000011 \n")
    for switches, fields in ((["-s"], b"64636261 00000065"),
                             (["-S"], b"00000065 64636261"),
                             (["-S", "-s", "-s"], b"65000000 61626364")):
        check(switches, b"abcde", b"0000000  " + fields + b"\n0000005 \n")
    check(["-s", "-S", "-1"], b"abcde", b"0000000  65 00 00 00 61\n0000005 \n")

    escapes = {8: b" \\b", 9: b" \\t", 10: b" \\n", 13: b" \\r"}
    chars = [escapes.get(c, b"  " + bytes([c]) if 32 <= c < 127 else f" {c:02x}".encode())
             for c in range(256)]
    rows = b"".join(f"{i:07x} ".encode() + b"".join(chars[i:i + 16]) + b"\n"
                    for i in range(0, 256, 16))
    for flag in ("-c", "-R"):
        check([flag], bytes(range(256)), rows + b"0000100 \n0000100 \n")
    check(["-R"], b"\xed\xa0\x80\xef\xbf\xbd\xc0\xaf\xf4\x90\x80\x80\xe2\x82",
          b"0000000   \xed\xa0\x80        \xef\xbf\xbd       c0 af f4 90 80 80 e2 82\n000000e \n")

    # fmtr carries continuation bytes even between two -R formats.
    globe = "🌍".encode()
    check(["-R", "-R"], b"a" * 15 + globe + b"!",
          b"0000000 " + b"  a" * 15 + b"  " + globe + b" \n"
          b"      0 " + b" " * 9 + b"  a" * 12 + b"  " + globe + b" \n"
          b"0000010            !\n     10  9f 8c 8d  !\n0000014 \n")
    for split in (1, 2, 3):
        prefix = b"".join(f"{i:07x} ".encode() + b"  a" * 16 + b"\n"
                          for i in range(0, 8176, 16))
        check(["-R"], b"a" * (8192 - split) + globe + b"!",
              prefix + b"0001ff0 " + b"  a" * (16 - split) + b"  " + globe
              + b" " * max(1, 3 * (split - 1)) + b"\n0002000 " + b" " * (3 * (4 - split))
              + b"  !\n" + f"{8197 - split:07x} \n".encode())

    # A duplicate discards the lookahead, including partial rows.
    check(["-r"], b"a" * 32 + b"lost", b"0000000 " + ROW + b"*\n0000020 \n0000020 \n")
    check(["-r", "-u"], b"a" * 80 + b"z",
          b"0000000 " + ROW + b"*\n0000030  7a000000\n0000031 \n")
    repeat = b"\xa9" + b"a" * 14 + b"\xc3"
    check(["-r", "-R", "repeat", "short"], b"",
          b"repeat\n0000000  a9" + b"  a" * 14 + b"  \xc3\xa9 \n*\n0000020    \n0000020 \n"
          b"short\n0000000      y\n0000002 \n", files={"repeat": repeat * 2, "short": b"xy"})

    check(["-"], b"ignored", b"0000000  41000000\n0000001 \n", files={"-": b"A"})
    check(["absent"], b"", b"", 1, b"xd: can't open absent\n")
    check(["a", "absent", "-c", "日", "missing"], b"ignored",
          b"a\n" + EMPTY + b"-c\n0000000  61626300\n0000003 \n" + "日\n".encode() + EMPTY,
          1, b"xd: can't open absent\nxd: can't open missing\n",
          files={"a": b"", "-c": b"abc", "日": b""})
    for arg in ("--", "-a", "-az", "-adx", "-rs", "-sS", "-Su", "-uu",
                "-c1", "-1c", "-Rx", "-wR", "-0", "-u1", "-1r"):
        check([arg], b"x", b"", 1, USAGE)
    nine = ["-1"] * 9
    check(nine + ["-r", "-s", "-S", "-u", "-ao"], b"", b"0000000 \n" + b"      0 \n" * 8 + b"0000000 \n")
    for arg in ("-sS", "-ru", "-a", "-axz"):
        check(nine + [arg], b"", b"", 1, USAGE)
    for arg in ("-x", "-R", "-c1", "-z"):
        check(nine + [arg], b"", b"", 1, b"xd: too many formats (max 10)\n")


def exercise_posix(command):
    import os
    import resource
    import select
    import signal
    import subprocess
    import tempfile

    def before_eof(args, data, expected):
        with subprocess.Popen([*command, *args], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE) as proc:
            try:
                proc.stdin.write(data)
                proc.stdin.flush()
                actual = b""
                while len(actual) < len(expected):
                    assert select.select([proc.stdout], [], [], 5)[0], (command, len(actual))
                    chunk = os.read(proc.stdout.fileno(), 16384)
                    assert chunk, command
                    actual += chunk
                assert actual == expected, (command, args, len(actual), len(expected))
                assert not select.select([proc.stdout], [], [], 0.05)[0], (command, args)
                _, errors = proc.communicate(timeout=5)
                assert (proc.returncode, errors) == (0, b""), command
            finally:
                if proc.poll() is None:
                    proc.kill()

    # Bread needs the next row in hand, even for unbuffered output.
    before_eof(["-u"], b"a" * 32, b"0000000 " + ROW)
    before_eof(["-r", "-u"], b"a" * 48, b"0000000 " + ROW)
    before_eof([], b"a" * 3200,
               b"".join(f"{16*i:07x} ".encode() + ROW for i in range(199))[:8192])
    # A four-byte rune at offset 8191 moves intact to the next Bio block.
    prefix = b"".join(f"{16*i:07x} ".encode() + b"  a" * 16 + b"\n" for i in range(143))
    before_eof(["-R"], b"a" * (143 * 16 + 10) + "🌍".encode() + b"a" * 32,
               prefix + b"00008f0 " + b"  a" * 10 + b"  ")

    for args, restore, status, err in (([], True, -signal.SIGPIPE, b""),
                                       ([], False, 0, b""),
                                       (["-u"], False, 1, IO_ERROR),
                                       (["-8"], False, 1, IO_ERROR)):
        reader, writer = os.pipe()
        os.close(reader)
        try:
            result = subprocess.run([*command, *args], input=b"a" * (4096 if "-8" in args else 1),
                                    stdout=writer, stderr=subprocess.PIPE, timeout=5,
                                    restore_signals=restore)
            assert (result.returncode, result.stderr) == (status, err), (command, result)
        finally:
            os.close(writer)

    # The final Bflush failure is ignored. A subsequent Bprint fails.
    for limit, status, err in ((2, 1, IO_ERROR), (9, 0, b""), (12, 0, b"")):
        def restrict_output():
            signal.signal(signal.SIGXFSZ, signal.SIG_IGN)
            resource.setrlimit(resource.RLIMIT_FSIZE, (limit, limit))

        with tempfile.TemporaryFile() as output:
            result = subprocess.run([*command, "-u"], input=b"", stdout=output,
                                    stderr=subprocess.PIPE, preexec_fn=restrict_output, timeout=5)
            output.seek(0)
            assert (result.returncode, result.stderr, output.read()) == (status, err, EMPTY[:limit])

    # A failed diagnostic must not stop xd from processing later files.
    with tempfile.TemporaryDirectory() as tmp:
        with open(os.devnull, "rb") as readonly:
            result = subprocess.run([*command, "absent", os.devnull], cwd=tmp, input=b"",
                                    stderr=readonly, stdout=subprocess.PIPE, timeout=5)
            assert (result.returncode, result.stdout) == (1, os.fsencode(os.devnull) + b"\n" + EMPTY)
        # lib9 %s omits an incomplete final rune in a filename diagnostic.
        result = subprocess.run([*command, b"bad\xff"], cwd=tmp, capture_output=True, timeout=5)
        assert (result.returncode, result.stdout, result.stderr) == (1, b"", b"xd: can't open bad\n")

    with open(os.devnull, "wb") as unreadable:
        result = subprocess.run(command, stdin=unreadable, capture_output=True, timeout=5)
        assert (result.returncode, result.stdout, result.stderr) == (0, EMPTY, b"")
    reader, writer = os.pipe()
    try:
        os.set_blocking(reader, False)
        os.write(writer, b"abc")
        result = subprocess.run(command, stdin=reader, capture_output=True, timeout=5)
        assert (result.returncode, result.stdout, result.stderr) == (
            0, b"0000000  61626300\n0000003 \n", b"")
    finally:
        os.close(reader)
        os.close(writer)
