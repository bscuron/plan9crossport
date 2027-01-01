"""Check ico header diagnostics and -d reporting against Plan 9 on Xvfb."""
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


def result(program, args, data=b""):
    p = sp.run([program, *args], input=data, capture_output=True, env=env, cwd=cwd, timeout=5)
    return p.returncode, p.stdout, p.stderr.replace(bytes(program), b"command")


def debug(program):
    p = sp.Popen([program, "-dW100x80", "strip"], cwd=cwd, env=env, stderr=sp.PIPE)
    try:
        for _ in range(80):
            tree = sp.check_output(["xwininfo", "-root", "-tree"], env=env, text=True)
            match = re.search(r'(0x[0-9a-f]+).* 100x80\+', tree)
            if match:
                break
            time.sleep(.05)
        else:
            raise AssertionError((program, tree))
        time.sleep(.4)
        screen.x.XResizeWindow(screen.display, int(match[1], 16), 120, 90)
        screen.x.XSync(screen.display, 0)
        time.sleep(.3)
        assert p.poll() is None
    finally:
        p.kill()
        errors = p.communicate(timeout=5)[1]
    return errors


with private_display(plan9) as (screen, env, cwd):
    env["PLAN9_DISPLAY"] = "x11"
    header = b"\0\0\1\0\1\0"
    for args, data in [([], b""), ([], b"foobar"), ([], header),
                       ([], header + b"\0\0\0\1" + bytes(12)),
                       (["-W"], b""), (["-Z", "missing"], b""), (["a", "b"], b"")]:
        a, b = (result(directory / "ico", args, data) for directory in (source, ported))
        assert a == b and a[0] == 1, (a, b)

    raw = b"%11s %11d %11d %11d %11d " % (b"k1", 0, 0, 16, 16) + b"\xaa\x55" * 16
    (cwd / "tile").write_bytes(raw)
    a, b = (result(directory / "toico", ["-Z"] + ["tile"] * 10) for directory in (source, ported))
    assert a == b and a[0] == 0, (a[0], a[2], b[0], b[2])
    (cwd / "strip").write_bytes(a[1])
    a, b = (debug(directory / "ico") for directory in (source, ported))
    assert a == b and a.count(b"w 16 h 16 ") == 10, (a, b)
