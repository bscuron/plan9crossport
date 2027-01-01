"""Compare Plan 9 section framing using public, synthetic byte strings."""
import os
from pathlib import Path
import subprocess
import tempfile

ref = Path(os.environ.get("PLAN9", "../plan9port")).resolve() / "bin"
nine = Path(os.environ.get("NINE", "zig-out/bin/9")).absolute()
count = 0


def compare(name, args, data):
    global count
    def run(prefix):
        p = subprocess.run([*prefix, *args], input=data, capture_output=True, timeout=5)
        return p.returncode, p.stdout, p.stderr.replace(os.fsencode(prefix[-1]) + b": ", b"cmd: ", 1)
    expected = run([ref / name])
    for cmd in ([nine, name], [nine.with_name(name)]):
        got = run(cmd)
        assert got == expected, (name, args, len(data), got[0], got[1][:100],
                                 got[2], expected[0], expected[1][:100], expected[2])
    count += 1
    return expected[1]


with tempfile.TemporaryDirectory() as tmp:
    path = Path(tmp) / "sample"
    for name in ("pemencode", "pemdecode"):
        for args in ([], ["-x"], ["LABEL", path], ["LABEL", path, "extra"]):
            compare(name, args, b"")
    for n in (0, 1, 2, 3, 4, 5, 47, 48, 49, 95, 96, 97, 8192, 8193):
        raw = (bytes(range(256)) * 33)[:n]
        text = compare("pemencode", ["SAMPLE DATA"], raw)
        compare("pemdecode", ["SAMPLE DATA"], text)
    path.write_bytes(raw)
    compare("pemencode", ["SAMPLE DATA", path], b"ignored")
    path.write_bytes(text)
    compare("pemdecode", ["SAMPLE DATA", path], b"ignored")
    compare("pemdecode", ["NO MATCH"], text)
    compare("pemdecode", ["SAMPLE DATA"], b"junk\n" + text.replace(b"\n", b"\r\n") + text)
    compare("pemencode", ["--", "-test"], b"example")
print(count, "PEM comparisons passed")
