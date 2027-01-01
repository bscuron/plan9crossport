"""Compare file-by-file sum and freq reports with plan9port."""
import os
from pathlib import Path
import subprocess
import tempfile

reference = Path(os.environ.get("PLAN9", "../plan9port")).resolve() / "bin"
nine = Path(os.environ.get("NINE", "zig-out/bin/9")).absolute()


def check(name, *args, data=b"", limit=None):
    def set_limit():
        import resource
        import signal
        signal.signal(signal.SIGXFSZ, signal.SIG_IGN)
        resource.setrlimit(resource.RLIMIT_FSIZE, (limit, limit))

    def run(cmd):
        with tempfile.TemporaryFile(dir=tmp) as dest:
            p = subprocess.run([*cmd, *args], cwd=tmp, input=data, stdout=dest,
                               stderr=subprocess.PIPE, timeout=15,
                               preexec_fn=set_limit if limit is not None else None)
            dest.seek(0)
            return p.returncode, dest.read(), p.stderr.replace(os.fsencode(cmd[0]), name.encode())

    expected = run((reference / name,))
    for cmd in ((nine, name), (nine.with_name(name),)):
        actual = run(cmd)
        assert actual == expected, (cmd, args, limit, actual[0], actual[2], expected[2])


with tempfile.TemporaryDirectory() as tmp:
    Path(tmp, "first").write_bytes(b"AAA")
    Path(tmp, "all").write_bytes(bytes(range(256)) * 33)
    Path(tmp, "letters").write_bytes("".join(map(chr, range(1000))).encode())
    for mode in ("-r", "-5", "-r5", "-5r"):
        check("sum", mode, "first", "all", ".", "absent", "letters")
    for mode in ("-dr", "-orc", "-rx", "-doxc", "-r"):
        check("freq", mode, "first", "letters", ".", "absent", "all")
        check("freq", mode, data=b"x" * 8191 + "🌍".encode() + b"\x80z\xf0\x82")
    for mode in ("-é", "-r界", "-Ā", "-λ"):
        check("freq", mode)

    if os.name == "posix":
        import select

        for name in (b"end\xff", b"bad\x80z", b"short\xe2\x82"):
            Path(tmp, os.fsdecode(name)).write_bytes(b"test")
            for tool in ("sum", "freq"):
                check(tool, name, b"missing-" + name, "first")
        for limit in (0, 2, 8192, 8193):
            check("sum", "first", "missing", "all", limit=limit)
            check("freq", "-r", "letters", "missing", "first", limit=limit)

        if Path("/dev/stdin").exists():
            # A report must be visible before the next file delivers data.
            def live(cmd):
                with subprocess.Popen([*cmd, "first", "/dev/stdin"], cwd=tmp,
                                      stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                      stderr=subprocess.PIPE) as p:
                    try:
                        assert select.select([p.stdout], [], [], 5)[0], cmd
                        first = p.stdout.readline()
                        tail, err = p.communicate(b"BBB", timeout=5)
                        return first, tail, err, p.returncode
                    finally:
                        p.kill()
                        p.wait()

            for name in ("sum", "freq"):
                expected = live((reference / name,))
                for cmd in ((nine, name), (nine.with_name(name),)):
                    assert live(cmd) == expected, cmd
