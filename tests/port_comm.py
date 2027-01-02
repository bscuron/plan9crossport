"""Expected bytes checked against the pinned plan9port comm."""
import os
from pathlib import Path
import subprocess
import tempfile


def exercise(check):
    usage = b"usage: comm [-123] file1 file2\n"
    for args in ([], ["one"], ["-"], ["-123", "one"], ["-4", "a", "b"],
                 ["-12x", "a", "b"], ["-λ", "a", "b"], ["--help"]):
        check(args, b"", b"", status=1, stderr=usage)

    # The third column moves left once per distinct suppressed column.
    files = {"a": b"a\nc\ne\n", "b": b"b\nc\nd\n"}
    for options, expected in (
        ([], b"a\n\tb\n\t\tc\n\td\ne\n"),
        (["-1"], b"b\n\tc\nd\n"),
        (["-2"], b"a\n\tc\ne\n"),
        (["-3"], b"a\n\tb\n\td\ne\n"),
        (["-12"], b"c\n"),
        (["-13"], b"b\nd\n"),
        (["-23"], b"a\ne\n"),
        (["-123"], b""),
        (["-22", "-121", "-1"], b"c\n"),
        (["-33", "-131", "--"], b"b\nd\n"),
    ):
        check([*options, "a", "b"], b"", expected, files=files)

    # Options end at the first operand or --. Surplus operands are ignored.
    check(["--", "-12", "b", "absent"], b"", b"a\n\tb\n", files={"-12": b"a\n", "b": b"b\n"})
    check(["-", "-3", "-4"], b"same\n", b"\t\tsame\n", files={"-3": b"same\n"})
    check(["-", "-"], b"one\ntwo\n", b"one\ntwo\n")
    check(["-", "b"], b"", b"\tb\n\tc\n\td\n", files=files)
    check(["a", "-"], b"", files["a"], files=files)
    check(["a", "a"], b"", b"\t\ta\n\t\tc\n\t\te\n", files=files)
    check(["-", "empty"], b"", b"", files={"empty": b""})
    check(["a", "-"], b"a\na\nb\nc\nc\nc\n", b"\t\ta\n\ta\n\tb\n\t\tc\n\tc\n\tc\ne\n", files=files)
    check(["-", "a"], b"a\na\nc\nc\ne\ne\n", b"\t\ta\na\n\t\tc\nc\n\t\te\ne\n", files=files)
    check(["a", "-"], b"z\na\n", b"a\nc\ne\n\tz\n\ta\n", files=files)
    check(["-", "prefix"], b"\na\na0\nb\n", b"\n\t\ta\na0\n\taa\n\t\tb\n",
          files={"prefix": b"a\naa\nb\n"})

    # Comparison uses the bytes before NUL, but the complete record is consumed.
    check(["-", "embedded-zero"], b"\0left\na\0x\na\0y\nb\nlast", b"\t\t\n\t\ta\na\nb\n",
          files={"embedded-zero": b"\0right\na\0z\nunterminated"})
    check(["-", "empty"], b"x\r\n\t\x1a\n\npartial", b"x\r\n\t\x1a\n\n", files={"empty": b""})
    text = "α\n日本\n🐈\n".encode()
    check(["two words λ", "-"], text, "\t\tα\n\t\t日本\n\t\t🐈\n".encode(),
          files={"two words λ": text})
    bad = b"\xef\xbf\xbd"
    check(["-", "empty"], b"\xffabc\n\xc2\n\x80a\n\xe2\x82\n\xed\xa0\x80\n",
          bad + b"abc\n\n" + bad + b"a\n\n\xed\xa0\x80\n", files={"empty": b""})
    check(["-", "empty"], b"\x80" * 2047 + b"\n", bad * 2046 + b"\n", files={"empty": b""})

    # rd discards the 2048th byte, even when it is not a newline.
    block = b"x" * 2047
    for data, expected in (
        (block, b""),
        (block + b"\n", block + b"\n"),
        (block + b"!", block + b"\n"),
        (block + b"!\n", block + b"\n\n"),
        ((block + b"!") * 4 + b"z\n", (block + b"\n") * 4 + b"z\n"),
        (b"a" * 2046 + "λ".encode() + b"end\n", b"a" * 2046 + b"\nend\n"),
        (b"\0" + block + b"after\n", b"\nafter\n"),
    ):
        check(["-", "empty"], data, expected, files={"empty": b""})
    check(["-", "b"], block + b"1tail\n", b"\t\t" + block + b"\n\t\ttail\n",
          files={"b": block + b"2tail\n"})

    for args in (["absent", "also-absent"], ["a", "absent"], ["-123", "absent", "a"]):
        check(args, b"", b"", status=1, stderr=b"comm: cannot open absent: No such file or directory\n", files=files)
    check(["", "a"], b"", b"", status=1, stderr=b"comm: cannot open : No such file or directory\n", files=files)
    check([".", "a"], b"", b"\ta\n\tc\n\te\n", files=files)
    check(["a", "."], b"", files["a"], files=files)


def exercise_posix(command):
    import resource
    import select
    import signal
    import socket

    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory)
        (root / "empty").touch()
        (root / "one").write_bytes(b"alpha\n")
        (root / "link").symlink_to("one")
        (root / "loop").symlink_to("loop")

        def run(*args, **kwargs):
            return subprocess.run([*command, *args], cwd=root, timeout=10, stderr=subprocess.PIPE, **kwargs)

        def check(*args, data=b"", stdout=b"", status=0, stderr=b"", **kwargs):
            result = run(*args, input=data, stdout=subprocess.PIPE, **kwargs)
            assert (result.returncode, result.stdout, result.stderr) == (status, stdout, stderr), (command, args, result)

        check("link", "one", stdout=b"\t\talpha\n")
        # The reference compares plain char, including the NUL at a prefix.
        arch = os.uname().machine.lower()
        unsigned = os.uname().sysname != "Darwin" and arch.startswith(
            ("arm", "aarch64", "powerpc", "ppc", "riscv", "s390"))
        (root / "prefix").write_bytes(b"x\n")
        extended = "xλ\n".encode()
        check("-", "prefix", data=extended, stdout=b"\tx\n" + extended if unsigned else extended + b"\tx\n")

        # Derive the host's errno text for paths with OS-specific failures.
        for name in ("one/child", "loop", "missing" + "x" * 256, "/dev/fd/9", os.fsdecode(b"missing\xff")):
            try:
                fd = os.open(root / name, os.O_RDONLY)
            except OSError as exc:
                display = os.fsencode(name).removesuffix(b"\xff")
                error = b"comm: cannot open " + display + b": " + os.fsencode(exc.strerror) + b"\n"
                check(name, "one", status=1, stderr=error)
            else:
                os.close(fd)
        if os.uname().sysname == "OpenBSD":
            check("-", "one", preexec_fn=lambda: os.close(0), status=1,
                  stderr=b"comm: cannot open /dev/fd/0: Bad file descriptor\n")

        # On Linux opening /dev/fd/0 creates a separate regular-file offset.
        # BSD duplicates the descriptor. Two Bio buffers share one offset.
        (root / "two").write_bytes(b"a\n" * 4096 + b"b\n" * 4096)
        with (root / "two").open("rb") as f:
            with open("/dev/fd/" + str(f.fileno()), "rb", buffering=0) as duplicate:
                duplicate.read(1)
                shared = f.tell() == 1
            f.seek(0)
            p = run("-", "-", stdin=f, stdout=subprocess.PIPE)
        want = b"a\n" * 4096 + b"\tb\n" * 4096 if shared else b"\t\ta\n" * 4096 + b"\t\tb\n" * 4096
        assert (p.returncode, p.stdout, p.stderr) == (0, want, b""), command

        # A complete row must be printed before waiting for the next input.
        with subprocess.Popen([*command, "-", "empty"], cwd=root, stdin=subprocess.PIPE,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE) as p:
            try:
                p.stdin.write(b"first\npartial")
                p.stdin.flush()
                assert select.select([p.stdout], [], [], 5)[0], command
                assert p.stdout.readline() == b"first\n", command
                assert p.communicate(timeout=5) == (b"", b"") and p.returncode == 0, command
            finally:
                p.kill()
                p.wait()

        # A datagram stream exposes individual vfprint flushes. The two-byte
        # lambda cannot fit after 255 bytes in the 256-byte formatting buffer.
        (root / "long").write_bytes(b"x" * 255 + "λ".encode() + b"x" * 255 + b"\n")
        reader, writer = socket.socketpair(socket.AF_UNIX, socket.SOCK_DGRAM)
        with reader, writer:
            reader.settimeout(5)
            p = run("long", "empty", stdout=writer)
            assert (p.returncode, p.stderr) == (0, b""), command
            assert reader.recv(1024) == b"x" * 255, command
            assert reader.recv(1024) == "λ".encode() + b"x" * 254, command
            assert reader.recv(1024) == b"x\n", command

        def short_limit():
            signal.signal(signal.SIGXFSZ, signal.SIG_IGN)
            resource.setrlimit(resource.RLIMIT_FSIZE, (3, 3))

        with tempfile.TemporaryFile(dir=root) as dest:
            p = run("one", "empty", stdout=dest, preexec_fn=short_limit)
            dest.seek(0)
            assert (p.returncode, dest.read(), p.stderr) == (0, b"alp", b""), command
        with open(os.devnull, "rb") as readonly:
            p = run("one", "empty", stdout=readonly)
            assert (p.returncode, p.stderr) == (0, b""), command
        reader, writer = os.pipe()
        os.close(reader)
        try:
            for restore, status in ((True, -signal.SIGPIPE), (False, 0)):
                p = run("one", "empty", stdout=writer, restore_signals=restore)
                assert (p.returncode, p.stderr) == (status, b""), command
        finally:
            os.close(writer)
