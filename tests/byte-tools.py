"""Compare cat, wc and ascii against the installed commands on a Unix host."""
import os
from pathlib import Path
import random
import resource
import signal
import subprocess
import tempfile

reference = Path(os.environ.get("PLAN9", "../plan9port")).resolve() / "bin"
nine = Path(os.environ.get("NINE", "zig-out/bin/9")).absolute()


def check(command, *args, data=b"", limit=None):
    def set_limit():
        signal.signal(signal.SIGXFSZ, signal.SIG_IGN)
        resource.setrlimit(resource.RLIMIT_FSIZE, (limit, limit))

    def run(*cmd):
        with tempfile.TemporaryFile() as dest:
            result = subprocess.run([*cmd, *args], input=data, stdout=dest, cwd=root,
                                    stderr=subprocess.PIPE, timeout=10,
                                    preexec_fn=set_limit if limit is not None else None)
            dest.seek(0)
            err = result.stderr.replace(os.fsencode(cmd[0]), command.encode())
            return result.returncode, dest.read(), err

    expected = run(reference / command)
    for cmd in ((nine, command), (nine.with_name(command),)):
        actual = run(*cmd)
        if actual != expected:
            raise AssertionError((cmd, args, limit, len(data), expected[0], actual[0],
                                  expected[1][:100], actual[1][:100], expected[2], actual[2]))


with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    rng = random.Random(9)
    raw = rng.randbytes(20000)
    for name in ("bytes", "-", "--", "a β", os.fsdecode(b"bad\xff")):
        (root / name).write_bytes(raw)
    for command in ("wc", "cat"):
        for args in ((), ("bytes",), ("-",), ("--", "bytes"), ("bytes", ".", "a β"),
                     ("bytes", "missing", "a β"), ("bytes/non-dir",), ("",),
                     (b"bad\xff",), (b"absent\x80x",)):
            check(command, *args, data=raw)
        for limit in (0, 2, 8192, 8193):
            check(command, data=raw, limit=limit)
            check(command, "bytes", "a β", limit=limit)
    for n in (0, 1, 255, 8191, 8192, 8193, 65537):
        check("wc", "-lwrbc", data=rng.randbytes(n))
    for flags in ("-w", "-r", "-b", "-c", "-l", "-wlcrb", "-bbbb", "-x"):
        check("wc", flags, "bytes", "missing", "a β")
    for base in range(2, 37):
        check("ascii", "-8b" + str(base))
    for base in ("4294967312", "-4294967280", "020", "0x10", "0", "37", "2junk"):
        check("ascii", "-b", base, "41")
    for byte in (0x80, 0xbf, 0xc0, 0xff):
        check("ascii", "-c", "ff", bytes([byte]))
    check("ascii", "-dt", *map(str, range(256)))
    for path in (".", "absent/file", "bytes/file", b"\xff/missing"):
        check("tee", path, data=raw)
        check("tee", "-a", path, data=raw)

    # Position stdout at the limit before the child starts. Its other
    # destination still has enough room for several complete read buffers.
    def limit_stdout():
        resource.setrlimit(resource.RLIMIT_FSIZE, (len(raw), len(raw)))
        signal.signal(signal.SIGXFSZ, signal.SIG_IGN)

    for cmd in ((reference / "tee",), (nine, "tee"), (nine.with_name("tee"),)):
        with tempfile.TemporaryFile() as dest:
            dest.seek(len(raw))
            result = subprocess.run([*cmd, "copy"], input=raw, cwd=root, stdout=dest,
                                    stderr=subprocess.PIPE, preexec_fn=limit_stdout, timeout=10)
        if result.returncode or result.stderr or (root / "copy").read_bytes() != raw:
            raise AssertionError((cmd, result.returncode, result.stderr))
        (root / "copy").unlink()
