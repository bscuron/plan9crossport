"""Compare mapd with installed Plan 9 using generated indexed map patches."""
import math
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile

reference = Path(os.environ["PLAN9"]).resolve() / "bin/mapd"
candidate = Path(sys.argv[1]).resolve() / "bin/mapd"


def dataset(path):
    data = bytearray()
    index = []
    for i in range(-7, 9, 2):
        for j in range(-18, 18, 3):
            index.append(f"{i} {j} {len(data)}\n")
            a, b = (round(math.radians(v * 10 + 5) * 10000) for v in (i, j))
            # A polyline, a scaled delta record and an isolated point.
            data.extend(struct.pack("<bbhhhhhhh", i, j, 3, a, b,
                                    a + 100, b - 90, a + 120, b + 15))
            data.extend(struct.pack("<bbhhhbbbbbb", i, j, -3, a, b,
                                    -4, 2, 5, -33, 26, 47))
            data.extend(struct.pack("<bbhhh", i, j, 1, a, b))
            if i == -7 and j == -18:
                # Force a segment to span the file reader buffer.
                data.extend(struct.pack("<bbh", i, j, 2200))
                data.extend(struct.pack("<hh", a, b) * 2200)
    path.write_bytes(data)
    path.with_suffix(".x").write_text("".join(index))


def run(exe, args):
    env = dict(os.environ, MAP="patch", MAPDIR=str(maps))
    p = subprocess.run([exe, *args.split()], cwd=directory, env=env,
                       stdin=subprocess.DEVNULL, capture_output=True, timeout=5)
    return p.stdout, p.stderr, p.returncode


def check(args):
    if run(reference, args) != run(candidate, args):
        raise AssertionError(f"mapd {args}")


with tempfile.TemporaryDirectory() as directory:
    maps = Path(directory, "maps")
    maps.mkdir()
    dataset(maps / "patch")
    for projection in ["rectangular 0", "mercator", "orthographic", "albers 28 45",
                       "perspective 2 -v", "mercator -o 40 20 10 -r",
                       "orthographic -v", "tetra", "square"]:
        for options in ["", "-d 2", "-d 4", "-l -20 20 150 210", "-w -20 20 0 50",
                        "-p 12 5 80", "-m patch -C red -m patch",
                        "-k -60 60 -180 180 -w 14.9 15.1 4.9 5.1",
                        "-k -45 45 -20 20 -w 14.9 15.1 4.9 5.1"]:
            check(f"{projection} -g -b {options}")
    for flag in ["-w", "-l", "-k"]:
        for longitudes in ["-210 210", "-360 360", "-180 540"]:
            check(f"mercator -m {flag} -65 65 {longitudes} -g 30")
    check("mercator -m -o 0 -w 45 90 -180 180 -l -80 -60 -90 90")
    # An incomplete pair in cwd should not shadow the MAPDIR pair.
    Path(directory, "patch").write_bytes(b"")
    check("mercator -g -b")
    check("mercator -g -b -m patch")
    Path(directory, "patch.x").write_text("")
    check("mercator -g -b")
    check("mercator -g -b -m missing")
    if os.name == "posix":
        # An unreadable local index must not mask the readable MAPDIR pair.
        Path(directory, "patch.x").chmod(0)
        check("mercator -g -b -m patch")
print("mapd indexed patch comparisons passed")
