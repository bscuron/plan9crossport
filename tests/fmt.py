"""Compare formatting, file boundaries and diagnostics with plan9port fmt."""
import os
from pathlib import Path
import random
import subprocess
import tempfile

root = Path(os.environ.get("PLAN9", "../plan9port")).resolve()
nine = Path(os.environ.get("NINE", "zig-out/bin/9")).absolute()


def check(args, data=b"", tabstop="8"):
    def run(*command):
        result = subprocess.run([*command, *args], input=data, capture_output=True,
                                env=dict(os.environ, tabstop=tabstop), timeout=30)
        stderr = result.stderr.replace(os.fsencode(command[0]) + b":", b"fmt:")
        stderr = stderr.replace(b"usage: " + os.fsencode(command[0]) + b" ", b"usage: fmt ")
        return bool(result.returncode), result.stdout, stderr

    expected = run(root / "bin" / "fmt")
    for command in ((nine, "fmt"), (nine.with_name("fmt"),)):
        actual = run(*command)
        if expected != actual:
            for label, a, b in zip(("status", "stdout", "stderr"), expected, actual):
                if a != b:
                    index = next((i for i, (x, y) in enumerate(zip(a, b)) if x != y),
                                 min(len(a), len(b))) if isinstance(a, bytes) else 0
                    if isinstance(a, bytes):
                        a, b = a[index:index + 60], b[index:index + 60]
                    raise AssertionError((command, args, tabstop, label, index, a, b))


rng = random.Random(9)
words = ["café", "αβγ", "one", "日本語", "", "four", "\t", "a\x00b"]
sample = "\n".join(rng.choice([" ", "\t", "", "  ", " \t "]) +
                   " ".join(rng.choices(words, k=rng.randrange(15)))
                   for _ in range(350)).encode()
for args in ([], ["-j"], ["-i3"], ["-jl12"], ["-w", "20"], ["-i-2", "-l5"]):
    check(args, sample)
    check(args, sample, "4")
check(["-l12x"], sample)
check(["-l", "  7 words"], sample)
check(["-i", "-3 more"], sample)
check(["-l0"])
check(["-jz"])
check(["-w"])
check([], b"abc " * 30000 + b"\n" + b"x" * 20000)
with tempfile.TemporaryDirectory() as directory:
    path = Path(directory) / "words"
    path.write_bytes(sample)
    check([path, path])
    check([path, path.with_name("absent"), path])
    check([directory])
    check([directory, path])
    check([path, directory, path])

# Plan 9 atoi reads octal and hex, saturates at long limits and then
# narrows to int. Use width, not indentation, for large numeric inputs.
for number in ("0x5", "010", "08", "-0x20", "07x", "-4", "+3", "-2147483649",
               "2147483648", "4294967297", "4294967311", "-4294967293",
               "18446744073709551619", "9223372036854775813", "-9223372036854775809"):
    check(["-l", number], b"a b c d e f g h i j\n")
for number in ("010", "0x4", "4294967299"):
    check(["-i", number], b"a b c\n")
    check(["-l12"], b"\talpha beta gamma\n", number)

# The output formatter drops partial trailing runes even though utflen
# still counts those bytes when deciding where to wrap.
for data in (b"\xff", b"\xc0\xaf", b"a\xe2\x82", b"\x80x", b"x\x80",
             b"\xed\xa0\x80", b"\xc0x", b"\xef\xff\x80", b"\xffx\n\xf5\n",
             b"word\vword x\xff z\xf8a\n", b"\xf1\x83\x84\x85 \xfe\n",
             b"a\0b\n", b"\0a\n"):
    for options in ([], ["-l2"], ["-j"]):
        check(options, data)

# Column and right margin additions are signed int expressions in printwords.
for width, indent in (("2147483647", "1"), ("2147483646", "2"), ("2147483647", "-2")):
    check(["-l", width, "-i", indent], b"one two\nthree four\n")

if os.name == "posix":
    import resource
    import select
    import signal

    reference = root / "bin" / "fmt"
    ports = ((nine, "fmt"), (nine.with_name("fmt"),))
    with tempfile.TemporaryDirectory() as directory:
        missing = Path(directory, os.fsdecode(b"missing\xff"))
        check([missing])
        path = Path(directory, "input")
        path.write_bytes(b"word " * 2500 + b"last")

        def limited(cmd, args):
            def set_limit():
                signal.signal(signal.SIGXFSZ, signal.SIG_IGN)
                resource.setrlimit(resource.RLIMIT_FSIZE, (3, 3))

            with tempfile.TemporaryFile(dir=directory) as dest:
                p = subprocess.run([*cmd, *args], input=b"one two", stdout=dest,
                                   stderr=subprocess.PIPE, preexec_fn=set_limit, timeout=10)
                dest.seek(0)
                return p.returncode, dest.read(), p.stderr.replace(os.fsencode(cmd[0]) + b":", b"fmt:")

        for args in ([], [path], [path, missing, path]):
            expected = limited((reference,), args)
            for cmd in ports:
                assert limited(cmd, args) == expected, (cmd, args)

    def pipe(cmd):
        # Even multiple complete output blocks are held until input EOF.
        with subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE) as p:
            try:
                p.stdin.write(b"abcdefghij\n" * 1000)
                p.stdin.flush()
                assert not select.select([p.stdout], [], [], 0.2)[0], cmd
                out, err = p.communicate(b"last", timeout=10)
                return p.returncode, out, err
            finally:
                p.kill()
                p.wait()

    expected = pipe((reference,))
    for cmd in ports:
        assert pipe(cmd) == expected, cmd
