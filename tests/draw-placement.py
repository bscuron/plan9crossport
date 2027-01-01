"""Compare initial window bounds, X hints and -W errors with plan9port."""
import os
from pathlib import Path
import re
import runpy
import subprocess as sp
import time

private_display = runpy.run_path(str(Path(__file__).with_name("rio-reference.py")))["private_display"]
plan9 = Path(os.environ["PLAN9"]).resolve()
ported = Path(os.environ.get("NINE", "zig-out/bin/9")).resolve().parent


def check(program, args, expected=None):
    with private_display(plan9) as (_, env, cwd):
        env["PLAN9_DISPLAY"] = "x11"
        (Path(env["HOME"]) / ".Xdefaults").write_text(f"{program.name}.geometry: 540x300+17+21\n")
        (cwd / "input").write_text("0 0\n10 10\nBlue\n")
        if expected is None:
            p = sp.run([program, *args], cwd=cwd, env=env, timeout=5, capture_output=True)
            assert p.returncode == 1 and b"bad syntax in window size" in p.stderr, p
            return p.stderr.replace(os.fsencode(program), b"command")
        p = sp.Popen([program, *args], cwd=cwd, env=env)
        try:
            for _ in range(80):
                tree = sp.check_output(["xwininfo", "-root", "-tree"], env=env, text=True)
                match = re.search(rf'(0x[0-9a-f]+) "{program.name}".*? (\d+x\d+\+\d+\+\d+)', tree)
                if match and match[2] == expected:
                    return sp.check_output(["xprop", "-id", match[1], "WM_NORMAL_HINTS"], env=env)
                time.sleep(.05)
            raise AssertionError((program, args, expected, tree))
        finally:
            p.kill()
            p.wait()


for app in ("clock", "gview", "tweak"):
    source = plan9 / "bin" / app
    target = ported / app
    # clock ignores argv. Only the label's X geometry resource controls it.
    if app == "clock":
        cases = [(["-W", "320x240@20,30"], "540x300+17+21")]
    else:
        files = ["input"] if app == "gview" else []
        cases = [(files, "540x300+17+21"), (["-W320x240@20,30", *files], "320x240+20+30"),
                 (["-W", "20 30 340 270", *files], "320x240+20+30"), (["-Wbad", "missing"], None)]
    for args, expected in cases:
        a = check(source, args, expected)
        b = check(target, args, expected)
        assert a == b, (app, args, a, b)
