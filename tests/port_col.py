"""Byte-exact col fixtures for the reference and both Zig entry points."""


def exercise(check):
    for args in (["-q"], ["-fbx?"], ["-λ"], ["---"]):
        check(args, b"unused\n", b"", status=1, stderr=b"usage: col [-bfx]\n")

    # A lone dash, -- or the first operand ends scanning. All operands
    # are ignored, even existing files and later option-looking names.
    for args in (["--", "-q"], ["-", "-b"], ["input", "-x"]):
        check(args, b"a\bB\tC\n", b"a\bB\tC\n", files={"input": b"ignored\n"})

    sample = b"X\bY\tZ\x1b9Q\n"
    for flags, expected in (
        ("", b"X\bY\tZ\n\t Q\n"),
        ("b", b"Y\tZ\n\t Q\n"),
        ("f", b"X\bY\tZ\x1b9\r\t Q\n\x1b9"),
        ("x", b"X\bY       Z\n         Q\n"),
        ("bf", b"Y\tZ\x1b9\r\t Q\n\x1b9"),
        ("bx", b"Y       Z\n         Q\n"),
        ("fx", b"X\bY       Z\x1b9\r         Q\n\x1b9"),
        ("bfx", b"Y       Z\x1b9\r         Q\n\x1b9"),
    ):
        check(["-" + flags] if flags else [], sample, expected)
    check(["-xx", "-ff", "-b", "-bx"], sample, b"Y       Z\x1b9\r         Q\n\x1b9")

    # Only vertical motion stores a line. An unfinished edit to an older
    # row leaves the saved version intact, even at the high-water mark.
    check([], b"", b"")
    check([], b"unterminated", b"")
    check([], b"first\nlast", b"first\n")
    check([], b"untouched\nnew\v\rchanged", b"untouched\nnew\r")
    check([], b"\n\n\n", b"\n\n\n")
    check([], b"a\n\x1b7B\vC\n", b"a\bBC\n")
    check([], b"a\x1b8b\x1b8c\x1b9d\x1b9e\n", b"abc\n   de\n")
    check(["-f"], b"a\x1b8b\x1b8c\x1b9d\x1b9e\n", b"abc\x1b9\r   d\x1b9\r    e\n")
    check([], b"a\x1b9b\x1b8c\x1b9d\n", b"a c\n b d\n")
    check(["-f"], b"a\x1b9b\x1b8c\x1b9d\n", b"a c\x1b9\r b d\n\x1b9")

    # The 256-slot history holds half lines. At 128 full lines the first
    # row has already been emitted, so a reverse feed can stop halfway.
    check([], b"x\n" * 127 + b"\v" * 300 + b"Z\n", b"x\bZ\n" + b"x\n" * 126)
    for n in (128, 129, 290):
        check([], b"x\n" * n + b"\x1b7" * 300 + b"Z\n",
              b"x\n" * (n - 128) + b"x\x1b9\rZ\x1b9\r" + b"x\n" * 127)

    ignored = bytes(i for i in range(32) if i not in (8, 9, 10, 11, 13, 27))
    check([], ignored + b"\x7fb\x1bX\x1b\nc\n\x1b", b"bc\n")
    check([], b"\b\b1234\rZ\tend   \n", b"1\bZ234\tend\n")
    check([], b"foo\r___\rABC\n", b"f\bA\b_o\bB\b_o\bC\b_\n")
    check(["-b"], b"foo\r___\rABC\n", b"ABC\n")
    check([], b"1234567 89\n12345678\tX\n", b"1234567\t89\n12345678\tX\n")

    # The legacy scratch line is byte-oriented. Even an embedded low
    # byte of zero or backspace from a Unicode overstrike has effects.
    check([], "日\bé\n".encode(), "日".encode() + b"\b\xe9\n")
    check(["-b"], "日\bé\n".encode(), b"\xe6\x97\xc3\xa9\n")
    check([], "abc\rĀ\rb\n".encode(), b"a\bb\bc\n")
    check([], "abc\rĀ\nzooz\n".encode(), b"a\b\nzoob\bzc\n")
    check([], "a_\rĈbb\n".encode(), b"a\b\b_\bb  b\n")
    check([], "a\rĈ \tx\n".encode(), b"a\b\b\t\tx\n")
    check([], b"\x80\xff\xe2\nxx\n\xed\xa0\x80\n\xf0\x9f", "���\nxx\n".encode() + b"\xed\xa0\x80\n")

    # Stay within the original 800 bytes including the terminator.
    check([], b"a" * 799 + b"\n", b"a" * 799 + b"\n")
    check([], b"a" * 797 + b"\rZ\n", b"a\bZ" + b"a" * 796 + b"\n")
    for split in (1, 2, 3):
        check([], b"\0" * (8192 - split) + "🌍\n".encode(), "🌍\n".encode())
    check([], b"\0" * 8191 + b"\x1b9x\n", b"\nx\n")
    lines = (b"A" * 31 + b"\n") * 600
    check([], lines, lines)


def exercise_posix(command):
    import os
    import resource
    import select
    import signal
    import subprocess
    import tempfile

    # After 255 lines, 128 rows have advanced beyond the history window.
    # The extra X fills the last byte of the pending Bio block. One more
    # line releases that block without waiting for EOF.
    line = b"a" * 63 + b"\n"
    initial = b"X" + line * 255
    with subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE) as proc:
        try:
            proc.stdin.write(initial)
            proc.stdin.flush()
            assert not select.select([proc.stdout], [], [], 0.05)[0], command
            proc.stdin.write(line)
            proc.stdin.flush()
            block = b""
            while len(block) < 8192:
                assert select.select([proc.stdout], [], [], 5)[0], command
                chunk = os.read(proc.stdout.fileno(), 8192)
                assert chunk, command
                block += chunk
            assert block == initial[:8192], command
            assert proc.communicate(timeout=10) == (initial[8192:] + line, b""), command
            assert proc.returncode == 0
        finally:
            if proc.poll() is None:
                proc.kill()

    # A read failure ends the filter and still emits stored lines.
    reader, writer = os.pipe()
    try:
        os.set_blocking(reader, False)
        os.write(writer, b"A\nB\x1b")
        result = subprocess.run(command, stdin=reader, capture_output=True, timeout=10)
        assert (result.returncode, result.stdout, result.stderr) == (0, b"A\n", b""), command
    finally:
        os.close(reader)
        os.close(writer)

    for fd in (0, 1):
        result = subprocess.run(command, input=b"line\n", capture_output=True,
                                preexec_fn=lambda: os.close(fd), timeout=10)
        assert (result.returncode, result.stdout, result.stderr) == (0, b"", b""), command

    # A short write deactivates output without a diagnostic.
    def limit_file_size():
        signal.signal(signal.SIGXFSZ, signal.SIG_IGN)
        resource.setrlimit(resource.RLIMIT_FSIZE, (19, 19))

    with tempfile.TemporaryFile() as output:
        result = subprocess.run(command, input=initial, stdout=output, stderr=subprocess.PIPE,
                                preexec_fn=limit_file_size, timeout=10)
        output.seek(0)
        assert (result.returncode, output.read(), result.stderr) == (0, initial[:19], b""), command

    for restore, status in ((True, -signal.SIGPIPE), (False, 0)):
        reader, writer = os.pipe()
        os.close(reader)
        try:
            result = subprocess.run(command, input=initial + line, stdout=writer,
                                    stderr=subprocess.PIPE, restore_signals=restore, timeout=10)
            assert (result.returncode, result.stderr) == (status, b""), command
            result = subprocess.run([*command, "-q"], input=b"", stdout=subprocess.PIPE,
                                    stderr=writer, restore_signals=restore, timeout=10)
            assert (result.returncode, result.stdout) == (status if restore else 1, b""), command
        finally:
            os.close(writer)
