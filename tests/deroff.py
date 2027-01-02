"""Compare manuscript macros, include boundaries and the installed manual corpus."""
from pathlib import Path
import os
import subprocess
import tempfile

root = Path(os.environ.get("PLAN9", "../plan9port")).resolve()
reference = root / "bin/deroff"
nine = Path(os.environ.get("NINE", "zig-out/bin/9")).absolute()


def check(data, *args, cwd=None):
    def run(*command):
        result = subprocess.run([*command, *args], input=data, capture_output=True, cwd=cwd, timeout=30)
        return result.returncode, result.stdout, result.stderr

    expected = run(reference)
    for command in ((nine, "deroff"), (nine.with_name("deroff"),)):
        actual = run(*command)
        if expected != actual:
            offset = next((i for i, pair in enumerate(zip(expected[1], actual[1])) if pair[0] != pair[1]),
                          min(len(expected[1]), len(actual[1])))
            raise AssertionError((command, args, data[:80], offset,
                                  expected[1][offset:offset+60], actual[1][offset:offset+60],
                                  expected[2], actual[2]))


cases = [
    "before\n.ce 2\nline one\nline two\nafter\n",
    "before\n.ce 3\nline one\n.ce 0\nafter\n",
    "before\n.ce 3\nline one\n.PP\nafter\n",
    "before\n.[\nref cite\n.],\nafter\n",
    "before\n.DS\ntext\n.EQ\nx+y,\n.EN\n.DE\nafter\n",
    "before\n.DS\nnested\n.DE\nafter\n",
    "before\n.nf\none\n.PP\nafter\n",
    "before\n.AL\none\n.AL\nnested\n.LE\nafter\n.LE\nend\n",
    "before\n.de macro\ntext\n.de nested\nsub\n..\n..\nafter\n",
    "before\n.EQ\ndelim $$\n.EN\ninline $x + y$ example\n",
    "before\n.PS\nbox \"quote text\"\n.PE\nafter\n",
    "before\n...\n.PP\nafter\n",
    "before\nso much\nlast line",
    "before\n.TS\nl l.\none\ttwo\n.TE\nafter\n",
    "before\n.TS\nl l.\none\ttwo\n.T&\nc c.\nthree\tfour\n.TE\nafter\n",
    "before\n.SH TITLE\nbody\n.PP\nnext\n",
    "before\n.RL\none\n.AL\nnested\n.LE\nafter\n.LE\nend\n",
    "before\n.MR sort 1 ,\n.IR cmp (1), \nafter\n",
]
for example in cases:
    for options in ([], ["-w"], ["-ms"], ["-mm"], ["-ml"]):
        check(example.encode(), *options)

# backsl recurses for sizes and inside delimited motion and width arguments.
# Nested escapes can use the same delimiter and share the output cursor.
nested = r"""one\h'abc\w'def'ghi'end
two\h'abc\'ghi'end
three\h'abc\(emghi'end
four\s\n(xxhello
five\s\w'abc'end
six\h'abc\s+1ghi'end
seven\h'abc\%ghi'end
eight\h'abc\s+1ghi\s-1'end
nine\s\s+1end
ten\hλabc\wλxyλdefλend
eleven\h'abc\s
3ihi'end
twelve\w|abc\h'\w|nested| x'!|zzz
thirteen\fλbar\(λδtail
"""
for mode in ([], ["-w"], ["-ms"], ["-mm"], ["-ml"]):
    check(nested.encode(), *mode)

with tempfile.TemporaryDirectory() as directory:
    file = Path(directory) / "source"
    file.write_bytes(b"first\npartial")
    suffix = Path(directory) / "suffix"
    suffix.write_bytes(b" line\nanother\n")
    check(b"", file, suffix)
    check(f".so {file}\n line\n.so {file}\n.nx {suffix}\nskipped\n".encode())
    check(b"", file.with_name("absent"))
    check(b"", "-ms", file.with_name("absent"))
    # Use short relative names to stay within getfname's 50-byte array.
    outer = Path(directory) / "outer"
    inner = Path(directory) / "inner"
    outer.write_bytes(b"outer\n.so inner\n.nx leaf\nskipped\n")
    inner.write_bytes(b"inner\n.so outer\n.EQ\nx+y\n.EN\n.TS\nl l.\na\tb\n.TE\n")
    (Path(directory) / "leaf").write_bytes(b"leaf $x$ end\npartial")
    data = b".EQ\ndelim $$\n.EN\n.so outer\n suffix $y$\n.so inner\nend\n"
    for mode in ([], ["-i"], ["-ms"], ["-w"], ["-ml"]):
        check(data, *mode, cwd=directory)
    check(b".nx inner\nskipped\n", "-ms", cwd=directory)
    for start, end in ((b".DS\n", b".DE\n"), (b".de xx\n", b".. stop\n"),
                       (b".ce 2\nfirst\n", b""), (b".PS\n", b".PE\n"),
                       (b".SH\n", b".PP\n"), (b".nf\n", b".fi\n")):
        inner.write_bytes(start)
        check(b"before\n.so inner\ncontinued\n" + end + b"after\n", "-ms", cwd=directory)
    for request in (b".so\tinner", b".so  \\comment", b".so .", b".nx\tinner",
                    b".nx .", b".nx \\comment", b".so missing\n.so missing",
                    b".de xx\nhidden\n..end", b".de xx\nhidden\n. .",
                    b".ce 1 extra", b".ce 2.5", b".ce 0 extra", b".PS malformed <end"):
        for mode in ([], ["-ms"]):
            check(b"before\n" + request + b"\nnext line\n.PP\nafter\n", *mode, cwd=directory)
    escapes = b"".join(b"text\\" + op + b"\n" for op in (b"", b"f", b"(", b"(a", b"*", b"h", b"h!a", b"$", b"n"))
    escapes += b"more\\s\n123words\ntail\\s\n"
    check(escapes, cwd=directory)
    check(escapes, "-ms", cwd=directory)
    for i in range(70):
        (Path(directory) / f"next{i}").write_text(f".nx next{i+1}\nskipped\n")
    (Path(directory) / "next70").write_text("last\n")
    check(b".so next0\nback\n", cwd=directory)
check(b"", "-x")
check(b"", "-m")

# Preserve request boundaries in one invocation so spanning lines and
# persistent registers exercise the same state in both implementations.
pages = sorted((root / "man").glob("man[134789]/*.[134789]"))
assert pages
corpus = b"\n.PP\nSplittingWordFive\n.PP\n".join(page.read_bytes() for page in pages)
for mode in ([], ["-w"], ["-_"], ["-ms"], ["-mm"], ["-ml"]):
    check(corpus, "-i", *mode)
