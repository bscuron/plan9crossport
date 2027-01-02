"""read.c fixtures checked against the pinned plan9port executable."""
import errno
import os
from pathlib import Path
import subprocess
import tempfile


def exercise(check):
    usage = b"usage: read [-m] [-n nlines] [files...]\n"
    for args in (["-n"], ["-mn"], ["-x"], ["-mmx"], ["-λ"], ["--help"], ["-n2", "-n"]):
        check(args, b"ignored\n", b"", status=1, stderr=usage)

    data = b"one\ntwo\nlast"
    for args in ([], ["--"], ["-n0"], ["-n-1"], ["-n", ""], ["-n", "bad"],
                 ["-n", "-m"], ["-n", "--"], ["-n09"], ["-n1m"], ["-n3", "-n1"],
                 ["-n", "  -5"], ["-n9223372036854775808"], ["-n-9223372036854775809"]):
        check(args, data, b"one\n")
    for args in (["-n2"], ["-n", "2"], ["-n0x2"], ["-n02"], ["-n", " \t+2more"],
                 ["-n4294967298"], ["-n-4294967294"], ["-n1", "-n2", "--"]):
        check(args, data, b"one\ntwo\n")
    check(["-n010"], b"x\n" * 10, b"x\n" * 8)
    check(["-n3"], data, data)
    check(["-n3"], data + b"\n", data + b"\n")
    # A zero-byte line read sets the failure status, even after successful
    # output. An unterminated non-empty final line counts as a whole line.
    for args in ([], ["-n2"], ["-m"]):
        check(args, b"", b"", status=1)
    for args in (["-m"], ["-mm"], ["-mn1"], ["-n2", "-m"], ["-m", "-n", "-1"],
                 ["-n4"], ["-n2147483648"], ["-n-2147483648"]):
        check(args, data, data, status=1)
    check(["-m"], data + b"\n", data + b"\n", status=1)
    check([], b"\nnext\n", b"\n")
    check([], b"no newline", b"no newline")
    binary = b"\x00\x1a\xff\x80\r\n\r\x00\xe2\x82"
    check(["-n2"], binary, binary)
    for size in (1023, 1024, 1025, 8191, 8192, 8193, 32769):
        line = b"x" * size + b"\n"
        check([], line + b"tail", line)
    check(["-n2"], b"\n" + b"z" * 16385, b"\n" + b"z" * 16385)

    files = {"a": b"a1\na2\na3\n", "b": b"b1\nb2\n", "c": b"c1", "empty": b"",
             "-": b"dash\n", "-m": b"literal\nnext\n", "two words λ": binary}
    # The count is global. A file that exhausts it leaves the next file
    # entitled to exactly one line. Reaching EOF does not decrement it.
    for args, expected, status in (
        (["a", "b", "c"], b"a1\nb1\nc1", 0),
        (["a", "a"], b"a1\na1\n", 0),
        (["-n2", "a", "b"], b"a1\na2\nb1\n", 0),
        (["-n3", "c", "b", "a"], b"c1b1\nb2\na1\n", 1),
        (["-n2", "empty", "b"], files["b"], 1),
        (["a", "empty", "b"], b"a1\nb1\n", 1),
        (["-m", "empty", "c", "b"], b"c1" + files["b"], 1),
        (["a", "-m"], b"a1\nliteral\n", 0),
        (["--", "-m"], b"literal\n", 0),
        (["-", "-m"], b"dash\nliteral\n", 0),
        (["-n2", "two words λ"], binary, 0),
    ):
        check(args, data, expected, status=status, files=files)
    for name in ("", "missing", "missing λ"):
        check([name, "b"], data, b"", status=1, files=files,
              stderr=f"read: can't open {name}: No such file or directory\n".encode())
    check(["-m", "b", "missing", "a"], data, files["b"], status=1, files=files,
          stderr=b"read: can't open missing: No such file or directory\n")
    check(["a", ".", "b"], data, b"a1\n", status=1, files=files,
          stderr=b"read: error reading .: Is a directory\n")


def exercise_posix(command):
    import resource
    import select
    import signal
    import socket

    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        (root / "a").write_bytes(b"first\nsecond\n")
        (root / "link").symlink_to("a")
        (root / "loop").symlink_to("loop")

        def run(*args, status=0, stdout=b"", stderr=b"", dest=subprocess.PIPE, **kwargs):
            result = subprocess.run([*command, *args], cwd=root, timeout=10, stdout=dest,
                                    stderr=subprocess.PIPE, **kwargs)
            assert (result.returncode, result.stdout, result.stderr) == (
                status, stdout if dest == subprocess.PIPE else None, stderr), (command, args, result)

        run("link", stdout=b"first\n")
        for name in ("loop", "a/b", "z" * 300, "/dev/fd/9", os.fsdecode(b"bad\xff")):
            try:
                fd = os.open(root / name, os.O_RDONLY)
            except OSError as exc:
                shown = os.fsencode(name).removesuffix(b"\xff")
                run(name, status=1, stderr=b"read: can't open " + shown + b": " + os.fsencode(exc.strerror) + b"\n")
            else:
                os.close(fd)

        # The parent can continue reading immediately after the selected line.
        with (root / "a").open("rb", buffering=0) as source:
            run(stdin=source, stdout=b"first\n")
            assert source.read() == b"second\n", command
        for args in ([], ["/dev/stdin"], ["-n2"]):
            r, w = os.pipe()
            with os.fdopen(r, "rb", buffering=0) as source, os.fdopen(w, "wb", buffering=0) as send:
                send.write(b"a\nb\nc\n")
                count = 2 if args == ["-n2"] else 1
                run(*args, stdin=source, stdout=b"a\nb\n"[:2 * count])
                send.close()
                assert source.read() == b"a\nb\nc\n"[2 * count:], command

        # Release a complete line while input is still open. An incomplete
        # line must stay private even across many allocation boundaries.
        with subprocess.Popen([*command, "-m"], cwd=root, stdin=subprocess.PIPE,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, bufsize=0) as p:
            try:
                p.stdin.write(b"now\n")
                assert select.select([p.stdout], [], [], 5)[0], command
                assert p.stdout.readline() == b"now\n", command
                partial = b"x" * 12289
                p.stdin.write(partial)
                assert not select.select([p.stdout], [], [], 0.1)[0], command
                assert p.communicate(timeout=5) == (partial, b"") and p.returncode == 1, command
            finally:
                p.kill()
                p.wait()

        # A nonblocking read error discards the current partial record.
        r, w = os.pipe()
        with os.fdopen(r, "rb", buffering=0) as source, os.fdopen(w, "wb", buffering=0) as send:
            os.set_blocking(r, False)
            send.write(b"ok\n" + b"x" * 1025)
            run("-m", stdin=source, status=1, stdout=b"ok\n",
                stderr=b"read: error reading <stdin>: " + os.fsencode(os.strerror(errno.EAGAIN)) + b"\n")
        run(preexec_fn=lambda: os.close(0), status=1,
            stderr=b"read: error reading <stdin>: Bad file descriptor\n")
        with open(os.devnull, "wb") as source:
            run(stdin=source, status=1, stderr=b"read: error reading <stdin>: Bad file descriptor\n")

        # Datagram boundaries expose both the one-byte reads under -m and
        # the single write of each complete line.
        recv, send = socket.socketpair(socket.AF_UNIX, socket.SOCK_DGRAM)
        with recv, send:
            recv.setblocking(False)
            for message in (b"abc", b"\nrest", b"xy", b"\n"):
                send.send(message)
            run("-m", stdin=recv, stdout=b"a\nx\n", status=1,
                stderr=b"read: error reading <stdin>: " + os.fsencode(os.strerror(errno.EAGAIN)) + b"\n")
        recv, send = socket.socketpair(socket.AF_UNIX, socket.SOCK_DGRAM)
        with recv, send:
            recv.settimeout(5)
            line = b"a" * 1025 + b"\n"
            run("-m", input=line + b"last", dest=send, status=1)
            assert recv.recv(2048) == line and recv.recv(2048) == b"last", command

        def limit():
            signal.signal(signal.SIGXFSZ, signal.SIG_IGN)
            resource.setrlimit(resource.RLIMIT_FSIZE, (3, 3))

        with tempfile.TemporaryFile(dir=root) as dest:
            run("a", dest=dest, preexec_fn=limit)
            dest.seek(0)
            assert dest.read() == b"fir", command
        with open(os.devnull, "rb") as dest:
            run("a", dest=dest)
            run("-m", "a", status=1, dest=dest)
        r, w = os.pipe()
        os.close(r)
        with os.fdopen(w, "wb") as dest:
            run("a", dest=dest, status=-signal.SIGPIPE)
            run("a", dest=dest, restore_signals=False)
