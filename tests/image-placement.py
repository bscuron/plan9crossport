"""Compare libdraw -W image bounds and pixels on private Xvfb."""
import os
from pathlib import Path
import re
import runpy
import shutil
import struct
import subprocess as sp
import time

private_display = runpy.run_path(str(Path(__file__).with_name("rio-reference.py")))["private_display"]
plan9 = Path(os.environ["PLAN9"]).resolve()
ported = Path(os.environ.get("NINE", "zig-out/bin/9")).resolve().parent
source = plan9 / "bin"


def check(program, data, spec):
    with private_display(plan9) as (screen, env, cwd):
        env["PLAN9_DISPLAY"] = "x11"
        (cwd / "input").write_bytes(data)
        p = sp.Popen([program, "-W", spec, "input"], cwd=cwd, env=env)
        try:
            for _ in range(80):
                tree = sp.check_output(["xwininfo", "-root", "-tree"], env=env, text=True)
                match = re.search(r'(0x[0-9a-f]+).*320x240\+20\+30', tree)
                if match:
                    break
                time.sleep(.05)
            else:
                raise AssertionError((program, spec, tree))
            hints = sp.check_output(["xprop", "-id", match[1], "WM_NORMAL_HINTS"], env=env)
            time.sleep(.4)
            shot = screen.snapshot(program.name)
            return hints, b"".join(shot.row(20, y, 320) for y in range(30, 270))
        finally:
            p.kill()
            p.wait()


ppm = b"P6\n16 16\n255\n" + b"\xff\0\0" * 256
bmp = struct.pack("<2sIII IiiHHIIiiII", b"BM", 822, 0, 54, 40, 16, 16, 1, 24, 0, 768, 0, 0, 0, 0)
images = {"ppm": ppm, "bmp": bmp + b"\0\0\xff" * 256, "yuv": bytes([128, 80]) * 720 * 486}
if shutil.which("cjpeg"):
    images["jpg"] = sp.check_output(["cjpeg"], input=ppm)
with private_display(plan9) as (_, env, cwd):
    env["PLAN9_DISPLAY"] = "x11"
    raw = sp.check_output([source / "ppm", "-c"], input=ppm, cwd=cwd, env=env)
    for fmt in ("png", "gif", "ico"):
        images[fmt] = sp.check_output([source / ("to" + fmt)], input=raw, cwd=cwd, env=env, timeout=5)

for i, (fmt, data) in enumerate(images.items()):
    spec = "320x240@20,30" if i % 2 == 0 else "20 30 340 270"
    a, b = (check(directory / fmt, data, spec) for directory in (source, ported))
    assert a[0] == b[0], (fmt, a[0], b[0])
    if fmt == "bmp":
        # bmp.c's eresized never draws the loaded image. Keep the port's
        # visible BMP at the same origin as the other RGB viewers.
        assert b[1][:3] == b"\xff\0\0"
    elif fmt != "ico":  # ico uses a thumbnail browser.
        assert a[1] == b[1], (fmt, sum(x != y for x, y in zip(a[1], b[1])))

# Formats converted without a display must not parse -W.
for flag in ("-9", "-c", "-d"):
    a, b = (sp.run([directory / "ppm", flag, "-Wbad"], input=ppm, capture_output=True, timeout=5)
           for directory in (source, ported))
    assert (a.returncode, a.stdout, a.stderr) == (b.returncode, b.stdout, b.stderr), flag

with private_display(plan9) as (_, env, cwd):
    env["PLAN9_DISPLAY"] = "x11"
    errors = []
    for directory in (source, ported):
        program = directory / "ppm"
        p = sp.run([program, "-Wbad"], input=ppm, capture_output=True, cwd=cwd, env=env, timeout=5)
        errors.append((p.returncode, p.stderr.replace(os.fsencode(program), b"command")))
    assert errors[0] == errors[1] and errors[0][0] == 1, errors
