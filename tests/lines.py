"""Compare Plan 9 line commands with both the dispatcher and command aliases."""
import os
from pathlib import Path
import subprocess
import tempfile


reference = Path(os.environ.get("PLAN9", "../plan9port")).resolve() / "bin"
nine = Path(os.environ.get("NINE", "zig-out/bin/9")).absolute()


def check(command, *args, data=b""):
    def run(*cmd):
        p = subprocess.run([*cmd, *args], input=data, capture_output=True,
                           cwd=directory, timeout=10)
        return p.returncode, p.stdout, p.stderr

    expected = run(reference / command)
    for invocation in ((nine, command), (nine.with_name(command),)):
        actual = run(*invocation)
        if expected != actual:
            raise AssertionError((invocation, args, len(data), expected[0],
                                  actual[0], expected[1][:120], actual[1][:120],
                                  expected[2], actual[2]))


with tempfile.TemporaryDirectory() as directory:
    records = b"a blue\nb blue\nc green\nc green\nc greens\nlast"
    Path(directory, "rows").write_bytes(records)
    for count in ("0", "1", "09", "010", "0x1", "1x", "4294967297"):
        check("uniq", "-c", "-" + count, "rows")
        check("uniq", "-c", "+" + count, data=records)
    for flag in ("+", "+\v1", "+-1", "+2147483648", "+99999999999999999999"):
        check("uniq", "-c", flag, data=records)
    for mode in ("-", "-c", "-d", "-s", "-u"):
        check("uniq", mode, data=b"a\na\x00hidden\nb\nbc\nbd\nd\nd\npartial")
        check("uniq", "-d", mode, "-1", "+1", "rows")
    for size in (7997, 7998, 8191, 8192, 9000):
        check("uniq", "-c", data=b"a\nb\n" + b"x" * size + b"\nc\n")
        check("uniq", "-c", data=b"a\nb\n" + b"x" * size)
    check("uniq", ".")
    check("uniq", "missing")
    check("uniq", "rows", "extra")
    if os.name == "posix":
        check("uniq", os.fsdecode(b"missing\xff"))
        check("uniq", "rows", os.fsdecode(b"extra\x80z"))
        # A full Brdline buffer terminates input while the pipe is still open.
        for command in ((reference / "uniq",), (nine, "uniq"), (nine.with_name("uniq"),)):
            with subprocess.Popen(command, cwd=directory, stdin=subprocess.PIPE,
                                  stdout=subprocess.PIPE) as p:
                p.stdin.write(b"x" * 8192)
                p.stdin.flush()
                assert p.wait(timeout=5) == 0 and p.stdout.read() == b"", command

    Path(directory, "empty").write_bytes(b"")
    Path(directory, "numbers").write_bytes(b"1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n")
    for count in ("0", "-2", "2", "010", "09", "0x2", "2more", "4294967298"):
        check("read", "-n", count, data=records)
        check("read", "-n" + count, "numbers", "rows")
    for count in ("-2147483648", "2147483648", "2147483649"):
        check("read", "-n", count, "numbers", "rows")
    check("read", "-m", "rows", "numbers")
    check("read", "-n2", "empty", "numbers")
    check("read", "rows", "missing")
    for path in (".", "rows/subfile", "missing", "-"):
        check("read", path)

    for mode in ("-1", "-2", "-3", "-1122", "-13", "-23", "-123", "--"):
        check("comm", mode, "numbers", "-", data=b"1\n2\n2\n4\n4\x00x\n8\n9\nlast")
    for path in (".", "rows/subfile", "missing", "empty"):
        check("comm", path, "numbers")
        check("comm", "numbers", path)
    for size in (2046, 2047, 2048, 4096, 8192):
        check("comm", "-", "numbers", data=b"1\n" + b"2" * size + b"3\n4\n")
    for data in (b"a\n\xc3\xa9\n\xf0\x9f\x8c\x8d\n", b"a\xffb\n\x80a\n\xe2\x82\n",
                 b"\xc0\xc1\n\xed\xa0\x80\n\xff\n", b"tail\x80\ntail\xff\n"):
        check("comm", "-", "empty", data=data)
        check("uniq", "-c", data=data)

    # Two input blocks precede this difference in line number mode.
    for name, suffix in (("a", b"\n"), ("b", b"x")):
        Path(directory, name).write_bytes(b"word\n" * 26500 + suffix)
    for mode in ("-l", "-L", "-sl", "--"):
        check("cmp", mode, "a", "b")
        check("cmp", mode, "rows", ".")
        check("cmp", mode, ".", ".")
        check("cmp", mode, "empty", ".")
        check("cmp", mode, "rows/subfile", "empty")
    for offset in ("010", "0x2", "\v3", "-+1", "-1", "9223372036854775807",
                   "18446744073709551616"):
        check("cmp", "-L", "numbers", "rows", offset)
        check("cmp", "-L", "numbers", "rows", "1", offset)

    Path(directory, "spans").write_bytes(b"abcdef\0abcde\0" + b"x" * 69 + b"tailxx\n")
    for path in (".", "missing", "rows/subfile", "-", "empty"):
        check("strings", path)
        check("strings", "spans", path, "spans")
    for rune in (b"A", "€".encode(), "🌍".encode(), b"\xff", b"\x80"):
        check("strings", data=rune * 70 + b"\0abcdef\xe2\x82")
        # A rune or a formatted span can straddle the Bio buffer boundary.
        Path(directory, "long").write_bytes(rune * 8192)
        check("strings", "long", "spans")
    if os.name == "posix":
        check("strings", os.fsdecode(b"missing\xff"), "spans")

    check("unicode", "-t", "100000041", "", "42")
    check("unicode", "0-", "100000041-100000042")
    check("unicode", "10010ffff")
    check("unicode", "10000000000000041")
    check("unicode", "--", "-0")
    check("unicode", "0x")
    check("unicode", "-n", "A日🌍")
    if os.name == "posix":
        for suffix in (b"\xff", b"\x80a", b"\xf0\x90"):
            check("unicode", b"41" + suffix)
            check("unicode", b"41-42" + suffix)
            check("unicode", "-n", b"A\xc2\x80" + suffix)

        import resource
        import signal

        def limit_output():
            signal.signal(signal.SIGXFSZ, signal.SIG_IGN)
            resource.setrlimit(resource.RLIMIT_FSIZE, (2, 2))

        def short_write(cmd, args):
            with tempfile.TemporaryFile(dir=directory) as dest:
                p = subprocess.run([*cmd, *args], cwd=directory, stdout=dest,
                                   stderr=subprocess.PIPE, preexec_fn=limit_output, timeout=10)
                dest.seek(0)
                return p.returncode, dest.read(), p.stderr

        commands = ((reference / "strings",), (nine, "strings"), (nine.with_name("strings"),))
        for args in (("spans",), ("long",), ("long", "missing", "spans")):
            expected = short_write(commands[0], args)
            for cmd in commands[1:]:
                assert short_write(cmd, args) == expected, (cmd, args)

        if Path("/dev/stdin").exists():
            import select

            def live(cmd):
                with subprocess.Popen([*cmd, "/dev/stdin", "empty"], cwd=directory,
                                      stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                      stderr=subprocess.PIPE, bufsize=0) as p:
                    def read_exact(n):
                        data = bytearray()
                        while len(data) < n:
                            assert select.select([p.stdout], [], [], 5)[0], cmd
                            part = p.stdout.read(n - len(data))
                            assert part, cmd
                            data.extend(part)
                        return bytes(data)

                    try:
                        # The title is printed before opening the input.
                        assert read_exact(12) == b"/dev/stdin:\n", cmd
                        block = ("日" * 2730 + "ab").encode()
                        assert p.stdin.write(block) == len(block)
                        # The next rune straddles the 8192-byte boundary.
                        first = read_exact(8191)
                        tail, errors = p.communicate(timeout=5)
                        return first, tail, errors, p.returncode
                    finally:
                        p.kill()
                        p.wait()

            expected = live(commands[0])
            for cmd in commands[1:]:
                assert live(cmd) == expected, cmd

    if os.name == "posix":
        import select

        check("read", os.fsdecode(b"missing\xff"))
        bad = os.fsdecode(b"dir\x80z")
        Path(directory, bad).mkdir()
        check("read", bad)

        commands = ((reference / "read",), (nine, "read"), (nine.with_name("read"),))
        for args in (("rows",), ("-m", "rows"), ("-n2", "rows", "numbers")):
            expected = short_write(commands[0], args)
            for cmd in commands[1:]:
                assert short_write(cmd, args) == expected, (cmd, args)

        for cmd in commands:
            # An unfinished line larger than stdout's buffer stays private
            # until the newline arrives, even while the pipe remains open.
            with subprocess.Popen([*cmd, "-m"], stdin=subprocess.PIPE,
                                  stdout=subprocess.PIPE, stderr=subprocess.PIPE) as p:
                try:
                    block = b"x" * 9000
                    p.stdin.write(block)
                    p.stdin.flush()
                    assert not select.select([p.stdout], [], [], 0.2)[0], cmd
                    out, err = p.communicate(b"\ntail", timeout=10)
                    assert (p.returncode, out, err) == (1, block + b"\ntail", b""), cmd
                finally:
                    p.kill()
                    p.wait()

            if Path("/dev/stdin").exists():
                # A second invocation sharing the input must see line two.
                r, w = os.pipe()
                try:
                    os.write(w, b"first\nsecond\n")
                    p = subprocess.run([*cmd, "/dev/stdin"], stdin=r, capture_output=True,
                                       timeout=10)
                    assert (p.returncode, p.stdout, p.stderr) == (0, b"first\n", b""), cmd
                    assert select.select([r], [], [], 1)[0] and os.read(r, 20) == b"second\n", cmd
                finally:
                    os.close(w)
                    os.close(r)

        for name, args in (("cmp", ("-l", "rows", "numbers")),
                           ("comm", ("numbers", "rows"))):
            ports = ((nine, name), (nine.with_name(name),))
            expected = short_write((reference / name,), args)
            for cmd in ports:
                assert short_write(cmd, args) == expected, cmd
            check(name, "", "rows")
            check(name, os.fsdecode(b"absent\xff"), "rows")
        bad_name = os.fsdecode(b"bad\xff")
        Path(directory, bad_name).write_bytes(b"a")
        check("cmp", bad_name, "rows")
        check("cmp", bad_name, "numbers")

        if Path("/dev/fd/0").exists():
            # Each '-' opens a distinct Biobuf. A regular file is shared
            # on BSD but reopening /dev/fd/0 resets its position on Linux.
            def duplicate(cmd):
                with Path(directory, "shared").open("rb") as f:
                    p = subprocess.run([*cmd, "-", "-"], stdin=f, cwd=directory,
                                       capture_output=True, timeout=10)
                    return p.returncode, p.stdout, p.stderr

            Path(directory, "shared").write_bytes(b"a\n" * 4096 + b"b\n" * 4096)
            expected = duplicate((reference / "comm",))
            for cmd in ((nine, "comm"), (nine.with_name("comm"),)):
                assert duplicate(cmd) == expected, cmd

            def live_compare(cmd, args, data):
                with subprocess.Popen([*cmd, *args], cwd=directory, stdin=subprocess.PIPE,
                                      stdout=subprocess.PIPE, stderr=subprocess.PIPE) as p:
                    try:
                        p.stdin.write(data)
                        p.stdin.flush()
                        assert select.select([p.stdout], [], [], 5)[0], cmd
                        first = p.stdout.readline()
                        tail, err = p.communicate(timeout=10)
                        return first, tail, err, p.returncode
                    finally:
                        p.kill()
                        p.wait()

            for name, args, data in (("cmp", ("-l", "numbers", "/dev/fd/0"), b"2\n"),
                                     ("comm", ("-", "empty"), b"alpha\n")):
                expected = live_compare((reference / name,), args, data)
                for cmd in ((nine, name), (nine.with_name(name),)):
                    assert live_compare(cmd, args, data) == expected, cmd

            # cmp -L counts the full remaining left buffer even after a
            # short read on the right. Synchronize on the first pipe read.
            import time

            def split_compare(cmd):
                r, w = os.pipe()
                try:
                    os.write(w, b"1\n")
                    with subprocess.Popen([*cmd, "-L", "numbers", "/dev/fd/0"], stdin=r,
                                          cwd=directory, stdout=subprocess.PIPE,
                                          stderr=subprocess.PIPE) as p:
                        try:
                            deadline = time.monotonic() + 5
                            while select.select([r], [], [], 0)[0]:
                                assert p.poll() is None and time.monotonic() < deadline, cmd
                                time.sleep(0.01)
                            os.write(w, b"x\n")
                            out, err = p.communicate(timeout=5)
                            return out, err, p.returncode
                        finally:
                            p.kill()
                            p.wait()
                finally:
                    os.close(r)
                    os.close(w)

            expected = split_compare((reference / "cmp",))
            for cmd in ((nine, "cmp"), (nine.with_name("cmp"),)):
                assert split_compare(cmd) == expected, cmd

        # Bprint flushes before a rune that would straddle blocks. The
        # next group must be present to make uniq emit the previous one.
        def live_uniq(cmd, data):
            with subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                  stderr=subprocess.PIPE, bufsize=0) as p:
                try:
                    assert p.stdin.write(data) == len(data)
                    first = bytearray()
                    while len(first) < 8191:
                        assert select.select([p.stdout], [], [], 5)[0], cmd
                        part = p.stdout.read(8191 - len(first))
                        assert part, cmd
                        first.extend(part)
                    assert not select.select([p.stdout], [], [], 0.1)[0], cmd
                    tail, err = p.communicate(timeout=5)
                    return bytes(first), tail, err, p.returncode
                finally:
                    p.kill()
                    p.wait()

        ports = ((nine, "uniq"), (nine.with_name("uniq"),))
        prefix = b"a" * 7996 + b"\n" + b"b" * 193 + b"\n"
        for rune in ("é", "日", "🌍"):
            data = prefix + rune.encode() + b"last\nnext\n"
            expected = live_uniq((reference / "uniq",), data)
            for cmd in ports:
                assert live_uniq(cmd, data) == expected, cmd

        # A failed output block must not hide a later oversized record.
        for data in (b"one\n", prefix * 2, prefix * 2 + b"x" * 7998 + b"\n"):
            Path(directory, "groups").write_bytes(data)
            args = ("-c", "groups")
            expected = short_write((reference / "uniq",), args)
            for cmd in ports:
                assert short_write(cmd, args) == expected, cmd
