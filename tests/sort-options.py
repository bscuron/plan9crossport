"""Compare sort option diagnostics, combinations and field boundaries."""
import os
import random
from pathlib import Path
import subprocess
import tempfile

reference = Path(os.environ.get("PLAN9", "../plan9port")).resolve() / "bin/sort"
nine = Path(os.environ.get("NINE", "zig-out/bin/9")).absolute()


def check(*options, data=b"B 2\nA 1\nC 3\n", cwd=None):
    def run(*command):
        with subprocess.Popen([*command, *options], cwd=cwd, stdin=subprocess.PIPE,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE) as proc:
            try:
                out, err = proc.communicate(data, timeout=20)
            except subprocess.TimeoutExpired:
                proc.kill()
                raise
            name = f"/sort.{proc.pid % 10000:04d}.0000".encode()
            return proc.returncode, out, err.replace(name, b"/sort.PID.0000")

    expected = run(reference)
    for cmd in ((nine, "sort"), (nine.with_name("sort"),)):
        actual = run(*cmd)
        if expected != actual:
            raise AssertionError((cmd, options, expected, actual))


for opt in ("-k1,", "-k1.0", "-k1,0", "-k2n,2f", "-k1,2,3", "-k1z", "-k0",
            "-k1.2.3", "-fdn", "-q", "+a", "-kn", "-k", "-l", "-o", "-T",
            "-t", "-t:", "-k1b,2g", "-rw", "-grw", "-Mg", "-gn", "-dfiwr",
            "-k2n,2", "-k2,2", "-k1.", "-k.1", "-k2b,2br", "-k1,2b"):
    check(opt)
# A character-only end is unbounded unless -k increments its missing
# field to zero. Decimal offsets wrap as C int before the sign check.
for opt in ("-.2", "-.", "-k1,.2", "-k1,.0", "-k1,.", "-k1,2147483648",
            "-k2147483648", "-k2147483649", "-k4294967297", "+2147483648",
            "-k1.4294967296", "-k1.99999999999999999999", "+", "-λ", "-k1é"):
    check("-v", "-u", opt, data=b"ax2\nax1\nbx1\n")
for field in ("-k1,1", "-k2,2", "-k2,2.2", "-k2b,2", "-k2.2,3"):
    check("-v", "-u", "-tλ", field, data="αbλ βλ56\nabλ23λ56\nλβ5λλ\n".encode())
check("-v", "-t:", "-t", "", "-k2,2")
check("-k1n", "-q")
check("-k2,2", "-b")
check("-t", "\n")
check(*(["-k1"] * 20))
with tempfile.TemporaryDirectory() as tmp:
    path = Path(tmp) / "missing"
    check(path)
    check("-c", path, path)
    check("-o", path / "child")

for options in (
    [], ["-k1"], ["-k1.1,1.0"], ["-k1b,2b"], ["-b", "-k1,1"],
    ["+1"], ["-2"], ["-rn"], ["-M"], ["-c"], ["-u", "-k2.1,2.2"],
    ["-fr"], ["-fiw"], ["-d"], ["-r"], ["-k1f,1", "-k2nr,2"],
    ["-ng"], ["-k1,"], ["-l100"], ["-t:", "-k2,2"],
):
    check("-v", *options, data="Åæ 2\nZy 3\n-0.04 apple\n2e3 may\nmar 5\n".encode())

# sort tests the directory on the first spill, after reading the next
# line and before creating the output. Keep even relative names isolated.
with tempfile.TemporaryDirectory() as tmp:
    file = Path(tmp) / "file"
    file.write_bytes(b"keep")
    for directory in ("missing", "file", "a" * 79, "a" * 80, "é" * 40):
        check("-T", directory, "-l1", "-v", "-o", "out", cwd=tmp, data=b"b\na")
        check("-T", directory, "-l1", cwd=tmp, data=b"one\n")
        assert list(Path(tmp).iterdir()) == [file]
    check("-T", ".", "-l1", "-o", "missing/out", cwd=tmp)
    assert list(Path(tmp).iterdir()) == [file]
    assert file.read_bytes() == b"keep"

    # Only run the port here. The C implementation overwrites collisions.
    for cmd in ((nine, "sort"), (nine.with_name("sort"),)):
        with subprocess.Popen([*cmd, "-T", ".", "-l1"], cwd=tmp, stdin=subprocess.PIPE,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE) as proc:
            collision = Path(tmp) / f"sort.{proc.pid % 10000:04d}.0000"
            collision.write_bytes(b"keep")
            out, err = proc.communicate(b"b\na\n", timeout=20)
            assert (proc.returncode, out, err) == (0, b"a\nb\n", b"")
            assert collision.read_bytes() == b"keep"
            collision.unlink()
            assert list(Path(tmp).iterdir()) == [file]

# Run counts just before and after the ten-way merge boundary, including
# more than one pass. Duplicate-selected keys expose cursor ordering.
with tempfile.TemporaryDirectory() as tmp:
    for size in (2, 10, 11, 20, 21, 48, 101, 210):
        rng = random.Random(125)
        source = "".join(f"{rng.randrange(7)} item{i:04d}\n" for i in range(size)).encode()
        for options in (["-l1"], ["-l2", "-u", "-k1,1"], ["-l1", "-u", "-k1,1"],
                        ["-l3", "-r"], ["-v", "-l2", "-k1,1", "-u"]):
            check("-T", tmp, *options, data=source)
            assert not list(Path(tmp).iterdir())

    # The radix partition begins at 15 records. Equal-key rows may
    # change order there, changing the representative selected by -u.
    for size in (12, 14, 15, 16, 30, 80, 100, 210):
        rng = random.Random(125)
        source = "".join(f"{rng.randrange(7)} item{i:04d}\n" for i in range(size)).encode()
        for options in (["-u", "-k1,1"], ["-u", "-k1,1n"], ["-u", "-k1,1r"],
                        ["-u", "-k1,1", "-l32"]):
            check("-T", tmp, *options, data=source)
            assert not list(Path(tmp).iterdir())

# -l uses lib9 atol. A zero limit creates an empty first temporary
# run, shifting the ten-way merge boundary and the -u representative.
with tempfile.TemporaryDirectory() as tmp:
    for limit in ("010", "0x2", "2more", " +3", "1_2", "09", "bad", "0", "-1"):
        check("-T", ".", "-v", "-l", limit, cwd=tmp)
        check("-T", ".", "-v", "-l" + limit, "-c", data=b"a\nb\n", cwd=tmp)
        assert not list(Path(tmp).iterdir())
    for size in (9, 10, 11, 19, 20):
        data = b"".join(f"{i % 3} line{i}\n".encode() for i in range(size))
        check("-T.", "-l0", "-u", "-k1,1", "-v", cwd=tmp, data=data)
        assert not list(Path(tmp).iterdir())
    for data in (b"", b"single\n", b"last"):
        check("-Tmissing", "-l0", "-v", cwd=tmp, data=data)
    check("-l-1", "missing", cwd=tmp)
    check("-l-1", "-l0x2", "-T.", cwd=tmp)
    check("-c", ".", cwd=tmp)
    check("-v", ".", "-", cwd=tmp)
    check("-T.", "-l1", ".", "-", cwd=tmp)
    assert not list(Path(tmp).iterdir())

# Month keys ignore blanks and examine three complete runes. A short
# name has a different key from an unrecognized three-rune name.
months = "é\n日\n🌂\nab\néj\n??!\njan\nF e b\n漢字\n漢字月\n".encode()
for flags in ("-M", "-Mr"):
    check("-v", "-u", flags, data=months)
    check("-v", flags, data=months)

# Mapped keys use chartorune even when skip backs up into a separator.
# Raw keys continue to use exactly the bytes within the selected range.
for sep in ("λ", "界", "🌂"):
    data = f"a{sep}z{sep}ab\nab{sep}a{sep}b\nc{sep}b{sep}cc\n".encode()
    for field in ("1,1f", "1,1M", "1,1r", "2,2w", "2,2fr", "1,2f"):
        check("-v", "-u", "-t" + sep, "-k" + field, data=data)

# A malformed byte in the input or the -t option denotes Runeerror.
for sep in ("�", b"\xff", b"\xe2\x82"):
    for field in ("1,1", "2,2", "2,2f"):
        check("-v", "-u", "-t", sep, "-k" + field,
              data=b"a\xffz\nb\x80a\nc\xef\xbf\xbdx\nd\xe2p\n")

if os.name == "posix":
    import resource
    import signal

    with tempfile.TemporaryDirectory() as tmp:
        for name in (b"absent\xff", b"absent\x80z"):
            check(name, cwd=tmp)
            check("-o", name + b"/out", cwd=tmp)

        def check_write(limit, data, *options):
            def restrict_output():
                signal.signal(signal.SIGXFSZ, signal.SIG_IGN)
                resource.setrlimit(resource.RLIMIT_FSIZE, (limit, limit))

            def run(*command):
                with tempfile.TemporaryFile(dir=tmp) as dest:
                    p = subprocess.run([*command, *options], input=data, cwd=tmp,
                                       stdout=dest, stderr=subprocess.PIPE, timeout=15,
                                       preexec_fn=restrict_output)
                    dest.seek(0)
                    output = dest.read()
                    if "-o" in options:
                        path = Path(tmp, "out")
                        output += path.read_bytes()
                        path.unlink()
                    return p.returncode, output, p.stderr

            expected = run(reference)
            for cmd in ((nine, "sort"), (nine.with_name("sort"),)):
                actual = run(*cmd)
                assert actual == expected, (cmd, options, limit, len(data), actual[0], actual[2])

        # Bterm silently ignores the last short write, even for an
        # exactly full block. The next byte forces Bwrite to check it.
        for size in (8191, 8192, 8193, 16384, 16385):
            for limit in (12, 8192):
                data = b"a" * (size - 1) + b"\n"
                check_write(limit, data)
                check_write(limit, data, "-o", "out")
        check_write(10, b"z\n" * 4097)
        assert not list(Path(tmp).iterdir())

    # Force failures only in temporary runs. The final output is a pipe.
    # Keep each invocation isolated because C exits without cleaning its
    # files on Bwrite failure. The port still cleans up its own files.
    def spill(cmd, data, limit):
        def restrict_output():
            signal.signal(signal.SIGXFSZ, signal.SIG_IGN)
            resource.setrlimit(resource.RLIMIT_FSIZE, (limit, limit))

        with tempfile.TemporaryDirectory() as tmp:
            p = subprocess.run([*cmd, "-l1", "-T."], cwd=tmp, input=data,
                               capture_output=True, preexec_fn=restrict_output, timeout=15)
            if cmd != (reference,):
                assert not list(Path(tmp).iterdir())
            return p.returncode, p.stdout, p.stderr

    ports = ((nine, "sort"), (nine.with_name("sort"),))
    for size, limit, count in ((10, 4, 3), (10, 4, 12), (900, 1000, 11),
                               (8200, 4, 2), (8192, 4, 2), (900, 5000, 10),
                               (900, 8192, 11), (10, 0, 12)):
        data = b"".join(bytes([97 + i]) * (size - 1) + b"\n" for i in range(count))
        expected = spill((reference,), data, limit)
        for cmd in ports:
            assert spill(cmd, data, limit) == expected, (cmd, size, limit, count)

    # Remove a closed run before the first ten-way merge starts.
    import time

    def lose_run(cmd):
        with tempfile.TemporaryDirectory() as tmp:
            with subprocess.Popen([*cmd, "-l1", "-T."], cwd=tmp, stdin=subprocess.PIPE,
                                  stdout=subprocess.PIPE, stderr=subprocess.PIPE) as p:
                try:
                    p.stdin.write(b"x\n" * 11)
                    p.stdin.flush()
                    prefix = f"sort.{p.pid % 10000:04d}."
                    deadline = time.monotonic() + 10
                    while not Path(tmp, prefix + "0009").exists():
                        assert p.poll() is None and time.monotonic() < deadline, cmd
                        time.sleep(0.01)
                    Path(tmp, prefix + "0004").unlink()
                    out, err = p.communicate(timeout=10)
                    assert not list(Path(tmp).iterdir())
                    return p.returncode, out, err.replace(prefix.encode(), b"sort.PID.")
                finally:
                    p.kill()
                    p.wait()

    expected = lose_run((reference,))
    for cmd in ports:
        assert lose_run(cmd) == expected, cmd
