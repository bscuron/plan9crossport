"""Compare join option syntax, seek direction and diagnostics to plan9port."""
import os
from pathlib import Path
import subprocess
import tempfile

reference = Path(os.environ.get("PLAN9", "../plan9port")).resolve() / "bin/join"
nine = Path(os.environ.get("NINE", "zig-out/bin/9")).absolute()


def check(*options, data=b"abc\n123\n"):
    def run(*cmd):
        result = subprocess.run([*cmd, *options], cwd=tmp, input=data,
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
