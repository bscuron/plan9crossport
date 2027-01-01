"""Compare join option syntax, seek direction and diagnostics to plan9port."""
import os
from pathlib import Path
import subprocess
import tempfile

reference = Path(os.environ.get("PLAN9", "../plan9port")).resolve() / "bin/join"
nine = Path(os.environ.get("NINE", "zig-out/bin/9")).absolute()


def check(*options, data=b"abc\n123\n", offset=None):
    def run(*cmd):
        with tempfile.TemporaryFile() as source:
            if offset is not None:
                source.write(data)
                source.seek(offset)
            stream = dict(input=data) if offset is None else dict(stdin=source)
            result = subprocess.run([*cmd, *options], cwd=tmp, **stream,
                                    capture_output=True, timeout=10)
        return result.returncode, result.stdout, result.stderr

    expected = run(reference)
    for cmd in ((nine, "join"), (nine.with_name("join"),)):
        actual = run(*cmd)
        if expected != actual:
            raise AssertionError((cmd, options, expected, actual))


with tempfile.TemporaryDirectory() as tmp:
    left = Path(tmp) / "a"
    right = Path(tmp) / "b"
    left.write_bytes(b"A alpha\nB blue\nB black\nD deer\n")
    right.write_bytes(b"A ant\nB banana\nC cow\n")

    # join.1 documents -v n. The installed parser skips the option
    # itself, leaving any separate argument among the file names.
    for side in ("1", "2"):
        for prefix in ([], ["-a1"], ["-a2"], ["-a1", "-a2"]):
            check(*prefix, "-v" + side, left, right)
            check(*prefix, "-v", side, left, right)
            check(*prefix, "-v" + side, "-e", "NA", "-o", "0,1.2,2.2", left, right)
    for options in (
        [], ["-v1", "-v2"], ["-v1", "-a2"], ["-q"], ["-a"], ["-aX"],
        ["-a3"], ["-a12"], ["-av1"], ["-v"], ["-v0"], ["-v3"], ["-a1v2"],
        ["-a1", "-a2"], ["-o", "0", "1.2", "-a2"],
        ["-o", "0", "1.2", "2.2", "-a1", "-a2"], ["-o", "1.2,2.2,"],
        ["-o0,1.2,2.2"], ["-o1.2,2.10"], ["-o", "1.101"], ["-o", "1.2,2.101"],
        ["-o", "x"], ["-o", "3.1,2.2"], ["-o", "0", "-e", "NA"], ["-o"],
        ["-1", "1", "-2", "1"], ["-j1", "1", "-j2", "1"], ["-j", "1"],
        ["-j3", "1"], ["-t", " ", "-o0"], ["-e", "-"], ["-t", "-"],
        ["-1", "-a1"], ["-o", "1.1,2.2", "-o", "0"], ["--"], ["--ignored", "-a1"],
    ):
        check(*options, left, right)
    for opt in ("-t", "-a", "-1", "-2", "-j", "-v", "-e", "-o", "-a3", "-t:", "-q"):
        check(opt)

    for options in ([], ["-a1", "-a2"], ["-v1"], ["-v2", "-a1"]):
        check(*options, "-", right, data=left.read_bytes())
        check(*options, left, "-", data=right.read_bytes())
    check("-", "-")
    check("missing", right)
    check(left, "missing")
    for length in (1021, 1022, 1023, 1024, 4096):
        check("-a1", "-", right, data=b"A " + b"x" * (length - 2) + b"\n")

    # With no -a options the reference stops reading when one input ends.
    right.write_bytes(b"A start\n")
    check("-", right, data=b"A one\nB two\nC three")
    check("-a1", "-", right, data=b"A one\nB two\nC three")

    # lib9 atoi uses base zero and narrows to int. The compact -o parser
    # requires a leading digit but advances only one digit at a time.
    left.write_bytes(b"a b c d e f g key i j\n")
    right.write_bytes(b"x y z p q r s key t u\n")
    for number in ("010", "0x8", "  +8", "8more", "4294967304"):
        check("-j", number, left, right)
        check("-1", number, "-2" + number, left, right)
        check("-j1", number, "-j2", number, "-o", "1." + number, "2.2", left, right)
    check("-j", "8", "-o1.10,2.1", left, right)
    check("-j", "8", "-o", "1.100", "2.99", "-eNA", left, right)
    check("-o", "1.0x65", left, right)
    check("-o", "1.+1,2.1", left, right)
    check("-o1.", left, right)
    # Let later options replace earlier invalid indexes before use.
    check("-j", "0", "-j", "8", left, right)
    check("-1bad", "-1", "8", "-28", left, right)
    check("-o", "1.", "2.bad", "-o0", left, right)
    check("-j", "bad", "missing", right)
    check("-1", "0")

    # Invalid subscripts can dereference uninitialized pointers in C.
    # Verify the port's missing-field fallback without invoking C.
    for cmd in ((nine, "join"), (nine.with_name("join"),)):
        result = subprocess.run([*cmd, "-j", "0", "-eNA", "-o", "1.0", "2.-1",
                                 "1.1", "2.1", left, right], cwd=tmp,
                                capture_output=True, timeout=10, check=True)
        assert (result.stdout, result.stderr) == (b"NA NA a x\n", b"")

    for data in (b"A\x00B\n", b"\x00\n", b"\x80\xe2\x82\n", b"A\xffB\n",
                 "A☃B\n".encode(), b"A B\n"):
        left.write_bytes(data)
        right.write_bytes(data)
        for separator in (None, "", "☃", "☃tail", "�", b"\xff"):
            check(*([] if separator is None else ["-t", separator]), left, right)
    left.write_bytes(b"\xff left\n")
    right.write_bytes("� right\n".encode())
    check(left, right)
    check("-e", b"\xe2\x82", "-o", "1.3", "2.3", left, right)

    # Replacing every byte can exceed the C output buffer.
    left.write_bytes(b"\xff" * 1022 + b"\n")
    for cmd in ((nine, "join"), (nine.with_name("join"),)):
        result = subprocess.run([*cmd, left, left], cwd=tmp, capture_output=True,
                                timeout=10, check=True)
        assert (result.stdout, result.stderr) == ("�".encode() * 1022 + b"\n", b"")

    # ftell probes seekability rather than checking for regular files.
    # fgets also treats a failed directory read as end of input.
    left.write_bytes(b"A left\nB black\nB blue\nD last\n")
    if os.name == "posix":
        for empty in (".", "/dev/null"):
            for pair in ((empty, left), (left, empty), (empty, "-"), ("-", empty), (empty, empty)):
                check("-a1", "-a2", *pair, data=left.read_bytes())

    # A seekable stdin starts at its inherited offset. Replaying the
    # matching group must account for bytes buffered beyond its end.
    for prefix in (b"", b"A ignored\n", b"X" * 2048):
        for copies in (1, 2, 150):
            data = prefix + b"A right\n" + b"B banana\n" * copies + b"C cow\n"
            for pair in ((left, "-"), ("-", left)):
                check("-a1", "-a2", *pair, data=data, offset=len(prefix))

    # For two '-' operands seek2 alternates reads on one FILE, including
    # when rewinding to replay the inner key. Exercise starting positions
    # and records beyond the first input block.
    for prefix in (b"", b"ignore me\n" * 150):
        for data in (b"", b"A one\n", b"A one\nB two\nC three\n",
                     b"A one\nB two\nB three\nC four\n",
                     b"A one\nB two\nB three\nB four\nC five\n",
                     b"A " + b"x" * 900 + b"\nB two\nB " + b"y" * 900 + b"\nC last\n",
                     b"01 first\n02 second\n03 third",
                     b"".join(f"{n:05d} item\n".encode() for n in range(250))):
            for flags in ([], ["-a1"], ["-a2"], ["-a1", "-a2", "-eNA", "-o0,1.2,2.2"]):
                check(*flags, "-", "-", data=prefix + data, offset=len(prefix))

    # When get2 and get1 would reset to exactly the same pair forever,
    # the port stops after the first replay. Avoid running the C loop.
    for cmd in ((nine, "join"), (nine.with_name("join"),)):
        with tempfile.TemporaryFile() as source:
            source.write(b"A x\nA y\nB z\n")
            source.seek(0)
            result = subprocess.run([*cmd, "-", "-"], stdin=source, capture_output=True,
                                    cwd=tmp, timeout=5, check=True)
            assert (result.stdout, result.stderr) == (b"A x y\nA y x\n", b"")
