"""Portable tr checks with expected bytes verified against plan9port."""


def exercise(check):
    # Positional mapping, extension of short targets and duplicate entries.
    check(["a-z", "A-Z"], b"aBc-XyZ\n", b"ABC-XYZ\n")
    check(["a-c-e", "123"], b"abcdef", b"12333f")
    check(["a-ab", "XY"], b"abba", b"XYYX")
    check(["-cd", "a-aZ"], b"aZ[\\]^_`a", b"aZa")
    check(["a-d", "z-zX"], b"abcd", b"zXXX")
    check(["aab", "XXY"], b"abba", b"XYYX")
    check(["", "XY"], b"abba", b"abba")
    check(["ab", ""], b"a1bc", b"\x001\x00c")
    check(["-", "+"], b"a-b", b"a+b")
    check(["--", "-a", "a-"], b"-ab", b"a-b")
    check(["a-", "XY"], b"a-a", b"XYX")

    # Escape lengths, fallback to literal runes, trailing backslash.
    check([r"\1\12\101\377", "1234"], b"\x01\nA\xc3\xbf", b"1234")
    check([r"\1017\x00428", "1234"], b"A7B8", b"1234")
    check([r"\x1\x0a\x3BB\x65E5", "XYZW"], "\x01\nλ日".encode(), b"XYZW")
    check([r"\xG\8\n\-\λ", "123456"], "xG8n-λ".encode(), b"123456")
    check(["\\", "/"], b"a\\b", b"a/b")
    check([r"\000-\003", r"\x41-\x44"], bytes(range(5)), b"ABCD\x04")
    check(["α-γ", "猫🐈"], "αβγδ".encode(), "猫🐈🐈δ".encode())
    check(["a", r"\xD800"], b"a", b"\xed\xa0\x80")
    check([r"\xD800", "a"], b"\xed\xa0\x80", b"a")
    maximum = "\U0010ffff"
    check([maximum, "z"], maximum.encode() + b"a", b"za")
    check(["-c", maximum, "z"], maximum.encode() + b"a", maximum.encode() + b"z")
    check(["-d", r"\0-" + maximum], b"\0az" + maximum.encode(), b"")

    # Squeezing is on the translated stream, including any surplus targets.
    check(["-s", "a-c", "XY"], b"aabbccza", b"XYzX")
    check(["-ss", "a", "Xz"], b"aaazzzzbbb", b"Xzbbb")
    check(["-s", "a-b", ""], b"abba\0", b"\0")
    check(["-s", "", "z"], b"zzaazz", b"zaaz")
    check(["-d", "a-b"], b"acbbda", b"cd")
    check(["-dd", ""], b"a\0b", b"a\0b")
    check(["-ds", "b", "ac"], b"abbabccbbcd", b"acd")
    check(["-cd", "日λ"], "X日YλZ".encode(), "日λ".encode())
    check(["-c", "-d", "-s", "ab", "a"], b"aaxaxbbbbb", b"abbbbb")
    check(["-c", r"\1\3", "XYZ"], bytes(range(6)), b"X\x01Y\x03ZZ")
    check(["-cs", "a-z", r"\012"], b"  foo--bar\t123", b"\nfoo\nbar\n")
    check(["-cs", "a-z", r"\0X"], b"\x00\x00\x01\x01..", b"\x00\x00XXXX")
    check(["-c", "", ""], b"ab", b"\x00\x00")

    # If every entry through the high-water mark is excluded, the
    # complement uses the scan terminator for higher input runes.
    bad = "\ufffd".encode()
    check(["-c", r"\0-\177", "X"], "aλλ".encode(), b"a" + bad * 2)
    check(["-cs", r"\0-\177", r"\7"], "aλλ".encode(), b"a" + bad)
    check(["-c", r"\0-\177", r"\0X"], "aλλ".encode(), b"a\x00\x00")

    # The input decoder consumes fullrune's width even for malformed UTF-8.
    check(["a", "A"], b"\x80a\xe2AZa\xff123a\xf0\x9f", bad * 2 + b"A" + bad + b"A")
    check(["-s", "", r"\xfffd"], b"\x80a\xe2AZ\xff123", bad)
    check(["a", "A"], b"aaa\xe2\x82", b"AAA")
    for prefix in (4093, 4094, 4095, 4096):
        check(["🐈", "Q"], b"a" * prefix + "🐈x".encode(), b"a" * prefix + b"Qx")
    check(["-s", "a", "x"], b"a" * 8193, b"x")
    check(["a", "🐈"], b"a" * 4097, "🐈".encode() * 4097)

    for args in ([], ["-d"], ["-d", "a", "b"], ["-sd", "b"], ["-s", "a"],
                 ["a"], ["a", "b", "c"], ["--"]):
        check(args, b"abc", b"", status=1, stderr=b"tr: arg count\n")
    for args in (["-Q"], ["-sdcX", "a"], ["--bad"], ["-λ"]):
        check(args, b"", b"", status=1, stderr=b"tr: bad option\n")
    for args in (["z-a", "a"], ["-d", "b-a"], ["a", "xZ-A"], ["-cs", "", "b-a"]):
        check(args, b"", b"", status=1, stderr=b"tr: Invalid range specification\n")
    for args in ([r"\400", "X"], ["-ds", "", r"\777"], ["aa", r"xx\400"]):
        check(args, b"", b"", status=1, stderr=b"tr: char>0377\n")
    for args in (["aa", "xy"], ["aa", r"xy\400"], ["aa", "xyZ-A"], ["a-ca", "X-YZ"]):
        check(args, b"abc", b"", status=1, stderr=b"tr: ambiguous translation\n")


def exercise_posix(command):
    import os
    import resource
    import select
    import signal
    import subprocess
    import tempfile

    args = [*command, "a", "A"]
    name = os.fsencode(command[-1])
    read_error = name + b": read error\n"
    write_error = name + b": write error\n"

    # Translate complete runes before waiting for the next pipe write,
    # even if it will complete a character started by this write.
    with subprocess.Popen(args, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, bufsize=0) as proc:
        try:
            for data, expected in ((b"a", b"A"), (b"a\xe2", b"A"),
                                   (b"\x82\xac", "€".encode())):
                proc.stdin.write(data)
                assert select.select([proc.stdout], [], [], 10)[0], command
                assert proc.stdout.read(len(expected)) == expected, command
            assert proc.communicate(timeout=10) == (b"", b"")
            assert proc.returncode == 0
        finally:
            if proc.poll() is None:
                proc.kill()

    # Check inherited signal disposition as well as a normal write error.
    for restore, status, diagnostic in ((True, -signal.SIGPIPE, b""), (False, 1, write_error)):
        reader, writer = os.pipe()
        os.close(reader)
        try:
            result = subprocess.run(args, input=b"aa", stdout=writer, stderr=subprocess.PIPE,
                                    restore_signals=restore, timeout=10)
            assert (result.returncode, result.stderr) == (status, diagnostic), (command, result)
        finally:
            os.close(writer)

    def limit_output():
        signal.signal(signal.SIGXFSZ, signal.SIG_IGN)
        resource.setrlimit(resource.RLIMIT_FSIZE, (2, 2))

    with tempfile.TemporaryFile() as dest:
        result = subprocess.run(args, input=b"abc", stdout=dest, stderr=subprocess.PIPE,
                                preexec_fn=limit_output, timeout=10)
        dest.seek(0)
        assert (result.returncode, dest.read(), result.stderr) == (1, b"Ab", write_error)

    for fd in (0, 1):
        result = subprocess.run(args, input=b"abc", capture_output=True,
                                preexec_fn=lambda: os.close(fd), timeout=10)
        expected = read_error if fd == 0 else write_error
        assert (result.returncode, result.stdout, result.stderr) == (1, b"", expected), result

    # The read after a partial rune must diagnose EAGAIN after flushing.
    reader, writer = os.pipe()
    try:
        os.set_blocking(reader, False)
        os.write(writer, b"abc\xe2\x82")
        result = subprocess.run(args, stdin=reader, capture_output=True, timeout=10)
        assert (result.returncode, result.stdout, result.stderr) == (1, b"Abc", read_error)
    finally:
        os.close(reader)
        os.close(writer)
