"""Compare seq ranges, format limits and output errors with plan9port."""
import os
from pathlib import Path
import subprocess
import tempfile

reference = Path(os.environ.get("PLAN9", "../plan9port")).resolve() / "bin/seq"
nine = Path(os.environ.get("NINE", "zig-out/bin/9")).absolute()
ports = ((nine, "seq"), (nine.with_name("seq"),))


def check(*args, limit=None):
    def set_limit():
        import resource
        import signal
        signal.signal(signal.SIGXFSZ, signal.SIG_IGN)
        resource.setrlimit(resource.RLIMIT_FSIZE, (limit, limit))

    def run(cmd):
        with tempfile.TemporaryFile() as dest:
            p = subprocess.run([*cmd, *args], stdout=dest, stderr=subprocess.PIPE,
                               preexec_fn=set_limit if limit is not None else None, timeout=10)
            dest.seek(0)
            return p.returncode, dest.read(), p.stderr

    expected = run((reference,))
    for cmd in ports:
        actual = run(cmd)
        assert actual == expected, (cmd, args, limit, expected, actual)


for args in (("-wq", "12"), ("-w1", "2"), ("-n", "5"), ("-w", "0", ".05", ".1"),
             ("-w", "-f", "  % 5g", "-1", "1"), ("3", "-2", "-1"),
             ("-f", "%.2e%%", "1"), ("-f", "%.1g", "5e-309", "5e-309", "1.6e-308")):
    check(*args)

# Only finite-length ranges are safe to compare. NaN increments use
# the descending loop, which can still produce an initial term.
for args in (("nan",), ("NaN", "3"), ("inf", "3"), ("1", "-infinity"),
             ("3", "nan", "1"), ("1", "nan", "3"), ("nan", "0", "nan"),
             ("1", "inf", "3"), ("3", "-inf", "1"), ("1", "1e99999", "3"),
             ("-w", "1", "inf", "3"), ("-w", "3", "-inf", "1")):
    check(*args)
for fmt in ("%g", "%.3f", "%08g", "%-8g", "%+8g", "% 8g"):
    check("-f", fmt, "-inf", "inf", "5")
    check("-f", fmt, "inf", "-inf", "3")

# Reserve space for LF and the terminating NUL in C's 256-byte buffer.
for fmt in ("%.201f", "%.252f", "%.248e", "%.248E", "%.252g", "%#.252g"):
    check("-f", fmt, "1.25", "1.25")

if os.name == "posix":
    for limit in (0, 3, 8192):
        check("2500", limit=limit)

# High precision %g still fits the fixed line when trailing zeros are removed.
for fmt in ("%.253g", "%.325G", "%.1000g", "%.65536g", "%#.253g"):
    check("-f", fmt, "1.25", "1.25")

# xdtoa's correction across a power of ten also affects low precisions.
for value in ("1e-305", "9.999999999999999e-293", "999999999999999.9"):
    for fmt in ("%g", "%.2f", "%.17g"):
        check("-f", fmt, value, value)
