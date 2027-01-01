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


def exercise(exe, data, extra, sweep, startup=False):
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

                if sweep:
                    screen.move(8, 25)
                    screen.click(1, 8, 25)  # First click arms the crosshair.
                    frames["crosshair"] = screen.pointer("crosshair")
                    screen.move(6, 22)
                    screen.button(1, True)
                    screen.move(22, 38)
                    time.sleep(.2)
                    frames["box-pointer"] = screen.pointer("box-pointer")
                    capture("sweeping")
                    screen.button(1, False)
                    capture("magnified")
                    screen.move(300, 180)
                    screen.button(3, True)
                    frames["menu-origin"] = screen.pointer_state()[:2]
                    capture("menu-open")
                    screen.move(300, 234)  # Select copy.
                    time.sleep(.2)
                    capture("menu-copy")
                    screen.button(3, False)
                    frames["copy-pointer"] = screen.pointer("copy-pointer")
                    screen.move(7, 24)
                    screen.button(3, True)
                    screen.move(17, 33)
                    time.sleep(.2)
                    capture("source")
                    screen.button(3, False)
                    screen.move(32, 45)
                    time.sleep(.2)
                    capture("destination")
                    screen.button(3, True)
                    screen.button(3, False)
                    capture("copied")
                    frames["restored"] = screen.pointer("restored")
                    assert frames["copied"] != frames["magnified"]
                    # Reopen on the last hit, clamped to the bottom right.
                    screen.move(836, 396)
                    screen.button(3, True)
                    frames["edge-origin"] = screen.pointer_state()[:2]
                    capture("menu-edge")
                    screen.move(700, 250)
                    time.sleep(.2)
                    capture("menu-outside")
                    screen.button(3, False)
                    capture("menu-canceled")
                    assert frames["menu-canceled"] == frames["copied"]
                    return frames, None

                capture("initial")
                if startup:
                    return frames, None
                if data == original:
                    screen.click(1, 590, 24)  # Open the 'A' glyph.
                    capture("glyph")
                    screen.click(2, 3, 101)  # Set its top-left pixel.
                    capture("pixel")
                    screen.click(1, 520, 184)
                    capture("width-prompt")
                    frames["busy"] = screen.pointer("busy")
                    screen.type("7\n")
                    capture("advance")
                    for x, y, value, stage in [
                        (20, 8, "21", "bad-mag"),
                        (20, 74, "9", "bad-depth"),
                        (20, 74, "3", "bad-channel"),
                        (316, 89, "99", "bad-ascent"),
                        (330, 184, "4", "read-only"),
                        (20, 8, "5px", "decimal-prefix"),
                    ]:
                        screen.click(1, x, y)
                        screen.type(value + "\n")
                        capture(stage)
                screen.move(300, 180)
                screen.button(3, True)
                screen.move(300, 216)  # Select write, then point at the parent.
                screen.button(3, False)
                frames["sight"] = screen.pointer("sight")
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


def compare(data, sweep=False, **extra):
    reference, expected = exercise(plan9 / "bin/tweak", data, extra, sweep)
    frames, saved = exercise(ported, data, extra, sweep)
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
compare(face, sweep=True)

# tget clears %r before reading a new bitmap. Compare the whole editor,
# including the status line and the document successfully loaded before it.
raw = b"         k8           0           0           4           1 "
compressed = b"compressed\n" + raw
for stage, payload in [
    ("short-prefix", b""),
    ("short-header", raw[:18]),
    ("short-pixels", raw + b"x"),
    ("batch-count", b"         k8           0           0        1000          70 " + bytes(65002)),
    ("upload-width", b"         k8           0           0       65468           1 " + bytes(65468)),
    ("read-width", b"         k8           0           0       65469           1 "),
    ("bad-channel", raw.replace(b"k8", b"qq")),
    ("bad-maxy", compressed + b"          2           1 "),
    ("bad-count", compressed + b"          1           0 "),
    ("short-block", compressed + b"          1           2 x"),
    ("short-metrics", raw + b"abcd" + b"          1           1           1 x"),
]:
    args = (raw + b"abcd", {"bad": payload}, False)
    expected = exercise(plan9 / "bin/tweak", *args, startup=True)
    assert exercise(ported, *args, startup=True) == expected, stage
