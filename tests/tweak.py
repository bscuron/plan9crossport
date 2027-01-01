"""Compare subfont, face and cursor editing sessions with Plan 9 tweak on a private X server."""
import os
from pathlib import Path
import re
import runpy
import subprocess as sp
import time

fixture = runpy.run_path(str(Path(__file__).with_name("rio-reference.py")))
plan9 = Path(os.environ["PLAN9"]).resolve()
ported = Path(os.environ.get("NINE", "zig-out/bin/9")).resolve().with_name("tweak")
original = Path("src/font/lucm/latin1.9").read_bytes()


def exercise(exe, data, extra):
    with fixture["private_display"](plan9) as (screen, env, cwd):
        env.update(PLAN9_DISPLAY="x11", font="*default*")
        file = cwd / "test"
        file.write_bytes(data)
        for name, contents in extra.items():
            (cwd / name).write_bytes(contents)
        with sp.Popen([exe, "-W", "840x400", "test", *extra], env=env, cwd=cwd) as proc:
            try:
                for _ in range(50):
                    tree = sp.check_output(["xwininfo", "-root", "-tree"], env=env)
                    match = re.search(rb'(0x[0-9a-f]+) "tweak"', tree)
                    if match:
                        break
                    time.sleep(.1)
                else:
                    raise RuntimeError(f"{exe} did not open a window")
                screen.x.XSetInputFocus(screen.display, int(match[1], 16), 2, 0)
                time.sleep(.5)
                frames = {}

                def capture(name):
                    image = screen.snapshot(name)
                    frames[name] = b"".join(image.row(0, y, 840) for y in range(400))

                capture("initial")
                if data == original:
                    screen.click(1, 590, 24)  # Open the 'A' glyph.
                    capture("glyph")
                    screen.click(2, 3, 101)  # Set its top-left pixel.
                    capture("pixel")
                    screen.click(1, 520, 184)
                    capture("width-prompt")
                    screen.type("7\n")
                    capture("advance")
                screen.move(300, 180)
                screen.button(3, True)
                screen.move(300, 216)  # Select write, then point at the parent.
                screen.button(3, False)
                screen.click(3, 5, 20)
                capture("saved")
                saved = file.read_bytes()
                assert saved != data
                if data == original:
                    assert saved[-6 * (257 - 65) + 5] == 7
                return frames, saved
            finally:
                proc.terminate()
                proc.wait(timeout=5)


def compare(data, **extra):
    reference, expected = exercise(plan9 / "bin/tweak", data, extra)
    frames, saved = exercise(ported, data, extra)
    for stage, image in reference.items():
        assert frames[stage] == image, stage
    assert saved == expected


compare(original)
# The 16x16 cursor also opens an unnamed 32x32 version on startup.
cursor = b"{" + b"".join(b"0x%02X," % i for i in range(64)) + b"}"
large = b"".join(b"0x%02x, " % i for i in range(256))
face = Path("src/face/48x48x2/u/unknown.1").read_bytes()
compare(cursor, face=face, large=large, bad=b"0x00,0xff,0x00,")
compare(face, small=b"0x0f0f, \n" * 16, bad=b"0x0123456789,")
