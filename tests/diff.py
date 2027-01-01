"""Compare diff modes, repeated lines, directory trees and diagnostics."""
from pathlib import Path
import os
import random
import subprocess
import tempfile

reference = Path(os.environ.get("PLAN9", "../plan9port")).resolve() / "bin/diff"
nine = Path(os.environ.get("NINE", "zig-out/bin/9")).absolute()


def check(*args, data=b""):
    def run(*command):
        result = subprocess.run([*command, *args], cwd=temp, input=data, capture_output=True, timeout=20)
        message = result.stderr.replace(os.fsencode(reference) + b": ", b"diff: ")
        return result.returncode, result.stdout, message

    expected = run(reference)
    for command in ((nine, "diff"), (nine.with_name("diff"),)):
        actual = run(*command)
        if expected != actual:
            raise AssertionError((command, args, expected, actual))


with tempfile.TemporaryDirectory() as temp:
    left, right = Path(temp) / "left", Path(temp) / "right"
    for path in (left, right):
        (path / "nested").mkdir(parents=True)
    x, y = left / "common", right / "common"
    rng = random.Random(21)
    for a, b in (
        (b"end", b"end\n"),
        (b"a\t b\n", b"a b\n"),
        (b"aa\x00xxx\n", b"bb\x00yyy\n"),
        (b"a" * 5000 + b"\n", b"b\n"),
        (b"x\n" + b"same\n" * 400 + b"x\n", b"y\n" + b"same\n" * 400 + b"y\n"),
    ):
        x.write_bytes(a)
        y.write_bytes(b)
        for mode in ("-b", "-w", "-a", "-c", "-e", "-f", "-n", "-r", "-m"):
            check(mode, x, y)

    # readhash adds bytes sixteen positions apart at the same shift.
    # check verifies the chosen alignment, except on the last old line.
    dog = b"dog 123456789012cat\n"
    cat = b"cat 123456789012dog\n"
    for a, b in (
        (dog, cat),
        (dog + b"end\n", cat + b"end\n"),
        (dog + cat + b"end\n", cat + b"end\n"),
        (b"start\n" + dog, b"start\n" + cat + dog),
        (dog.replace(b" ", b"\t  "), cat),
        (dog.replace(b" ", b"\t  "), cat.replace(b" ", b"")),
        (b"start\n\xff\nleft\n", b"start\n\xff\nright\n"),
    ):
        x.write_bytes(a)
        y.write_bytes(b)
        for mode in ([], ["-c"], ["-e"], ["-b"], ["-w"], ["-n"]):
            check(*mode, x, y)

    # fetch seeks using the clipped line lengths once per range,
    # then consumes whole physical lines within that range.
    for length in (4095, 4096, 4097, 4100, 8192):
        prefix = b"x" * length + b"\n"
        x.write_bytes(prefix + b"old\nold2\nend\n")
        y.write_bytes(prefix + b"new\nnew2\nend\n")
        for mode in ([], ["-c"], ["-a"], ["-e"], ["-f"], ["-n"]):
            check(*mode, x, y)

    for _ in range(16):
        for path in (x, y):
            path.write_bytes(b"".join(rng.choices([b"a\n", b"b\n", b"b\n", b"c\n", b"z\n", b"\n"], k=30)))
        check(x, y)
    (left / "added").write_bytes(b"added\n")
    (left / "nested" / "sub").write_bytes(b"left\n")
    (right / "nested" / "sub").write_bytes(b"right\n")
    for files in ((left, right), (x, right), (left, y), (left / "added", right),
                  (left / "missing", right), (left, right / "missing"),
                  (x, left / "added", right), (x, x, y)):
        check(*files)
        check("-r", *files)
        check("-m", *files)
    check("-h")
    check(x)

    # dirstat retains link type even when the target is a directory.
    # A dangling link reaches open, and each directory read reports Bseek.
    if os.name == "posix":
        for side in ("links-a", "links-b"):
            base = Path(temp) / side
            (base / "sub").mkdir(parents=True)
            (base / "sub/data").write_text(side)
            (base / "alias").symlink_to("sub")
            (base / "dangling").symlink_to("missing")
        check("links-a/alias", "links-b/alias")
        check("links-a/dangling", "links-b/dangling")
        check("links-a", "links-b")
        check("-r", "links-a", "links-b")
        check(x, y, "links-a/alias")

    # A directory and a file of the same name compare against a file
    # nested one level deeper. Directory reports preserve trailing slashes.
    (left / "file").mkdir()
    (left / "file" / "file").write_bytes(b"original\n")
    (right / "file").write_bytes(b"changed\n")
    (right / "added").mkdir()
    for mode in ([], ["-r"], ["-m"], ["-n"], ["-c"], ["-e"]):
        for paths in (("left/", "right/"), ("left//", "right"),
                      ("left/common", "right/"), ("left/", "right/common"),
                      ("left/common", "left/added", "right/"),
                      ("left/common", "missing", "right"),
                      ("left/file", "right/file"), ("left/added", "right/added")):
            check(*mode, *paths)

    # Two operands are stat'ed up front, including a literal "-".
    check("-", y, data=b"input\n")
    check(x, "-", data=b"input\n")
    check("-", "-")

    # The installed reference crashes trying to create a temporary file
    # for a missing "-" in a longer list. Test the port's snapshot directly.
    (right / "-").write_bytes(b"old\n")
    (right / "common").write_bytes(x.read_bytes())
    target = os.fsencode(right / "-")
    for command in ((nine, "diff"), (nine.with_name("diff"),)):
        for paths in (("-", x, right), (x, "-", right)):
            for data, status, output in (
                (b"new\n", 1, b"diff - " + target + b"\n1c1\n< new\n---\n> old\n"),
                (b"old\n", 0, b""),
                (b"", 1, b"diff - " + target + b"\n0a1\n> old\n"),
            ):
                p = subprocess.run([*command, *paths], cwd=temp, input=data,
                                   capture_output=True, timeout=10)
                assert (p.returncode, p.stdout, p.stderr) == (status, output, b""), p

    # An existing file named "-" takes precedence over stdin.
    (Path(temp) / "-").write_bytes(b"literal\n")
    check("-", right / "-", data=b"old\n")
    check(x, "-", right, data=b"old\n")

    # A short pipe reaches EOF during the binary sample. The second
    # operand skips the sample if the first already established binary mode.
    if Path("/dev/stdin").exists():
        stream = "/dev/stdin"
        for file_data in (b"", b"abc\n", b"a\x00bcdef\n"):
            x.write_bytes(file_data)
            for data in (b"", b"abc\n", b"a\x00bcdef\n", b"x" * 1023):
                check(x, stream, data=data)
                check(stream, x, data=data)
        x.write_bytes(b"abc\n")
        for opt in ("-m", "-c", "-e", "-f", "-n", "-b", "-w"):
            check(opt, x, stream, data=b"abc\ndef\n")
            check(opt, stream, x, data=b"abc\ndef\n")

        # Fetching lines after a failed seek can yield undefined output
        # upstream. A full sample or larger must retain the snapshot.
        for size in (1024, 1025, 8192, 16384):
            data = b"abc\n" * (size // 4) + b"z" * (size % 4)
            x.write_bytes(data)
            for command in ((nine, "diff"), (nine.with_name("diff"),)):
                p = subprocess.run([*command, stream, x], cwd=temp, input=data,
                                   capture_output=True, timeout=10)
                assert (p.returncode, p.stdout, p.stderr) == (0, b"", b""), p
    if Path("/dev/null").exists():
        x.write_bytes(b"abc\n")
        check(x, "/dev/null")
        check("/dev/null", x)

    # Matching uses raw input bytes. Output through lib9 %s stops at
    # NUL, replaces malformed input and omits partial final runes.
    for a, b in (
        (b"a\xff\n", b"a\n"),
        (b"\x80x\n", b"y\n"),
        (b"\xe2\x82", b""),
        (b"\xc0\xaf", b"x"),
        (b"x\x00y\n", b"x\x00z\n"),
        (b"x\x00y\n", b"x\n"),
        (b"\xe2\x82x\n", b"abc\n"),
        (b"\xff\xf0\nabc\n", b"\xff\xf0\ndef\n"),
        (b"x\n" + b"y" * 4094 + "日本語".encode() + b"\n", b"new\n"),
    ):
        x.write_bytes(a)
        y.write_bytes(b)
        for mode in ([], ["-n"], ["-c"], ["-a"], ["-e"], ["-f"], ["-b"], ["-w"]):
            check(*mode, x, y)

    # A failed directory scan still tries the other operand. Recursive
    # traversal continues with the next sibling after an unreadable pair.
    if hasattr(os, "geteuid") and os.geteuid() != 0:
        (left / "z").write_bytes(b"later left\n")
        (right / "z").write_bytes(b"later right\n")
        for a, b in ((left / "nested", right / "nested"), (x, y)):
            mode = 0o700 if a.is_dir() else 0o600
            try:
                for amode, bmode in ((0, mode), (mode, 0), (0, 0)):
                    a.chmod(amode)
                    b.chmod(bmode)
                    check(a, b)
                    check("-r", left, right)
            finally:
                a.chmod(mode)
                b.chmod(mode)

    # diffreg prints binary notices immediately, ahead of any pending
    # Bprint text, including the unflushed tail of a large change.
    for name in ("x", "y"):
        base = Path(temp) / name
        base.mkdir()
        (base / "a").write_bytes(name.encode() + b"\n")
        (base / "b").write_bytes(name.encode() + b"\0binary\n")
        (base / "z").write_bytes(name.encode() + b"\0another\n")
    (Path(temp) / "x/c").touch()
    for mode in ((), ("-r",), ("-n",), ("-a",), ("-c",), ("-e",), ("-f",)):
        check(*mode, "x", "y")
        check(*mode, "x/a", "x/b", "x/missing", "x/z", "y")

    # The 8192-byte buffer drains before splitting a UTF-8 rune.
    (Path(temp) / "y/a").write_bytes("日月星".encode() * 10 + b"\n")
    for size in (4000, 4060, 4070, 4077, 4090):
        (Path(temp) / "x/a").write_bytes((b"x" * size + b"\n") * 2)
        check("x", "y")

    # Directly supplied filenames retain their raw bytes for lookup.
    # Directory children pass through lib9 %s when constructing the path,
    # which can select a different file than the raw directory entry.
    if os.name == "posix":
        import errno
        old, new = Path(temp) / "old", Path(temp) / "new"
        old.mkdir()
        new.mkdir()
        try:
            (old / os.fsdecode(b"only\xff")).write_bytes(b"old\n")
        except OSError as err:
            if err.errno not in (errno.EINVAL, errno.EILSEQ):
                raise
        else:
            for name in (b"a\xff", b"b\xe2\x82", b"m\xffore", b"bin\x80x"):
                before, after = b"old/" + name, b"new/" + name
                suffix = b"\x00binary\n" if name.startswith(b"bin") else b"\n"
                (Path(temp) / os.fsdecode(before)).write_bytes(b"old" + suffix)
                (Path(temp) / os.fsdecode(after)).write_bytes(b"new" + suffix)
                for mode in ("-n", "-c", "-m"):
                    check(mode, before, after)
                check(before, "new")
            (old / "a").write_bytes(b"other old\n")
            (new / "a").write_bytes(b"other new\n")
            check("old", "new")
            check("-nr", "old", "new")
            check(b"missing\xff", "new")
