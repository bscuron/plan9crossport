"""Check look's binary search and interactive query semantics."""
import os
from pathlib import Path
import subprocess
import tempfile

reference = Path(os.environ.get("PLAN9", "../plan9port")).resolve() / "bin/look"
nine = Path(os.environ.get("NINE", "zig-out/bin/9")).absolute()


def check(data, *args):
    def run(*command):
        result = subprocess.run([*command, *args], input=data, capture_output=True, timeout=20)
        return result.returncode, result.stdout, result.stderr.replace(os.fsencode(reference), b"look")

    expected = run(reference)
    for command in ((nine, "look"), (nine.with_name("look"),)):
        actual = run(*command)
        if expected != actual:
            raise AssertionError((command, data[:60], args, expected, actual))


cases = [
    ("a\nab\nab\naba\nabb\nabc\nabd\nb\nbb\nc\ncc\nz\n", [], ["", "a", "ab", "abc", "az", "z"]),
    ("-20\n-10.3\n-10\n-3\n-0.1\n0\n00\n0.0\n.001\n.010\n1\n01.0\n2\n3.5\n4\n10\n12.12\n",
     ["-n"], ["-20", "-1", ".001", "0", "00", "10", "3.5", "+1", "1.0", "12.1"]),
    ("a;a\na;b\na;c\nb;a\nb;b\nc;d\n", ["-t;"], ["a", "a;c", "b", "b;a", "d"]),
    ("a\tfoo\na\tbar\na\tbar\nb\tbaz\n", [], ["a", "a\tfoo", "a\t", "b"]),
    ("AÀ\naa\na-a\na.a\nA_B\naBc\nB\nBa\n", ["-df"], ["AA", "Aà", "aa", "A-A", "A_B", "Ab", "B"]),
    ("a\nb\nc", [], ["a", "b", "c"]),
    ("a\n" + "b" * 4200 + "\nc\nd\n", [], ["a", "b", "c", "z"]),
    ("éê\nəp\n世界\n", [], ["e", "é", "世界"]),
    ("aa ☼bb\naa ☼cc\nab ☼dd\n", ["-t☼"], ["aa ", "aa ☼xx", "ab"]),
]

with tempfile.TemporaryDirectory() as directory:
    dictionary = Path(directory) / "words"
    for contents, options, queries in cases:
        dictionary.write_bytes(contents.encode())
        for exact in ([], ["-x"]):
            for query in queries:
                check(b"", *options, *exact, "--", query, dictionary)
            check(("\n".join(queries) + "\n").encode(), *options, *exact, "-i", dictionary)

    dictionary.write_bytes(b"".join(f"{n:08d}\tentry {n}\n".encode() for n in range(10000)))
    check(b"00000000\n00004096\n00009999\n00010000\n", "-i", dictionary)
    check(b"first\n" + b"x" * 50 + b"\n00000000\n", "-i", dictionary)
    check(b"", "missing", dictionary.with_name("absent"))

    # Interactive searches seek to the current end of the open file.
    # A stale midpoint starts the scan before the overlong record and
    # prevents it from reaching d. Test growth and truncation in place.
    if os.name == "posix":
        import select

        changed = b"a\n" + b"b" * 4000 + b"\n" + b"c\n" * 4096 + b"d\n"
        for initial in (b"a\nb\nc\n", b"a\n" + b"c\n" * 16000):
            for command in ((reference,), (nine, "look"), (nine.with_name("look"),)):
                dictionary.write_bytes(initial)
                proc = subprocess.Popen([*command, "-i", dictionary], stdin=subprocess.PIPE,
                                        stdout=subprocess.PIPE, stderr=subprocess.PIPE)
                try:
                    proc.stdin.write(b"a\n")
                    proc.stdin.flush()
                    assert select.select([proc.stdout], [], [], 5)[0], command
                    assert proc.stdout.readline() == b"a\n", command
                    dictionary.write_bytes(changed)
                    assert proc.communicate(b"d\n", timeout=5) == (b"d\n", b""), command
                    assert proc.returncode == 0
                finally:
                    proc.kill()
                    proc.wait()

    # Both reference query arrays have room for 49 runes and a terminator.
    for rune in ("a", "界"):
        key = rune * 49
        dictionary.write_bytes((key + "\n").encode())
        check(b"", "-x", key, dictionary)
        check((key + "\n").encode(), "-i", dictionary)
        check((key + rune + "\n").encode(), "-i", dictionary)

    # The C torune has no argv bounds check. Exercise longer keys only
    # against the safe implementation, keeping dictionary lines <4000 runes.
    for args, word, expected in (
        (["-x", "界" * 50], "界" * 50, True),
        (["-x", "a" * 3999], "a" * 3999, True),
        (["a" * 4001], "a" * 3999, False),
        (["-d", "a" + "-" * 5000 + "b"], "ab", True),
        (["-t:", "ab:" + "x" * 5000], "ab", True),
    ):
        line = (word + "\n").encode()
        dictionary.write_bytes(line)
        for command in ((nine, "look"), (nine.with_name("look"),)):
            p = subprocess.run([*command, *args, dictionary], capture_output=True, timeout=10)
            assert (p.returncode, p.stdout, p.stderr) == (int(not expected), line if expected else b"", b"")

    for option in ("-z", "-f界", "-é", "-Ā"):
        check(b"", option)
    check(b"", "a", directory)
    check(b"a\nb\nc\n", "-i", directory)

if Path("/dev/stdin").exists():
    # On a pipe Bseek's -1 base causes the rewind to begin one byte
    # into the first line. No second complete line means no match.
    for data in (b"", b"alpha\n", b"alpha\nbeta", b"alpha\nbeta\n", b"aaa\nbbb\nccc\n"):
        for key in ("", "a", "b"):
            check(data, key, "/dev/stdin")
    check(b"aaa\naaa\nbbb\n", "-x", "aa", "/dev/stdin")
    check(b"abc\nzzz\n", "b", "/dev/stdin")

    # Overlong probes do not set the Bio EOF flag. A rewind to the
    # first buffer may print the first line and diagnose the second twice.
    for second in (b"x" * 4000, b"x" * 4050, "é".encode() * 30 + b"x" * 3970):
        for key in ("", "a"):
            check(b"aa\n" + second + b"\n", key, "/dev/stdin")

    # The reference can repeat a failed seek indefinitely for later keys.
    # The port performs a single scan and must terminate.
    for command in ((nine, "look"), (nine.with_name("look"),)):
        p = subprocess.run([*command, "c", "/dev/stdin"], input=b"a\nb\nc\n",
                           capture_output=True, timeout=5)
        assert (p.returncode, p.stdout, p.stderr) == (0, b"c\n", b"")
if Path("/dev/null").exists():
    check(b"", "x", "/dev/null")

if os.name == "posix" and Path("/dev/fd").exists():
    import select

    # Each interactive lookup probes fresh data. Supply the second
    # batch only after the first response has been flushed.
    for command in ((reference,), (nine, "look"), (nine.with_name("look"),)):
        r, w = os.pipe()
        try:
            proc = subprocess.Popen([*command, "-i", f"/dev/fd/{r}"], pass_fds=(r,),
                                    stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                    stderr=subprocess.PIPE)
            try:
                for block, query in ((b"aaa\nbbb\nccc\n", b"aa\n"), (b"xxx\nyyy\nzzz\n", b"xx\n")):
                    os.write(w, block)
                    proc.stdin.write(query)
                    proc.stdin.flush()
                    assert select.select([proc.stdout], [], [], 5)[0], command
                    assert proc.stdout.readline() == query, command
                assert proc.communicate(timeout=5) == (b"", b""), command
                assert proc.returncode == 0
            finally:
                proc.kill()
                proc.wait()
        finally:
            os.close(r)
            os.close(w)
