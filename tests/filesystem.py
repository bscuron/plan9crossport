"""Compare filesystem commands, including effects on a fresh private tree."""
from pathlib import Path
import os
import subprocess
import tempfile

reference = Path(os.environ.get("PLAN9", "../plan9port")).resolve() / "bin"
nine = Path(os.environ.get("NINE", "zig-out/bin/9")).absolute()


def check(command, *args):
    def run(*program):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "dir").mkdir()
            (root / "dir/leaf").write_bytes(b"leaf")
            (root / "file").write_bytes(b"data")
            (root / "link").symlink_to("dir")
            (root / "broken").symlink_to("absent")
            unusual = root / os.fsdecode(b"bad\xff")
            unusual.write_bytes(b"abc")
            for path in (root / "file", root / "dir", unusual):
                os.utime(path, (123, 456))
            result = subprocess.run([*program, *args], cwd=tmp, capture_output=True, timeout=10)
            stamps = {}
            if command == "touch":
                for path in (root / "file", root / "dir", root / "new"):
                    if path.exists():
                        st = path.stat()
                        stamps[path.name] = st.st_atime_ns, st.st_mtime_ns
            tree = {}
            for path in root.rglob("*"):
                value = (os.readlink(path) if path.is_symlink() else
                         path.stat().st_mode if path.is_dir() else path.read_bytes())
                tree[str(path.relative_to(root))] = value
            return result.returncode, result.stdout, result.stderr, stamps, tree

    expected = run(reference / command)
    for invocation in ((nine, command), (nine.with_name(command),)):
        actual = run(*invocation)
        if actual != expected:
            raise AssertionError((invocation, args, expected, actual))


for stamp in ("0", "-1", "-2", "0x10", "010", "4294967296", "18446744073709551616"):
    check("touch", "-t", stamp, "file", "new", "dir")
check("touch", "-ct123", "missing", "file")
check("touch", "-t123", "link")
for args in (["missing", "file", "dir"], ["dir"], ["file/a"], ["file/"],
             ["-f", "dir"], ["-rf", "missing"], ["-r", "link"], ["-r", "broken"],
             ["-r", "dir"], ["--", "file"], [""], [], ["-bad"]):
    check("rm", *args)
for args in (["dir"], ["file/a"], ["no/x"], ["broken"], ["-p", "broken"],
             ["-p", "file"], ["-p", "file/a/b"], ["-p", "a//b/c/"],
             ["-pm700", "new/x/y"], ["-m755", "new", "dir"], ["-m1000", "bad"]):
    check("mkdir", *args)
for cmd in ("mtime", "fsize"):
    check(cmd, "file/a", "file", "missing", "dir")

for cmd in ("mtime", "fsize", "mkdir", "touch", "rm"):
    check(cmd, b"missing\x80x/file")
    check(cmd, b"bad\xff")
