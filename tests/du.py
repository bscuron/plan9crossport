"""Compare du traversal and the metadata shared with ls against plan9port."""
import os
from pathlib import Path
import subprocess
import tempfile

reference = Path(os.environ.get("PLAN9", "../plan9port")).resolve() / "bin"
nine = Path(os.environ.get("NINE", "zig-out/bin/9")).absolute()


def check(*args, tool="du"):
    def run(*cmd):
        result = subprocess.run([*cmd, *args], cwd=root, capture_output=True, timeout=10)
        return result.returncode, result.stdout, result.stderr

    expected = run(reference / tool)
    for cmd in ((nine, tool), (nine.with_name(tool),)):
        actual = run(*cmd)
        if actual != expected:
            raise AssertionError((cmd, args, expected, actual))


with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    tree = root / "tree"
    tree.mkdir()
    (tree / "empty").mkdir()
    (tree / "sub").mkdir()
    (tree / "sub/data").write_bytes(b"a" * 1025)
    (tree / "file").write_bytes(b"b" * 513)
    (tree / "λ").touch()
    with (tree / "sparse").open("wb") as f:
        f.truncate(1024 * 1024 + 1)
    os.link(tree / "file", tree / "copy")
    (tree / "file-link").symlink_to("file")
    (tree / "dir-link").symlink_to("sub")
    (tree / "broken").symlink_to("missing")
    (tree / "loop").symlink_to("loop")
    (tree / "unreadable").write_bytes(b"abc")
    (tree / "unreadable").chmod(0)
    (root / "-b").write_bytes(b"ab")
    os.utime(tree / "file", (1700000111, 1700000022))

    check()
    check("--", "-b")
    check("-b")
    check("-Z", "tree")
    check("-na", "tree/", "tree")
    check("-tu", "tree/file")
    for option in ("-n", "-a", "-s", "-t", "-qt", "-atq", "-q", "-suq", "-as", "-b512"):
        check(option, "tree")
        check(option, "tree/file-link", "tree/dir-link", "tree/file")
    for options in ((), ("-n",), ("-f",), ("-q",)):
        check(*options, "tree/broken", "tree/loop", "tree/unreadable", "absent", "tree/file/missing")
    for size in ("k", "0X4k", "01000", " +3k", "-2k", "+k", "2000", "-3", "  k", "++2k", "2K", "1x"):
        check("-b", size, "tree/sub/data")

    # A broken link has its own uid and gid. A device has a tagged qid,
    # while a symbolic link to one still uses the target inode.
    (tree / "null").symlink_to("/dev/null")
    for tool in ("du", "ls"):
        check("-q", "/dev/null", "tree/null", tool=tool)
    check("missing///", "tree/file/missing///", tool="ls")
    for option in ("-l", "-lF", "-q", "-s", "-pQ", "-lqs"):
        check(option, "tree///", tool="ls")
        check(option, "tree/broken", "tree/loop", "tree/file-link", "tree/dir-link", tool="ls")
