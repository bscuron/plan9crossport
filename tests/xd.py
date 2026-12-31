"""Compare xd and unutf with the installed Plan 9 utilities using synthetic inputs."""
import os
from pathlib import Path
import select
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
    Path(directory, "rows").write_bytes(bytes(range(32)))
    for flag in ("-sr", "-rS", "-Su", "-uu", "-a", "-axx", "-ax", "-R", "-cR"):
        check("xd", *(["-8"] * 9), flag, data=b"abcd")
    for path in (".", "missing", "rows/subfile", "-"):
        check("xd", path)
        check("xd", "rows", path, "rows")
    if os.name == "posix":
        name = os.fsdecode(b"name\xff")
        check("xd", name)
        Path(directory, name).write_bytes(b"abcdef")
        check("xd", "rows", name)
    for options in ("-R -R", "-u -s -S -R -c", "-r -R", "-8d -vo -8x",
                    "-bo -ao -2d -ad -l -ax -v -c"):
        for data in (b"", b"\x00\xff\x7f\r\n", b"a" * 15 + "🌍".encode() + b"b",
                     b"a" * 80 + b"b" * 65, bytes(range(256))):
            check("xd", *options.split(), data=data)


    for data in (b"", bytes(range(256)), b"A\xc0\x80z\xf0\x9f", "Ω日🌍".encode(),
                 b"A" * 8191 + "日".encode() + b"B"):
        check("unutf", data=data)

    if os.name == "posix":
        for cmd in ((reference / "unutf",), (nine, "unutf"), (nine.with_name("unutf"),)):
            # unutf must write a full rune before requesting the next one.
            with subprocess.Popen(cmd, cwd=directory, stdin=subprocess.PIPE,
                                  stdout=subprocess.PIPE) as proc:
                try:
                    for data, expected in [(b"A", b"0x41\n"), ("日".encode(), b"0x65e5\n")]:
                        proc.stdin.write(data)
                        proc.stdin.flush()
                        if not select.select([proc.stdout], [], [], 5)[0]:
                            raise AssertionError((cmd, "output held until EOF"))
                        assert proc.stdout.readline() == expected
                finally:
                    proc.communicate(timeout=5)
                assert proc.returncode == 0
            fd = os.open(directory, os.O_RDONLY)
            try:
                p = subprocess.run(cmd, cwd=directory, stdin=fd, capture_output=True,
                                   timeout=5)
                assert (p.returncode, p.stdout, p.stderr) == (0, b"", b"")
            finally:
                os.close(fd)
