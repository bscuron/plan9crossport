"""Compare manuscript macros, include boundaries and the installed manual corpus."""
from pathlib import Path
import os
import subprocess
import tempfile

root = Path(os.environ.get("PLAN9", "../plan9port")).resolve()
reference = root / "bin/deroff"
nine = Path(os.environ.get("NINE", "zig-out/bin/9")).absolute()


def check(data, *args):
    def run(*command):
        result = subprocess.run([*command, *args], input=data, capture_output=True, timeout=30)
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

with tempfile.TemporaryDirectory() as directory:
    file = Path(directory) / "source"
    file.write_bytes(b"first\npartial")
    suffix = Path(directory) / "suffix"
    suffix.write_bytes(b" line\nanother\n")
    check(b"", file, suffix)
    check(f".so {file}\n line\n.so {file}\n.nx {suffix}\nskipped\n".encode())
    check(b"", file.with_name("absent"))
    check(b"", "-ms", file.with_name("absent"))
check(b"", "-x")
check(b"", "-m")

# Preserve request boundaries in one invocation so spanning lines and
# persistent registers exercise the same state in both implementations.
pages = sorted((root / "man").glob("man[134789]/*.[134789]"))
assert pages
corpus = b"\n.PP\nSplittingWordFive\n.PP\n".join(page.read_bytes() for page in pages)
for mode in ([], ["-w"], ["-_"], ["-ms"], ["-mm"], ["-ml"]):
    check(corpus, "-i", *mode)
