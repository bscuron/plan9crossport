"""Check ditroff command framing, font switches and output on a live pipe."""
import os
from pathlib import Path
import select
import subprocess

nine = Path(os.environ.get("NINE", "zig-out/bin/9")).absolute()
env = os.environ.copy()
env.pop("PLAN9", None)
cases = [
    (b"H1e2V-2.7s+5.5\ncA\n", b"H100V-2s5\ncA\n"),
    (b"H  1.2e2h-20V23v1\np01N  06\n", b"H120h-20V23v1\np1N6\n"),
    (b"12\xff\n", "12ÿ\n".encode()),
    (b"c cA\n#foo\0ignored\nD line\nn0 0\n", b"cA\n#fooD line\nn0 0\n"),
    (b"c\x80w\n", "c�w\n".encode()),
    (b" " * 8190 + "c漢\n".encode(), b" " * 8190 + "c漢\n".encode()),
]
for cmd in ((nine, "mnihongo"), (nine.with_name("mnihongo"),)):
    for data, expected in cases:
        p = subprocess.run(cmd, env=env, input=data, capture_output=True, timeout=10)
        assert (p.returncode, p.stdout, p.stderr) == (0, expected, b""), (cmd, p.stdout[:60], p.stderr)

    data = b"x 'font' 03 'Jp'\nf0x3\nH1e2h20V230cZ\nx font 3 Other\ncZ\n"
    out = subprocess.check_output(cmd, env=env, input=data, timeout=10)
    assert out.count(b"x X PS save 120 230 m\n") == 1, out
    assert out.endswith(b"x font 3 Other\ncZ\n"), out
    if os.name == "posix":
        with subprocess.Popen(cmd, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE) as p:
            p.stdin.write(b" " * 8193)
            p.stdin.flush()
            assert select.select([p.stdout], [], [], 5)[0], cmd
            first = os.read(p.stdout.fileno(), 8192)
            rest = p.communicate(timeout=5)[0]
            assert p.returncode == 0 and first + rest == b" " * 8193
