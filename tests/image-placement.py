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
        if spec is not None:
            x, y, width, height = 20, 30, 320, 240
        elif program.name in ("yuv", "ico"):
            x, y, width, height = 0, 0, 900, 600
        else:
            x, y, width, height = 0, 0, 16, 16
        flags = [] if spec is None else ["-W", spec]
        files = ["input"]
        if program.name == "ppm":
            (cwd / "second").write_bytes(b"P6\n32 24\n255\n" + b"\0\xff\0" * (32 * 24))
            files.append("second")
        p = sp.Popen([program, *flags, *files], cwd=cwd, env=env)
        try:
            for _ in range(80):
                tree = sp.check_output(["xwininfo", "-root", "-tree"], env=env, text=True)
                match = re.search(rf'(0x[0-9a-f]+).* {width}x{height}\+{x}\+{y}', tree)
                if match:
                    break
                time.sleep(.05)
            else:
                raise AssertionError((program, spec, tree))
            hints = sp.check_output(["xprop", "-id", match[1], "WM_NORMAL_HINTS"], env=env)
            time.sleep(.4)

            def pixels(stage):
                shot = screen.snapshot(program.name + stage)
                return b"".join(shot.row(x, row, width) for row in range(y, y + height))

            frame = pixels("-initial")
            if program.name == "ico":
                screen.move(x + 10, y + 24)
                time.sleep(.15)
                hover = pixels("-hover")
                assert hover != frame
                frame += hover
            if program.name == "ppm":
                screen.x.XSetInputFocus(screen.display, int(match[1], 16), 2, 0)
                screen.type(" ")
                if spec is None:
                    width, height = 32, 24
                tree = sp.check_output(["xwininfo", "-root", "-tree"], env=env, text=True)
                assert f" {width}x{height}+{x}+{y}" in tree, tree
                second = pixels("-second")
                assert second[:3] == b"\0\xff\0"
                frame += second
            # A static image redraws in place after a user resize.
            width, height = 217, 93
            screen.x.XResizeWindow(screen.display, int(match[1], 16), width, height)
            screen.x.XSync(screen.display, 0)
            time.sleep(.3)
            tree = sp.check_output(["xwininfo", "-root", "-tree"], env=env, text=True)
            assert f" {width}x{height}+{x}+{y}" in tree, tree
            frame += pixels("-resize")
            return hints, frame
        finally:
            p.kill()
            p.wait()


def check_resize(program, data, explicit):
    """An unforced animation reissues drawresizewindow on every new frame."""
    with private_display(plan9) as (screen, env, cwd):
        env["PLAN9_DISPLAY"] = "x11"
        flags = ["-W320x240@20,30"] if explicit else []
        live = program.name == "jpg"
        if live:
            flags.append("-F")
        else:
            (cwd / "animation").write_bytes(data)
            flags.append("animation")
        p = sp.Popen([program, *flags], cwd=cwd, env=env, stdin=sp.PIPE)
        try:
            if live:
                p.stdin.write(data * 2)
                p.stdin.flush()
            native = "16x32+0+0" if live else "16x16+0+0"
            initial = "320x240+20+30" if explicit else native
            for _ in range(80):
                tree = sp.check_output(["xwininfo", "-root", "-tree"], env=env, text=True)
                match = re.search(r'(0x[0-9a-f]+).* ' + re.escape(initial), tree)
                if match:
                    break
                time.sleep(.05)
            else:
                raise AssertionError((program, tree))
            screen.x.XMoveResizeWindow(screen.display, int(match[1], 16), 32, 44, 130, 110)
            screen.x.XSync(screen.display, 0)
            if live:
                p.stdin.write(data * 2)
                p.stdin.flush()
            time.sleep(.5)
            tree = sp.check_output(["xwininfo", "-root", "-tree"], env=env, text=True)
            expected = "130x110+32+44" if explicit else native
            assert " " + expected in tree, (program, flags, tree)
        finally:
            p.kill()
            p.wait()
            p.stdin.close()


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

    (cwd / "frame").write_bytes(raw)
    animation = sp.check_output([source / "togif", "-d", "100", "-l", "0", "frame", "frame"],
                                cwd=cwd, env=env, timeout=5)
for directory in (source, ported):
    for explicit in (False, True):
        check_resize(directory / "gif", animation, explicit)
        if "jpg" in images:
            check_resize(directory / "jpg", images["jpg"], explicit)

for i, (fmt, data) in enumerate(images.items()):
    spec = "320x240@20,30" if i % 2 == 0 else "20 30 340 270"
    for geometry in (spec, None):
        a, b = (check(directory / fmt, data, geometry) for directory in (source, ported))
        assert a[0] == b[0], (fmt, a[0], b[0])
        if fmt == "bmp":
            # bmp.c's eresized never draws the loaded image. Keep the port's
            # visible BMP at the same origin as the other RGB viewers.
            assert a[1] == b"\xff" * len(a[1])
            assert b[1][:3] == b[1][-217*93*3:][:3] == b"\xff\0\0"
        else:
            assert a[1] == b[1], (fmt, sum(x != y for x, y in zip(a[1], b[1])))

# A partial first image determines the native GIF window, and is drawn
# at the top left even with an explicit window size.
partial = bytearray(images["gif"])
desc = partial.index(b",\0\0\0\0\20\0\20\0")
partial[6:10] = struct.pack("<HH", 48, 32)
partial[desc+1:desc+5] = struct.pack("<HH", 10, 9)
for geometry in (None, "320x240@20,30"):
    a, b = (check(directory / "gif", partial, geometry) for directory in (source, ported))
    assert a == b, geometry

# A second frame with a transparent pixel uses drawop S, painting
# black. With -W, the previous image survives outside the new tile
# until the window is resized. Otherwise each image starts on white.
assert partial[-1] == ord(";")
tile = b",\014\0\013\0\1\0\1\0\x80" + bytes(6) + b"\2\2\x44\1\0"
strip = partial[:-1] + b"!\xf9\4\1\0\0\0\0" + tile + b";"
for geometry in (None, "320x240@20,30"):
    a, b = (check(directory / "gif", strip, geometry) for directory in (source, ported))
    assert a == b, geometry
    width = 320 if geometry else 16
    off = 3 * (2 * width + 2)
    assert a[1][off:off+3] == bytes(3)
    assert a[1][:3] == (b"\xff\0\0" if geometry else b"\xff\xff\xff")
    assert a[1][-217*93*3:][:3] == b"\xff\xff\xff"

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
