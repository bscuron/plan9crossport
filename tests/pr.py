"""Compare physical-line buffering, form feeds and incomplete pr columns."""
from pathlib import Path
import os
import subprocess
import tempfile
reference = Path(os.environ.get("PLAN9", "../plan9port")).resolve() / "bin/pr"
nine = Path(os.environ.get("NINE", "zig-out/bin/9")).absolute()


def check(data, options, files=()):
    def run(*command):
        args = options.split() if isinstance(options, str) else options
        result = subprocess.run([*command, *args, *files], input=data, capture_output=True, timeout=20)
        return result.returncode, result.stdout, result.stderr

    expected = run(reference)
    for cmd in ((nine, "pr"), (nine.with_name("pr"),)):
        actual = run(*cmd)
        if expected != actual:
            raise AssertionError((cmd, data, options, expected, actual))


for data in (
    b"x",
    b"1\n2",
    b"1\n2\n3\n4\n5",
    b"1\n2\n3\n4\n5\n6\n",
    b"aa\tbb\tcc\n\t\t4\n5\t6\n",
    b"a\b_cd\b\b\bX\t\nabc\r123\nlonggggg00\b\bZ\n",
    b"abc  \n  def\nxy\n   \nzz   \n  dd\nfoo\nend\n",
    b"1\f2\n3\f\n4\n\f5\n6\n",
):
    for options in (
        "-t", "-t2", "-t2b", "-t3b", "-ta2", "-t2b -n:2", "-t2b -s:",
        "-ta3 -s:", "-t2 -w15", "-t3b -w20", "-t2 -o3 -i", "-t2b -l3",
        "-t -i", "-t -e", "-t -w5", "-t -w5 -i", "-t -n:2", "-t -i -e",
        "-t -o3", "-t -d -l3", "-t -f -l3",
    ):
        check(data, options)

# A final form feed has no additional row at EOF. Tab expansion after a
# short column inherits the last input position until the next newline.
check(b"a\fb\nc\nd\fe\nf\f", "-t2b -s:")
check(b"left\f\tmore\nright", "-t2b -s:")
check(b"\x1b1  xhello\b\t  x\t\b\f\n", "-t -i -e")


with tempfile.TemporaryDirectory() as directory:
    for contents in (
        (b"a\nb\n", b"x"),
        (b"a\n", b""),
        (b"", b"a\nb\n"),
        (b"", b""),
        (b"a\nb\nc\n", b"", b"1\n2\n"),
        (b"a\nb\nc", b"x\n", b"1\n2\n"),
        (b"a\nb\nc\n", b"x", b"1\n2\n3\n"),
    ):
        files = []
        for index, data in enumerate(contents):
            path = Path(directory) / f"input {index}"
            path.write_bytes(data)
            files.append(path)
        for options in ("-tm -s:", "-tm -n:2 -s:", "-tm -l2 -s:", "-tm -w15 -i", "-tm -s -o3"):
            check(b"", options, files)
    check(b"stdin\n", "-tm -s:", ["-", *files])
    check(b"stdin\n", "-t", [*files, "-"])
    check(b"", "-tm", [Path(directory) / "absent", *files, Path(directory) / "absent2"])
check(b"no title\n", "-t -h")

# put() clips separators at the end of a column, including the
# separator after a line number in the next across-mode cell.
for options in ("-ta2 -w5 -s:", "-ta2 -w7 -s:", "-ta2 -w10 -n:2 -s:",
                "-ta2 -w7 -n:1 -i", "-t2 -w10 -n:1 -s:"):
    check(b"abc\nxyz\n123\n", options)

# A merge file ending without a newline supplies one while any other
# file is still active. The following tab starts at position zero.
with tempfile.TemporaryDirectory() as directory:
    files = [Path(directory) / str(i) for i in range(3)]
    for path, text in zip(files, (b"abc", b"\td\ne", b" z\n")):
        path.write_bytes(text)
    for options in ("-tm -s:", "-tm -s: -l1", "-tm -w7 -s:", "-tm -n:2 -w13 -s:",
                    "-tm -o2 -i -s:", "-tm -l1 -f", "-tm -w16 -i -e"):
        check(b"", options, files)

# The down-column buffer uses floor(body / 2) rows for -d. On odd
# lengths the extra display row runs out of data and stops the file.
for data in (b"1\n2\n3\n4\n5\n6\n7\n8\n9\n", b"a\fb\nc\nd\fe\nf\n5\n6\n7\n8\n"):
    for options in ("-t2 -l1 -d", "-t2 -l3 -d", "-t2 -l5 -d", "-t2 -l6 -d",
                    "-t2 -l7 -d", "-t2 -l5 -d +2", "-t2 -l5 -d -f -p",
                    "-ta2 -l5 -d", "-t2 -l3 -d -b"):
        check(data, options + " -s:")

# Fixed timestamps keep header comparison independent of the wall clock.
with tempfile.TemporaryDirectory() as directory:
    files = [Path(directory) / name for name in ("first file", "second file")]
    for path, timestamp in zip(files, (951782400, 1234567890)):
        path.write_bytes(b"first\nsecond\nthird\nfourth\nfifth\nsixth\n")
        os.utime(path, (timestamp, timestamp))
    for options in ("-l13 -d -2", "-l12 -d -2", "-l14 -d -2", "-l11 -d -2",
                    "-l15 -h custom -o8 -i", "-l12 -n:2 -d +2", "-l14 -n:2 -d -p -f"):
        check(b"", options, files)

# die() reports the message on stderr but puts the newline on stdout.
for options in ("-tq", "-t2 -w2", "-t2 -n:2 -w5"):
    check(b"x\n", options)
with tempfile.TemporaryDirectory() as directory:
    path = Path(directory) / "file"
    path.write_bytes(b"text\n")
    check(b"", "-tm", [path] * 9)
    check(b"", "-tm", [path] * 10)
    check(b"", "-tm -w1", [path] * 10)
    check(b"", "-tm", [Path(directory) / "missing"] + [path] * 9)

# Width limits printable columns. Unexpanded tabs, carriage returns
# and backspaces can fill the page buffer before the columns are full.
for options, limit in (("-t2 -l2 -w5", 17), ("-t2 -l2 -w6", 20),
                       ("-t2 -l2 -w5 -n:1", 11), ("-t2 -l3 -d -w5", 11)):
    for n in (limit - 1, limit, limit + 1):
        check(b"\t" * n + b"\n", options)
for data in (b"\b" * 20, b"a\b" * 10, b"x" * 4096, b"\r" * 17,
             b"a\n" * 4 + b"\t" * 17, b"\t" * 9 + b"\n" + b"\t" * 8):
    check(data + b"\n", "-t2 -l2 -w5")

# pr.c uses Bungetc after reading the first rune. Only buffered down
# columns lose the leading bytes of a multibyte rune, once per file.
for rune in ("å", "漢", "🍅"):
    for options in ("-t2", "-t2b -s:", "-ta2 -s:", "-t"):
        check(f"{rune}first\nsecond{rune}\n".encode(), options)
        check(f"x{rune}first\n{rune}second\n".encode(), options)
        check(rune.encode(), options)

# A balanced final page containing just an incomplete line has no rows.
# Padding still applies to the preceding complete odd page.
for options in ("-t2b -l2 -s: -p", "-t2b -l2 -s: -p -f", "-t2b -l2 -s: -p +2"):
    check(b"1\n2\n3\n4\npartial", options)

# A second numeric tab or numbering option changes the width while
# retaining the character previously supplied to intopt.
for options in ("-te:2 -e4", "-te:2 -e", "-ti.4 -i2", "-ti.4 -i",
                "-tn:1 -n2", "-tn:1 -n", "-t2 -n:2 -n3 -s:", "-ti.4 -o10 -i2"):
    check(b"a:b_c\td    e            f\nfoo\nbar\n", options)

with tempfile.TemporaryDirectory() as directory:
    path = Path(directory) / "file"
    path.write_bytes(b"hello\n")
    for options in ("-t", "-t2", "-ta2", "-tm"):
        check(b"", options, [directory, path])
        check(b"", options, [path, directory])

# Numbering skips a bare form feed, even on suppressed pages.
for options in ("-t -l4 -n:2 -f +2", "-ta -l4 -n:1 +3", "-t -l3 -n:2 +2 -d"):
    check(b"\f\f1234\n\f\fabc\n\nz\t13\nabc\n", options)

# get() expands the requested tab character before recognizing a page
# break. Buffered down columns still partition by physical newline first.
# put() counts newlines used as separators against the page length.
for data in (b"a\fb\ncd\f\nef\nzz", b"1\n2\n3\n4\n5\n6\n7\n8\n9\n"):
    for column_mode in ("-t", "-t2", "-ta2", "-t2b"):
        for option in ("-e\f3", "-e\n3", "-s\f", "-s\n", "-n\f2", "-n\n2"):
            check(data, [column_mode, "-l3", option])

check(b"1\n2\n3\n", ["-t2", "-l3", "-s\n"])

# An incomplete final rune cannot keep the merge alive and introduce
# another separator at an exact page boundary.
with tempfile.TemporaryDirectory() as directory:
    paths = [Path(directory) / str(i) for i in range(2)]
    paths[1].write_bytes(b"")
    for suffix in (b"\xe2", b"\xe2\x82", b"\xf0\x9f\x8d", "日".encode()):
        paths[0].write_bytes(b"a\n" + suffix)
        check(b"", "-tm -l1 -s:", paths)

# pr flushes a completed page after get(0) reads ahead on the next
# page. Buffered down columns need the next full physical page first.
if os.name == "posix":
    import select
    for options, initial, more, early, tail in (
        ("-t -l2", b"1\n2\n3", b"x", b"1\n2\n", b"3x"),
        ("-ta2 -l1 -s:", b"a\nb\nx\xe6\x97", b"\xa5", b"a:b\n", "x日".encode()),
        ("-t -f", b"a\fx", b"y", b"a\f", b"xy"),
        ("-t2 -l2 -s:", b"a\nb\nc\nd\nx\ny\nz\nw", b"\n", b"a:c\nb:d\n", b"x:z\ny:w\n"),
    ):
        for cmd in ((reference,), (nine, "pr"), (nine.with_name("pr"),)):
            child = subprocess.Popen([*cmd, *options.split()], stdin=subprocess.PIPE,
                                     stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            try:
                child.stdin.write(initial)
                child.stdin.flush()
                assert not select.select([child.stdout], [], [], 0.05)[0], (cmd, options)
                child.stdin.write(more)
                child.stdin.flush()
                assert select.select([child.stdout], [], [], 5)[0], (cmd, options)
                assert os.read(child.stdout.fileno(), 8192) == early, (cmd, options)
                assert child.communicate(timeout=5) == (tail, b""), (cmd, options)
                assert child.returncode == 0
            finally:
                if child.poll() is None:
                    child.kill()
                    child.wait()

# Grouped h flags each reduce the argument count while consulting
# the same next word. Separate options each consume their own title.
with tempfile.TemporaryDirectory() as directory:
    paths = [Path(directory) / name for name in ("a", "b", "c")]
    for path in paths:
        path.write_text(path.name + "\n")
        os.utime(path, (951782400, 951782400))
    for args in (["-hh", "title"], ["-hHh", "title"], ["-thh", "title"],
                 ["-h", "one", "-h", "two"], ["-hh", "title", "-l11"]):
        check(b"", args, paths)
    if os.name == "posix":
        for title in (b"x\xffmore", b"cut\xe2\x82"):
            check(b"", ["-h", title], paths[:1])
            check(b"", "-t", [os.fsencode(directory) + b"/" + title])

# Separator and input-tab options use one signed byte. Output tabs
# pass through Bputc, while separators go through Bputrune.
if os.name == "posix":
    for arg in (b"-s\xff", b"-n\xff", b"-s\x80", b"-n\x80", b"-e\xc3", b"-i\xc3"):
        check(b"a\xc3\x83       b\nx\n", ["-ta2", arg])
        check(b"1234\nabcd\n", ["-ta2", "-w9", arg])

# The pinned executable dereferences an unopened stream for -m without
# operands. The port treats this as the normal implicit stdin case.
for cmd in ((nine, "pr"), (nine.with_name("pr"),)):
    result = subprocess.run([*cmd, "-tm"], input=b"one\ntwo\n", capture_output=True, timeout=10)
    assert (result.returncode, result.stdout, result.stderr) == (0, b"one\ntwo\n", b"")
