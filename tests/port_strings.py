"""Byte-for-byte fixtures for plan9port strings and its two output buffers."""
from pathlib import Path
import os
import subprocess
import tempfile


def line(offset, data, continued=False):
    return f"{offset:8d}: ".encode() + data + (b" ...\n" if continued else b"\n")


def exercise(check):
    for data in (b"", b"abcde", b"12345\x00ABCDE\n", b"\x1a" * 8192):
        check([], data, b"")
    # Zero is the unset start sentinel. A span at the beginning therefore
    # reports the byte offset of its second rune, even after a wide rune.
    for ch in ("x", "¡", "λ", "日", "🌍", "\ud800", "\uffff", "\U0010ffff"):
        rune = ch.encode("utf-8", "surrogatepass")
        check([], rune * 6, line(len(rune), rune * 6))
        check([], b"\0" + rune * 6 + b"\n012345",
              line(1, rune * 6) + line(2 + 6 * len(rune), b"012345"))
    check([], b" ~~   \x7fabcdef\t123456\r\n", line(1, b" ~~   ") + line(7, b"abcdef") + line(14, b"123456"))
    check([], b"\xc2\xa0abcdef\xc2\x9fghijkl", line(2, b"abcdef") + line(10, b"ghijkl"))
    # All C0 and C1 controls, DEL and NBSP break a span.
    separators = [*range(32), *range(127, 161)]
    check([], b"".join(b"abc" + chr(c).encode() + b"def\0" for c in separators), b"")

    # The 69th rune causes immediate emission with an ellipsis, even at EOF.
    for count in (68, 69, 70, 74, 75, 137, 138, 144):
        rune = "日".encode()
        blocks, tail = divmod(count, 69)
        expected = b"".join(line(max(1, i * 69) * 3, rune * 69, True) for i in range(blocks))
        if tail >= 6:
            expected += line(max(1, blocks * 69) * 3, rune * tail)
        check([], rune * count, expected)

    # Only complete fullrune probes yield Runeerror. A partial tail never
    # terminates the preceding valid span with a replacement character.
    bad = "\ufffd".encode()
    for tail in (b"\x80", b"\xc2", b"\xe2\x82", b"\xffxy", b"\xf0\x90\x80"):
        check([], b"abcdef" + tail, line(1, b"abcdef"))
    check([], b"\xff" * 9, line(1, bad * 6))
    check([], b"abcde\xffabc\0okdata", line(1, b"abcde" + bad + b"abc") + line(10, b"okdata"))
    check([], b"\xf4\x90\x80\x80\xc0\xafabc", line(1, bad * 6 + b"abc"))
    for split in (1, 2, 3):
        start = 8192 - split
        data = "🌍abcde".encode()
        check([], b"\0" * start + data + b"\0abcdef", line(start, data) + line(start + 10, b"abcdef"))
    check([], b"\0" * 8191 + b"\xff" + "日abcd".encode(), line(8191, bad + "日abcd".encode()))

    # There are no options. Every operand, including '-' and '--', is a path.
    names = ["-", "--", "-n", "two words λ"]
    files = {name: b"string" + bytes([65 + i]) for i, name in enumerate(names)}
    check(["-"], b"unused", line(1, b"stringA"), files=files)
    check(names, b"unused", b"".join(name.encode() + b":\n" for name in names)
          + b"".join(line(1, data) for data in files.values()), files=files)
    missing = b"open: No such file or directory\n"
    check(["missing"], b"unused", b"", stderr=missing)
    check([""], b"", b"", stderr=missing)
    check([".", "one", "missing", "one"], b"", b".:\none:\nmissing:\none:\n" + line(1, b"abcdef") * 2,
          stderr=missing, files={"one": b"abcdef"})
    check(["first", "second"], b"", b"first:\nsecond:\n", files={"first": b"abc", "second": b"def"})

    # The next four-byte rune does not fit in the remaining Bio buffer.
    # Only complete runes precede the second file's unbuffered title.
    rune = "🌍".encode()
    data = rune * (69 * 31)
    spans = b"".join(line(max(1, i * 69) * 4, rune * 69, True) for i in range(31))
    cut = 8192
    while spans[cut] & 0xc0 == 0x80:
        cut -= 1
    check(["long", "empty"], b"", b"long:\n" + spans[:cut] + b"empty:\n" + spans[cut:],
          files={"long": data, "empty": b""})


def exercise_posix(command):
    import resource
    import select
    import signal
    import socket

    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        (root / "one").write_bytes(b"abcdef\0ghijkl")
        (root / "empty").touch()
        (root / "link").symlink_to("one")
        (root / "loop").symlink_to("loop")
        content = line(1, b"abcdef") + line(7, b"ghijkl")

        def run(*args, stdout=subprocess.PIPE, **kwargs):
            return subprocess.run([*command, *args], cwd=root, stdout=stdout,
                                  stderr=subprocess.PIPE, timeout=10, **kwargs)

        def expect(*args, output=b"", diagnostic=b"", **kwargs):
            p = run(*args, **kwargs)
            assert (p.returncode, p.stdout, p.stderr) == (0, output, diagnostic), p

        expect("link", output=content)
        expect(b"bad\xff", b"bad\x80abc", "one", output=b"bad:\nbad\xef\xbf\xbdabc:\none:\n" + content,
               diagnostic=b"open: No such file or directory\n" * 2)
        for name in ("one/child", "loop", "/dev/fd/9", "x" * 5000):
            try:
                fd = os.open(root / name, os.O_RDONLY)
            except OSError as exc:
                expect(name, diagnostic=b"open: " + os.fsencode(exc.strerror) + b"\n")
            else:
                os.close(fd)
        if os.uname().sysname == "OpenBSD":
            expect(preexec_fn=lambda: os.close(0), diagnostic=b"open: Bad file descriptor\n")

            # The reopened pipe shares O_NONBLOCK. EAGAIN while completing
            # a rune must still emit the six preceding printable characters.
            r, w = os.pipe()
            try:
                os.set_blocking(r, False)
                os.write(w, b"abcdef\xe2\x82")
                expect(stdin=r, output=line(1, b"abcdef"))
            finally:
                os.close(r)
                os.close(w)

        # Linux reopens a regular file at offset zero. BSD duplicates fd 0.
        with (root / "one").open("rb", buffering=0) as source:
            with open(f"/dev/fd/{source.fileno()}", "rb", buffering=0) as other:
                other.read(1)
                shared = source.tell() == 1
            source.seek(7)
            expect(stdin=source, output=line(1, b"ghijkl") if shared else content)
            assert source.tell() == (13 if shared else 7), command

        # vfprint uses a 256-byte block and backs up to a rune boundary.
        reader, writer = socket.socketpair(socket.AF_UNIX, socket.SOCK_DGRAM)
        with reader, writer:
            reader.settimeout(5)
            p = run("x" * 255 + "λ", "empty", stdout=writer)
            assert p.returncode == 0 and p.stderr.startswith(b"open: "), p
            assert reader.recv(512) == b"x" * 255, command
            assert reader.recv(512) == "λ:\n".encode(), command
            assert reader.recv(512) == b"empty:\n", command

        # Title before open, then a Bio flush while the pipe stays open.
        with subprocess.Popen([*command, "/dev/stdin", "empty"], cwd=root, stdin=subprocess.PIPE,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, bufsize=0) as p:
            def receive(size):
                data = bytearray()
                while len(data) < size:
                    assert select.select([p.stdout], [], [], 5)[0], command
                    chunk = p.stdout.read(size - len(data))
                    assert chunk, command
                    data.extend(chunk)
                return bytes(data)

            try:
                assert receive(12) == b"/dev/stdin:\n", command
                rune = "日".encode()
                data = rune * 2730 + b"ab"
                assert p.stdin.write(data) == len(data)
                spans = b"".join(line(max(1, i * 69) * 3, rune * 69, True) for i in range(39))
                spans += line(39 * 69 * 3, rune * 39 + b"ab")
                assert receive(8191) == spans[:8191], command
                assert p.communicate(timeout=10) == (b"empty:\n" + spans[8191:], b""), command
                assert p.returncode == 0, command
            finally:
                if p.poll() is None:
                    p.kill()

        def limit_output():
            signal.signal(signal.SIGXFSZ, signal.SIG_IGN)
            resource.setrlimit(resource.RLIMIT_FSIZE, (2, 2))

        with tempfile.TemporaryFile() as dest:
            p = run("one", stdout=dest, preexec_fn=limit_output)
            dest.seek(0)
            assert (p.returncode, dest.read(), p.stderr) == (0, b"  ", b""), p
        with open(os.devnull, "rb") as dest:
            expect("one", "missing", stdout=dest, output=None, diagnostic=b"open: No such file or directory\n")
        r, w = os.pipe()
        os.close(r)
        with os.fdopen(w, "wb") as broken:
            for args in (["one"], ["missing", "one"]):
                p = run(*args, stdout=broken)
                assert (p.returncode, p.stderr) == (-signal.SIGPIPE, b""), p
            expect("missing", "one", stdout=broken, restore_signals=False, output=None,
                   diagnostic=b"open: No such file or directory\n")
