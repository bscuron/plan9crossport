"""Compare still-image and GIF keyboard handling under private Xvfb."""
import os
from pathlib import Path
import re
import runpy
import subprocess as sp
import time
import tempfile

private_display = runpy.run_path(str(Path(__file__).with_name("rio-reference.py")))["private_display"]
plan9 = Path(os.environ["PLAN9"]).resolve()
ported = Path(os.environ.get("NINE", "zig-out/bin/9")).resolve().parent
source = plan9 / "bin"


def exercise(program, files, stay, finish, status=0, resize=False):
    with private_display(plan9) as (screen, env, cwd):
        env["PLAN9_DISPLAY"] = "x11"
        for i, data in enumerate(files):
            if data is not None:
                (cwd / str(i)).write_bytes(data)
        args = [program, "-W", "200x140", *map(str, range(len(files)))]
        p = sp.Popen(args, env=env, cwd=cwd, stderr=sp.PIPE)
        try:
            for _ in range(100):
                tree = sp.check_output(["xwininfo", "-root", "-tree"], env=env, text=True)
                match = re.search(r'(0x[0-9a-f]+).* 200x140\+', tree)
                if match:
                    break
                time.sleep(.04)
            else:
                raise AssertionError((program, tree))
            screen.x.XSetInputFocus(screen.display, int(match[1], 16), 2, 0)
            time.sleep(.45)
            if resize:
                # gif.c calls initdraw only once, so a new file keeps
                # the window's focus, position and user-selected size.
                screen.x.XMoveResizeWindow(screen.display, int(match[1], 16), 20, 30, 150, 100)
                screen.x.XSync(screen.display, 0)
                time.sleep(.25)
                screen.type("\n")
                time.sleep(.3)
                tree = sp.check_output(["xwininfo", "-root", "-tree"], env=env, text=True)
                assert re.search(match[1] + r" .* 150x100\+20\+30", tree), tree
                assert screen.snapshot("second").row(20, 30, 1) == b"\0\xff\0"
            for key in stay:
                screen.type(key)
                assert p.poll() is None, (program, key)
            screen.type(finish)
            assert p.wait(timeout=3) == status
            return p.stderr.read()
        finally:
            if p.poll() is None:
                p.kill()
            p.wait()
            p.stderr.close()


ppm = b"P6\n16 12\n255\n" + b"\xff\0\0" * (16 * 12)
with private_display(plan9) as (_, env, cwd):
    env["PLAN9_DISPLAY"] = "x11"
    raw = sp.check_output([source / "ppm", "-c"], input=ppm, cwd=cwd, env=env)
    png = sp.check_output([source / "topng"], input=raw, cwd=cwd, env=env)
    gif = sp.check_output([source / "togif"], input=raw, cwd=cwd, env=env)
    green = sp.check_output([source / "ppm", "-c"], input=ppm.replace(b"\xff\0\0", b"\0\xff\0"), cwd=cwd, env=env)
    second = sp.check_output([source / "togif"], input=green, cwd=cwd, env=env)
    (cwd / "frame").write_bytes(raw)
    finite = sp.check_output([source / "togif", "-l", "1", "-d", "50", "frame", "frame"], cwd=cwd, env=env)

for directory in (source, ported):
    exercise(directory / "gif", [gif, second], "", "q", resize=True)
    exercise(directory / "ppm", [ppm, ppm], "x", "x")
    exercise(directory / "gif", [gif], " x", "\n")
    exercise(directory / "gif", [finite], "", "x")
    p = sp.run([directory / "png", "-DDd"], input=png, capture_output=True, timeout=5)
    assert (p.returncode, p.stdout, p.stderr) == (0, b"", b"readpng nrow=12 ncol=16\n"), p

# A failed animation must release its frame buffers and show the next image.
a, b = (exercise(directory / "gif", [b"bad", gif], "", "q")
        for directory in (source, ported))
assert a == b, (a, b)

# Later operands should only be opened when the user requests the next page.
for stay, finish, files, status in (("", "q", [ppm, None], 0),
                                    ("", " ", [ppm, None], 1),
                                    (" ", "q", [ppm, None, ppm], 0)):
    a, b = (exercise(directory / "ppm", files, stay, finish, status)
            for directory in (source, ported))
    assert a == b, (a, b)

with tempfile.TemporaryDirectory() as cwd:
    Path(cwd, "image").write_bytes(ppm)
    Path(cwd, "bad").write_bytes(b"bad")
    Path(cwd, "short").write_bytes(b"P6 2 2 255\nred")
    for fmt in ("ppm", "jpg", "gif", "png", "bmp", "yuv"):
        cases = [["-d", "missing", "image/subfile"]]
        if fmt == "ppm":
            cases.extend([["-d", "image", "missing"], ["-d", "missing", "image"],
                          ["-9", "missing", "bad", "short", "image", "ignored"],
                          ["-c", "bad", "missing"], ["-d", "short"]])
        for args in cases:
            a, b = (sp.run([directory / fmt, *args], cwd=cwd, capture_output=True, timeout=5)
                    for directory in (source, ported))
            assert (a.returncode, a.stdout, a.stderr) == (b.returncode, b.stdout, b.stderr), (a, b)

# Returning to a visited page reuses its bytes without repeating open errors.
errors = exercise(ported / "ppm", [ppm, None, ppm], "npn", "q")
assert errors.count(b"ppm: can't open 1:") == 1, errors
