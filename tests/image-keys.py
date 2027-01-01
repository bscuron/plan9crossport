"""Compare still-image and GIF keyboard handling under private Xvfb."""
import os
from pathlib import Path
import re
import runpy
import subprocess as sp
import time

private_display = runpy.run_path(str(Path(__file__).with_name("rio-reference.py")))["private_display"]
plan9 = Path(os.environ["PLAN9"]).resolve()
ported = Path(os.environ.get("NINE", "zig-out/bin/9")).resolve().parent
source = plan9 / "bin"


def exercise(program, files, stay, finish):
    with private_display(plan9) as (screen, env, cwd):
        env["PLAN9_DISPLAY"] = "x11"
        for i, data in enumerate(files):
            (cwd / str(i)).write_bytes(data)
        args = [program, "-W", "200x140", *map(str, range(len(files)))]
        p = sp.Popen(args, env=env, cwd=cwd)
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
            for key in stay:
                screen.type(key)
                assert p.poll() is None, (program, key)
            screen.type(finish)
            assert p.wait(timeout=3) == 0
        finally:
            if p.poll() is None:
                p.kill()
            p.wait()


ppm = b"P6\n16 12\n255\n" + b"\xff\0\0" * (16 * 12)
with private_display(plan9) as (_, env, cwd):
    env["PLAN9_DISPLAY"] = "x11"
    raw = sp.check_output([source / "ppm", "-c"], input=ppm, cwd=cwd, env=env)
    png = sp.check_output([source / "topng"], input=raw, cwd=cwd, env=env)
    gif = sp.check_output([source / "togif"], input=raw, cwd=cwd, env=env)
    (cwd / "frame").write_bytes(raw)
    finite = sp.check_output([source / "togif", "-l", "1", "-d", "50", "frame", "frame"], cwd=cwd, env=env)

for directory in (source, ported):
    exercise(directory / "ppm", [ppm, ppm], "x", "x")
    exercise(directory / "gif", [gif], " x", "\n")
    exercise(directory / "gif", [finite], "", "x")
    p = sp.run([directory / "png", "-DDd"], input=png, capture_output=True, timeout=5)
    assert (p.returncode, p.stdout, p.stderr) == (0, b"", b"readpng nrow=12 ncol=16\n"), p
