"""Compare mk time decisions, recipe output and files against plan9port."""
import os
from pathlib import Path
import re
import subprocess
import tempfile

reference = Path(os.environ.get("PLAN9", "../plan9port")).resolve() / "bin/mk"
nine = Path(os.environ.get("NINE", "zig-out/bin/9")).absolute()


def check(source, stamps, *args):
    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory)
        (root / "mkfile").write_text(source)

        def run(*cmd):
            for path in root.iterdir():
                if path.name != "mkfile":
                    path.unlink()
            for name, stamp in stamps.items():
                path = root / name
                path.write_bytes(b"keep\x00me")
                os.utime(path, (stamp, stamp))
            result = subprocess.run([*cmd, *args], cwd=root, input=b"", capture_output=True, timeout=10)
            # Distinguish a real touch from a simulated one without requiring
            # processes launched on opposite sides of a second to agree.
            snapshot = {}
            for path in root.iterdir():
                if path.name != "mkfile":
                    mtime = path.stat().st_mtime
                    snapshot[path.name] = (path.read_bytes(), "now" if mtime > 1_000_000_000 else mtime)
            output = result.stdout
            if "-e" in args:
                # Simulated recipes use the current second in -e messages.
                output = re.sub(rb"\([1-9][0-9]{9}\)", b"(now)", output)
            return result.returncode, output, result.stderr, snapshot

        expected = run(reference)
        for cmd in ((nine, "mk"), (nine.with_name("mk"),)):
            got = run(*cmd)
            assert got == expected, (source, stamps, args, cmd, expected, got)


single = "out: src other\n\techo $prereq new=$newprereq\n"
for args in (("-t",), ("-n",), ("-n", "-t"), ("-n", "-a"), ("-t", "-a"),
             ("-wsrc", "-n"), ("-w", "src,other", "-n"), ("-wsrc", "-w", "other", "-t")):
    for stamp in (50, 200, 300):
        check(single, {"out": stamp, "src": 200, "other": 100}, *args)
check(single, {}, "-w", "src other", "-t")
check(single, {}, "-w")
check("all:V: out\n\techo ignored >ran\nout:Q:\n\techo ignored >ran\n", {}, "-t")
check("out:N: src\n", {"src": 200}, "-t")
check("out: src\n", {"src": 200}, "-t")
check("out:\n", {}, "-n")
check("out:V:\n\techo ignored >ran\n", {"out": 100}, "-t")
check("%.o: %.c\n\techo ignored >ran\n", {"λ.c": 200}, "-t", "λ.o")
check("'^(.*)[.]o$':R: '\\1.c'\n\techo ignored >ran\n", {}, "-t", "-wλ.c", "λ.o")

chain = "out: mid\n\techo out $newprereq\nmid: src\n\techo mid $newprereq\n"
for args in (("-n",), ("-t",), ("-n", "-i"), ("-n", "-wsrc"), ("-n", "-wmid"),
             ("-n", "-a"), ("-t", "-i"), ("-n", "-t", "-w", "src")):
    check(chain, {"out": 200, "src": 100}, *args)
    check(chain.replace("out: mid", "out: mid extra"),
          {"out": 200, "src": 100, "extra": 300}, *args)

for args in (("-e", "-n"), ("-e", "-t"), ("-e", "-n", "-a"), ("-e", "-n", "-i")):
    for stamp in (50, 200, 300):
        check(single, {"out": stamp, "src": 200, "other": 100}, *args)
    check(chain, {"out": 200, "src": 100}, *args)
    check(chain.replace("out: mid", "out: mid extra"),
          {"out": 200, "src": 100, "extra": 300}, *args)
    check("out:V:\n\techo out\n", {}, *args)
    check("out:N: src\n", {"src": 100}, *args)

shared = "a:V: common\n\techo a\nb:V: common\n\techo b\ncommon:V:\n\techo common\n"
for flags in ((), ("-s",)):
    for targets in (("a", "b"), ("a", "a"), ("x", "y"), ("x", "a", "y")):
        for args in (("-n",), ("-e", "-n"), ("-e", "-n", "-t")):
            check(shared, {"x": 100, "y": 200}, *flags, *args, *targets)
check(single, {"src": 200, "other": 100}, "-e")
check("out:QV: src\n\techo quiet\n", {"src": 100}, "-e")
for args in (("-e",), ("-e", "-n")):
    check(chain.replace("out: mid", "out: extra mid"),
          {"out": 200, "src": 100, "extra": 300}, *args)
