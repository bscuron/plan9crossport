"""Behavioral fixtures for the complete stdin-only unutf command."""


def _lines(values):
    return b"".join(f"0x{value:x}\n".encode("ascii") for value in values)


def exercise(check):
    check([], b"", b"")
    # C main(void) ignores every option and operand, even a missing file.
    check(["-n", "--", "absent", "λ", ""], b"Z\x00\x1a\r\n",
          b"0x5a\n0x0\n0x1a\n0xd\n0xa\n")
    check([], bytes(range(128)), _lines(range(128)))

    # Plan 9 accepts surrogate code points and noncharacters as runes.
    values = [*range(0x80, 0x800), 0x800, 0xfff, 0x1000, 0xd7ff, 0xd800,
              0xdbff, 0xdc00, 0xdfff, 0xe000, 0xfffd, 0xfffe, 0xffff,
              0x10000, 0x1f30d, 0xfffff, 0x100000, 0x10ffff]
    data = "".join(map(chr, values)).encode("utf-8", "surrogatepass")
    check([], data, _lines(values))

    # Bgetrune waits for fullrune even for invalid leads. It then
    # replaces one byte, returning all unused lookahead to the stream.
    data = b"".join(bytes([lead]) + b"abc" for lead in range(128, 256))
    check([], data, b"0xfffd\n0x61\n0x62\n0x63\n" * 128)
    bad = (b"\xc0\x80", b"\xc1\xbf", b"\xe0\x9f\xbf", b"\xf0\x8f\xbf\xbf",
           b"\xf4\x90\x80\x80", b"\xf7\xbf\xbf\xbf", b"\xff\x80\x80\x80")
    check([], b"".join(s + b"!" for s in bad),
          b"".join(b"0xfffd\n" * len(s) + b"0x21\n" for s in bad))
    for tail in (b"\x80", b"\xc2", b"\xe2\x82", b"\xe0A",
                 b"\xf0", b"\xf0\x90", b"\xf0\x90\x80", b"\xffAB"):
        check([], b"x" + tail, b"0x78\n")

    # Split a four-byte rune at each possible Bio block boundary and
    # exercise a failed decode with three bytes of lookahead to replay.
    for split in (1, 2, 3):
        size = 8192 - split
        check([], b"x" * size + "🌍".encode() + b"\0",
              b"0x78\n" * size + b"0x1f30d\n0x0\n")
    check([], b"x" * 8191 + b"\xff" + "日".encode(),
          b"0x78\n" * 8191 + b"0xfffd\n0x65e5\n")


def exercise_posix(command):
    import os
    import resource
    import select
    import signal
    import socket
    import subprocess
    import tempfile

    # A complete rune must be printed before waiting for more input.
    with subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, bufsize=0) as proc:
        try:
            for prefix, last, expected in (
                (b"", b"\0", b"0x0\n"),
                (b"\xf0\x9f\x8c", b"\x8d", b"0x1f30d\n"),
                (b"\xff\xe6\x97", b"\xa5", b"0xfffd\n0x65e5\n"),
            ):
                if prefix:
                    proc.stdin.write(prefix)
                    assert not select.select([proc.stdout], [], [], 0.05)[0], command
                proc.stdin.write(last)
                actual = b""
                while len(actual) < len(expected):
                    assert select.select([proc.stdout], [], [], 5)[0], command
                    part = os.read(proc.stdout.fileno(), 64)
                    assert part, command
                    actual += part
                assert actual == expected, (command, expected, actual)
            assert proc.communicate(timeout=5) == (b"", b"")
            assert proc.returncode == 0
        finally:
            if proc.poll() is None:
                proc.kill()

    # With default SIGPIPE a broken pipe kills the process. If the
    # caller ignores it, print failures are silent and input continues.
    for restore, status in ((True, -signal.SIGPIPE), (False, 0)):
        reader, writer = os.pipe()
        os.close(reader)
        try:
            result = subprocess.run(command, input=b"abc", stdout=writer,
                                    stderr=subprocess.PIPE, restore_signals=restore, timeout=5)
            assert (result.returncode, result.stderr) == (status, b""), (command, result)
        finally:
            os.close(writer)

    # A short write may leave a partial output line. No error is printed.
    def restrict_output():
        signal.signal(signal.SIGXFSZ, signal.SIG_IGN)
        resource.setrlimit(resource.RLIMIT_FSIZE, (7, 7))

    with tempfile.TemporaryFile() as output:
        result = subprocess.run(command, input=b"abc", stdout=output, stderr=subprocess.PIPE,
                                preexec_fn=restrict_output, timeout=5)
        output.seek(0)
        assert (result.returncode, result.stderr, output.read()) == (0, b"", b"0x61\n0x")

    # Neither a failed descriptor nor an ignored output error changes
    # the exit status. Use the wrong access mode to force EBADF.
    with open(os.devnull, "wb") as unreadable:
        result = subprocess.run(command, stdin=unreadable, capture_output=True, timeout=5)
        assert (result.returncode, result.stdout, result.stderr) == (0, b"", b"")
    with open(os.devnull, "rb") as readonly:
        result = subprocess.run(command, input=b"abc", stdout=readonly,
                                stderr=subprocess.PIPE, timeout=5)
        assert (result.returncode, result.stderr) == (0, b"")

    # A failed read ends the loop like EOF, including after a partial rune.
    reader, writer = os.pipe()
    try:
        os.set_blocking(reader, False)
        os.write(writer, b"A\xe2\x82")
        result = subprocess.run(command, stdin=reader, capture_output=True, timeout=5)
        assert (result.returncode, result.stdout, result.stderr) == (0, b"0x41\n", b"")
    finally:
        os.close(reader)
        os.close(writer)

    # A short refill on a packet socket would discard the end of the
    # second packet. Some platforms cap local datagrams below 8192 bytes.
    try:
        reader, writer = socket.socketpair(type=socket.SOCK_DGRAM)
    except OSError:
        return
    with reader, writer:
        try:
            reader.setblocking(False)
            writer.setblocking(False)
            reader.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 65536)
            writer.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 65536)
            writer.send(b"\xf0\x9f\x8c")
            writer.send(b"\x8d" + b"x" * 8190 + b"!")
        except OSError:
            return
        result = subprocess.run(command, stdin=reader, capture_output=True, timeout=10)
        expected = b"0x1f30d\n" + b"0x78\n" * 8190 + b"0x21\n"
        assert (result.returncode, result.stdout, result.stderr) == (0, expected, b"")
