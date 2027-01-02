"""Compare mk archive decisions, automatic variables and in-place touches."""
import os
from pathlib import Path
import subprocess
import tempfile

reference = Path(os.environ.get("PLAN9", "../plan9port")).resolve() / "bin/mk"
nine = Path(os.environ.get("NINE", "zig-out/bin/9")).absolute()
magic = b"!<arch>\n"


def entry(name, date, data=b"xyz"):
    fields = f"{date:<12}0     0     100644  " if date is not None else " " * 32
    header = f"{name:<16}{fields}{len(data):<10}`\n".encode()
    assert len(header) == 60
    return header + data + b"\n" * (len(data) % 2)


def check(source, archive, *args, touched=False):
    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory)
        path = root / "lib.a"
        (root / "mkfile").write_text(source)
        for name, stamp in (("out", 200), ("src", 300), ("x.o", 100)):
            (root / name).touch()
            os.utime(root / name, (stamp, stamp))

        def run(*command):
            if archive is None:
                path.unlink(missing_ok=True)
            else:
                path.write_bytes(archive)
            result = subprocess.run([*command, *args], cwd=root, input=b"", capture_output=True, timeout=10)
            data = path.read_bytes() if path.exists() else None
            if touched:
                assert int(data[24:36]) > 1_000_000_000
                data = data[:24] + data[36:]
            return result.returncode, result.stdout, result.stderr, data, sorted(root.iterdir())

        expected = run(reference)
        for command in ((nine, "mk"), (nine.with_name("mk"),)):
            actual = run(*command)
            assert actual == expected, (command, args, source, expected, actual)


rule = "out: lib.a(x.o)\n\techo $newprereq $newmember\n"
for date in (0, 100, 200, 300):
    check(rule, magic + entry("x.o", date), "-n")
check(rule, magic + entry("x.o/", 300) + entry("x.o/", 100), "-n")
check(rule, b"bad magic", "-n")
check(rule.replace("x.o)", "x.o"), magic + entry("x.o", 300), "-n")
check("out: lib.a(x.o)\n\techo $newmember\n", magic + entry("x.o", 300))
check(rule + "lib.a(%.o):N: %.o\n", None, "-n")
check(rule.replace("lib.a", "library") + "library(%.o):N: %.o\n", None, "-n")
bsd = b"long-bsd-member.o\0\0\0"
gnu = b"other.o/\nlong-gnu-member.o/\n"
check("out: lib.a(long-bsd-member.o) src lib.a(long-gnu-member.o)\n\techo $newmember\n",
      magic + entry("pad", 100) + entry(f"#1/{len(bsd)}", 300, bsd + b"abc")
      + entry("//", None, gnu) + entry("/9", 300), "-n")
touch = "lib.a(x.o): src\n\techo $target\n"
check(touch, None, "-t")
check(touch, magic + entry("x.o", 100) + entry("y.o", 1), "-t", touched=True)
check(touch, magic + entry("x.o/", 100), "-t")
check(touch, magic + entry("x.o", 100), "-n", "-t")
