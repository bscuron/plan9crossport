"""Compare spell's rc argument routing and sprog's dictionary and Bio behavior."""
import os
from pathlib import Path
import re
import subprocess
import tempfile

plan9 = Path(os.getenv("PLAN9", "../plan9port")).resolve()
nine = Path(os.getenv("NINE", "zig-out/bin/9")).absolute()
env = dict(os.environ, PLAN9=str(plan9), PATH=str(plan9 / "bin") + os.pathsep + os.environ["PATH"])


def compare(name, data, *args):
    def run(*command):
        p = subprocess.run([*command, *args], input=data, capture_output=True, env=env, timeout=30)
        return p.returncode, p.stdout, p.stderr

    expected = run(plan9 / "bin" / name)
    for cmd in ((nine, name), (nine.with_name(name),)):
        actual = run(*cmd)
        for stream, ref, got in zip(("status", "stdout", "stderr"), expected, actual):
            if ref == got:
                continue
            if stream != "status":
                n = next((i for i, (x, y) in enumerate(zip(ref, got)) if x != y), min(len(ref), len(got)))
                ref, got = ref[n:n + 80], got[n:n + 80]
            raise AssertionError((cmd, args, stream, ref, got))


# Large enough for verbose derivations to interrupt several Bio flushes.
words = set()
for page in Path("man").glob("man*/*"):
    if page.is_file():
        words.update(re.findall(rb"[A-Za-z']{2,}", page.read_bytes()))
assert len(words) > 10000
corpus = b"\n".join(sorted(words)) + b"\n"
for opt in ("-C", "-bC", "-v", "-bv", "-x"):
    compare("sprog", corpus, opt)

sample = b"Calling\nJoy\nChanging\nphonogram\ncardiograms\ncryptogram\nsubmitted\ncolour\ncolor\nwrongg\n"
for opt in ("-v", "-C", "-x", "-", "--", "-z", "-f", "unexpected"):
    compare("sprog", sample, opt)
for size in (8191, 8192):
    compare("sprog", b"first\n" + b"x" * size + b"\nafter\n", "-C")
compare("sprog", b"abc\0zz\nbad\xff\n\nzz\nunterminated")
compare("sprog", b"1:2:words\n1:3:wrongg\nbroken\n1:4:wrongg\n", "-aCv")
for opts in ((), ("-f",), ("-f", "-b"), ("-f", "-v", "src/brspell"), ("-f", "-f", "src/amspell")):
    compare("spell", sample + sample, *opts)

with tempfile.TemporaryDirectory() as d:
    path = Path(d) / "dict"
    header = b"\x00\x01\x00\x00\x00\x04"
    for data in (b"", header[:3], header + b"\x80\x00cat\x80\x00dog",
                 header + b"\x80\x00dog\x80\x00cat", header + b"0" * 300000):
        path.write_bytes(data)
        compare("sprog", b"cat\ndogs\ncats\nmouse\n", "-f", path)

# Codes and derivations should be visible while the input pipe is still open.
if os.name == "posix":
    import select

    for cmd in ((plan9 / "bin/sprog",), (nine, "sprog"), (nine.with_name("sprog"),)):
        for flag, expected in (("-c", b"+"), ("-v", b"+s\twords\n")):
            with subprocess.Popen([*cmd, flag], stdin=subprocess.PIPE, stdout=subprocess.PIPE, env=env) as p:
                p.stdin.write(b"words\n")
                p.stdin.flush()
                assert select.select([p.stdout], [], [], 5)[0], cmd
                assert os.read(p.stdout.fileno(), 128) == expected, cmd
                assert p.communicate(timeout=5)[0] == b"" and p.returncode == 0
        # Brdline stops at capacity without waiting for EOF or an 8193rd byte.
        with subprocess.Popen([*cmd, "-C"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, env=env) as p:
            p.stdin.write(b"x" * 8192)
            p.stdin.flush()
            assert p.wait(timeout=5) == 0 and p.stdout.read() == b"", cmd
