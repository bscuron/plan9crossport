"""Compare paint read diagnostics and failed interactive loads on a private X server."""
import os
from pathlib import Path
import re
import runpy
import subprocess as sp
import time

private_display = runpy.run_path(str(Path(__file__).with_name("rio-reference.py")))["private_display"]
plan9 = Path(os.environ["PLAN9"]).resolve()
original = plan9 / "bin/paint"
ported = Path(os.environ.get("PAINT", "zig-out/bin/paint")).resolve()
raw = b"         k8           0           0           4           1 "
compressed = b"compressed\n" + raw


def exercise(exe):
    with private_display(plan9) as (screen, env, cwd):
        env.update(PLAN9_DISPLAY="x11", font="*default*")
        failures = {}
        inputs = [
            ("empty", b""), ("short", raw + b"x"), ("header", raw[:20]),
            ("channel", raw.replace(b"k8", b"qq")), ("block", compressed),
            ("bad", compressed + b"          2           2 "),
            ("count", compressed + b"          1           0 "),
            ("missing", None), (".", None), ("-x", None), ("-", None),
        ]
        for name, data in inputs:
            if data is not None:
                (cwd / name).write_bytes(data)
        for args in [[name] for name, _ in inputs] + [["a", "b"], ["--", "-x"]]:
            p = sp.run(["paint", *args], executable=exe, env=env, cwd=cwd, capture_output=True, timeout=5)
            assert p.returncode == 1 and not p.stdout and p.stderr, (args, p)
            failures[tuple(args)] = p.stderr
        with sp.Popen([exe], env=env, cwd=cwd) as proc:
            try:
                for _ in range(50):
                    tree = sp.check_output(["xwininfo", "-root", "-tree"], env=env)
                    match = re.search(rb'(0x[0-9a-f]+) "paint"', tree)
                    if match:
                        break
                    time.sleep(.1)
                else:
                    raise RuntimeError(f"{exe} did not open a window")
                screen.x.XSetInputFocus(screen.display, int(match[1], 16), 2, 0)
                screen.move(140, 160)
                time.sleep(.5)
                frames = {}

                def capture(name):
                    image = screen.snapshot(name)
                    frames[name] = b"".join(image.row(120, y, 480) for y in range(130, 180))

                capture("before")
                screen.type("r")
                screen.type(" bad\n")
                capture("error")
                screen.type("\n")
                capture("dismissed")
                screen.type("w")
                capture("remembered")
                return failures, frames
            finally:
                proc.terminate()
                proc.wait(timeout=5)


errors, frames = exercise(original)
actual, images = exercise(ported)
for name in errors:
    assert errors[name] == actual[name], (name, errors[name], actual[name])
assert frames["before"] == frames["dismissed"] != frames["error"]
for name in frames:
    assert images[name] == frames[name], name
