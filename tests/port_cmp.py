"""Compare binary files, operand parsing, stream timing and cmp diagnostics."""


def exercise(check):
    usage = b"Usage: cmp [-lsL] file1 file2 [offset1 [offset2] ]\n"
    files = {"a": b"A\n\x00\n\x80\xff", "b": b"A\n\xff\n\x7f\xff",
             "short": b"A\n", "empty": b"", "-": b"A\n", "-L": b"A\n"}
    for args in ([], ["a"], ["-"], ["-s"], ["-s", "a"], ["-q"], ["-sλ"],
                 ["--bad", "a", "b"], ["a", "b", "0", "0", "extra"],
                 ["-s", "a", "b", "0", "0", "extra"]):
        check(args, b"", b"", status=1, stderr=usage, files=files)

    # A dash is an ordinary file, and only leading operands parse as options.
    for args in (["a", "a"], ["empty", "empty"], ["-sLl", "a", "a"],
                 ["--", "-L", "-"], ["-", "-L"], ["a", "a", "-s"]):
        check(args, b"not used", b"", files=files)
    check(["a", "b"], b"", b"a b differ: char 3\n", status=1, files=files)
    check(["-L", "a", "b"], b"", b"a b differ: char 3 line 2\n", status=1, files=files)
    for options in (["-s"], ["-sl"], ["-L", "-s"], ["-Lsll"]):
        for second in ("b", "short", "absent"):
            check([*options, "a", second], b"", b"", status=1, files=files)
    # Listing all differences succeeds for equal lengths.
    for options in (["-l"], ["-Ll"], ["-l", "-l", "-L", "--"]):
        check([*options, "a", "b"], b"", b"     3 0x00 0xff\n     5 0x80 0x7f\n", files=files)
    for args in (["short", "a"], ["-l", "a", "short"], ["-L", "a", "short"]):
        check(args, b"", b"EOF on short\n", status=1, files=files)
    check(["-l", "a", "b", "1", "2"], b"",
          b"     1 0x0a 0xff\n     2 0x00 0x0a\n     3 0x0a 0x7f\n     4 0x80 0xff\nEOF on b\n",
          status=1, files=files)
    check(["λ", "猫"], b"", "λ 猫 differ: char 1\n".encode(),
          status=1, files={"λ": b"a", "猫": b"b"})

    # Files open in order before offsets are processed and before the
    # final surplus-operand check. -s also suppresses open and seek errors.
    for args in (["absent", "missing"], ["a", "absent", "-1", "0", "extra"]):
        check(args, b"", b"", status=1, stderr=b"absent: No such file or directory\n", files=files)
    check(["", "a"], b"", b"", status=1, stderr=b"No such file or directory\n", files=files)
    for offset in ("-1", "-0x1", "-077", "-999999999999999999999999"):
        for i, args in enumerate(([offset], ["0", offset]), 1):
            check(["a", "b", *args], b"", b"", status=1, files=files,
                  stderr=f"cmp: seek by offset{i}: Invalid argument\n".encode())
            check(["-s", "a", "b", *args], b"", b"", status=1, files=files)
    check(["a", "b", "-1", "0", "extra"], b"", b"", status=1, files=files,
          stderr=b"cmp: seek by offset1: Invalid argument\n")

    # strtoll accepts base-zero prefixes and ignores the unparsed tail.
    offset_files = {"a": b"01234567abc", "b": b"abc"}
    for value in ("8", "+8", "\t\v +010tail", "0x8", "0X08junk", "8.5"):
        check(["a", "b", value], b"", b"", files=offset_files)
        check(["b", "a", "0", value], b"", b"", files=offset_files)
    for value in ("", "-0", "08", "garbage", "-+1", "0x"):
        check(["a", "a", value], b"", b"", files=offset_files)
    check(["a", "b", "99", "101"], b"", b"", files=offset_files)
    check(["-L", "a", "b", "2", "1"], b"", b"a b differ: char 1 line 2\n",
          status=1, files={"a": b"x\n\n", "b": b"xa"})

    # A differing LF is included in the line count only on the left.
    for size in (65535, 65536, 65537, 131072, 999999):
        prefix = b"\n" * size
        pair = {"a": prefix + b"\n", "b": prefix + b"x"}
        check(["-L", "a", "b"], b"", f"a b differ: char {size+1} line {size+2}\n".encode(),
              status=1, files=pair)
        check(["-L", "b", "a"], b"", f"b a differ: char {size+1} line {size+1}\n".encode(),
              status=1, files=pair)
        check(["-l", "a", "b"], b"", f"{size+1:6d} 0x0a 0x78\n".encode(), files=pair)


def exercise_posix(command):
    import errno
    import os
    from pathlib import Path
    import resource
    import select
    import signal
    import socket
    import subprocess
    import tempfile
    import time

    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory)
        (root / "a").write_bytes(b"1\n2\n3\n")
        (root / "b").write_bytes(b"1\nX\n3\n")
        (root / "empty").touch()
        (root / "link").symlink_to("a")
        (root / "loop").symlink_to("loop")

        def run(*args, stdout=subprocess.PIPE, **kwargs):
            return subprocess.run([*command, *args], cwd=root, timeout=10,
                                  stdout=stdout, stderr=subprocess.PIPE, **kwargs)

        def check(*args, status=0, out=b"", err=b"", **kwargs):
            p = run(*args, **kwargs)
            assert (p.returncode, p.stdout, p.stderr) == (status, out, err), (command, args, p)

        check("link", "a")
        for name in ("a/child", "loop", "x" * 300, os.fsdecode(b"bad\xff")):
            try:
                fd = os.open(root / name, os.O_RDONLY)
            except OSError as exc:
                check(name, "a", status=1, err=os.fsencode(name + ": " + exc.strerror + "\n"))
            else:
                os.close(fd)
        # perror preserves raw names, while print uses lib9's %s.
        bad = os.fsdecode(b"bad\xff")
        try:
            (root / bad).write_bytes(b"B")
        except OSError as exc:
            # Filesystems such as APFS reject invalid UTF-8 on creation.
            if exc.errno not in (errno.EINVAL, errno.EILSEQ):
                raise
        else:
            check(bad, "a", status=1, out=b"bad a differ: char 1\n")
            check(bad, "empty", status=1, out=b"EOF on empty\n")

        # cmp compares signed read counts, so failed reads compare equal
        # to each other but sort before a successful read of zero bytes.
        check(".", ".")
        check(".", "empty", "-1", status=1, out=b"EOF on .\n")
        check("empty", ".", status=1, out=b"EOF on .\n")
        if os.uname().sysname == "OpenBSD":
            for offset in ("9223372036854710272", "9223372036854775807", "18446744073709551616"):
                check("a", "empty", offset, status=1, out=b"EOF on a\n")
                check("/dev/null", "empty", offset)
            check("a", "empty", "9223372036854710271")
            check("/dev/fd/0", "empty", preexec_fn=lambda: os.close(0), status=1,
                  err=b"/dev/fd/0: Bad file descriptor\n")

        if Path("/dev/fd/0").parent.exists():
            for offset in ("0", "-1"):
                check("a", "/dev/fd/0", "0", offset, input=b"x", status=1,
                      err=b"cmp: seek by offset2: Illegal seek\n")
            # A short right read counts the entire left buffer first.
            reader, writer = os.pipe()
            try:
                os.write(writer, b"1\n")
                with subprocess.Popen([*command, "-L", "a", "/dev/fd/0"], cwd=root,
                                      stdin=reader, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as p:
                    try:
                        deadline = time.monotonic() + 5
                        while select.select([reader], [], [], 0)[0]:
                            assert p.poll() is None and time.monotonic() < deadline, command
                            time.sleep(0.01)
                        os.write(writer, b"x")
                        assert p.communicate(timeout=5) == (b"a /dev/fd/0 differ: char 3 line 4\n", b"")
                        assert p.returncode == 1
                    finally:
                        p.kill()
                        p.wait()
            finally:
                os.close(reader)
                os.close(writer)

            with subprocess.Popen([*command, "-l", "a", "/dev/fd/0"], cwd=root, stdin=subprocess.PIPE,
                                  stdout=subprocess.PIPE, stderr=subprocess.PIPE) as p:
                try:
                    p.stdin.write(b"2")
                    p.stdin.flush()
                    assert select.select([p.stdout], [], [], 5)[0], command
                    assert p.stdout.readline() == b"     1 0x31 0x32\n"
                    assert p.communicate(timeout=5) == (b"EOF on /dev/fd/0\n", b"")
                    assert p.returncode == 1
                finally:
                    p.kill()
                    p.wait()

        # Observe the two distinct print calls and the 256-byte buffer.
        name = "./" * 127 + "a"
        reader, writer = socket.socketpair(socket.AF_UNIX, socket.SOCK_DGRAM)
        with reader, writer:
            reader.settimeout(5)
            p = run("-L", name, "b", stdout=writer)
            assert (p.returncode, p.stderr) == (1, b""), command
            for expected in (name.encode() + b" ", b"b differ: char 3", b" line 2\n"):
                assert reader.recv(1024) == expected, command

        def short_limit():
            signal.signal(signal.SIGXFSZ, signal.SIG_IGN)
            resource.setrlimit(resource.RLIMIT_FSIZE, (3, 3))

        with tempfile.TemporaryFile(dir=root) as dest:
            p = run("-l", "a", "b", stdout=dest, preexec_fn=short_limit)
            dest.seek(0)
            assert (p.returncode, dest.read(), p.stderr) == (0, b"   ", b""), command
        reader, writer = os.pipe()
        os.close(reader)
        try:
            for restore, status in ((True, -signal.SIGPIPE), (False, 0)):
                p = run("-l", "a", "b", stdout=writer, restore_signals=restore)
                assert (p.returncode, p.stderr) == (status, b""), command
        finally:
            os.close(writer)
