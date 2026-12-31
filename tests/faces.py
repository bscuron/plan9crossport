"""Exercise faces only on a private Xvfb display with synthetic messages."""
import ctypes as C
from pathlib import Path
import runpy
import subprocess as sp
import sys
import time

fixture = runpy.run_path(str(Path(__file__).with_name("rio-reference.py")))
root = Path(sys.argv[1]).resolve()
tools = root / "bin"


def check(value, message):
    if not value:
        raise RuntimeError(message)


with fixture["private_display"](root) as (screen, env, cwd):
    env["PLAN9_DISPLAY"] = "x11"
    processes = []

    def start(*args):
        proc = sp.Popen([tools / args[0], *args[1:]], env=env, cwd=cwd)
        processes.append(proc)
        return proc

    def wait_for(test, description):
        for _ in range(100):
            if test():
                return
            time.sleep(.05)
        raise RuntimeError(description)

    def listing():
        return sp.check_output([tools / "xshove"], env=env, cwd=cwd, timeout=4)

    def title():
        return sp.check_output(["xprop", "-id", hex(window.value), "WM_NAME"],
                               cwd=cwd, env=env, timeout=4)

    def resize(width, height):
        screen.x.XMoveResizeWindow(screen.display, window, 30, 40, width, height)
        screen.x.XSync(screen.display, 0)
        time.sleep(.3)
        return screen.snapshot(f"faces-{width}-{height}")

    def visible(shot, col, row):
        x, y = 33 + 54 * col, 43 + 84 * row
        return any(shot.color(x+i, y+j) != "ffffff" for i in range(48) for j in range(48))

    try:
        (cwd / "inbox").write_text("".join(
            f"From {name} Mon Jan 02 01:02:03 UTC 2006\n"
            f"From: {name}@example.invalid\nSubject: {name}\n\ntext\n"
            for name in ("one", "two", "three")))
        faces = start("faces", "-i", "-m", "inbox", "-W", "54x84")
        wait_for(lambda: b"faces" in listing(), "faces did not open")
        window = C.c_ulong(int(listing().split()[0], 16))
        shot = resize(108, 168)
        check(visible(shot, 0, 0) and visible(shot, 1, 0) and visible(shot, 0, 1),
              "resize did not reveal all three faces")
        check(not visible(shot, 1, 1), "unexpected fourth face")
        resize(12, 20)
        shot = resize(162, 84)
        check(visible(shot, 2, 0), "could not restore after tiny size")
        screen.click(3, 160, 58)
        wait_for(lambda: b"one@example.invalid" in title(), "stale cell hit testing")
        print("Faces resize, reflow and hit testing passed")
    finally:
        for proc in reversed(processes):
            if proc.poll() is None:
                proc.terminate()
            proc.wait(timeout=4)
