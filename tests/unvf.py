"""Compare upas/unvf attachment decoding with the local C source."""
import os
from pathlib import Path
import random
import shutil
import subprocess
import tempfile

plan9 = Path(os.environ["PLAN9"]).resolve()
nine = Path(os.environ.get("NINE", "zig-out/bin/9")).resolve()
env = dict(os.environ, PATH=str(plan9 / "bin") + os.pathsep + os.environ["PATH"])
field = b"Content-Transfer-Encoding: "
cases = [
    b"", b"Subject: empty\n", b"\nplain\n--boundary\nlast",
    b"\nplain\0hidden\nend", field + b"base64\r\n\r\nQUJD\r\n",
    field + b"BASE64\n\nQUJD\n--end\n",
    field.lower() + b"base64\n\nAAEC\nZg==\n--end\nbad",
    field + b"quoted-printable\n\none= \t\r\ntwo=3D=0a=\n=FF\n=F",
    field + b"base64\n" + field + b"8bit\n\nraw\n--end\n",
    field + b"quoted-printable\n\n=00=Af=\n--end\n",
    b"X: " + b"x" * 20000 + b"\n" + field + b"base64\n\n" + b"QUJD" * 10000,
]
rng = random.Random(9)
for encoding in (b"base64", b"quoted-printable", b"8bit"):
    for width in (1, 3, 70, 76, 8191, 8192, 8193, 17000):
        body = bytes(rng.choices(b"ab01234Fd=+/? \r\t\xff", k=width))
        cases.append(field + encoding + b"\n\n" + body + b"\n--end\nlast\n")

with tempfile.TemporaryDirectory() as tmp:
    shutil.copy(plan9 / "src/cmd/upas/vf/unvf.c", tmp)
    for cmd in (["9c", "unvf.c"], ["9l", "-o", "unvf", "unvf.o", "-l9"]):
        subprocess.run(cmd, cwd=tmp, env=env, check=True)
    for i, data in enumerate(cases):
        def invoke(cmd):
            p = subprocess.run(cmd, cwd=tmp, input=data, capture_output=True, check=True, timeout=10)
            return p.stdout, p.stderr
        expected = invoke(["./unvf"])
        for cmd in ([nine, "upas/unvf"], [nine.parent / "upas/unvf"]):
            actual = invoke(cmd)
            assert actual == expected, (i, cmd, len(actual[0]), len(expected[0]), actual[1][:200])
print(f"{len(cases) * 2} unvf comparisons passed")
