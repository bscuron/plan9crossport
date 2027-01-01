"""Compare gview viewport commands and selection logs on private Xvfb."""
import ctypes as C
import os
from pathlib import Path
import re
import runpy
import subprocess as sp
import time

private_display = runpy.run_path(str(Path(__file__).with_name("rio-reference.py")))["private_display"]


def exercise(plan9, command):
    with private_display(plan9) as (screen, env, cwd):
        env["PLAN9_DISPLAY"] = "x11"
        (cwd / "input").write_text('0 0\n10 10\n"Thick Blue"\n0 10\n10 0\nRed\n4 7\nGreen\n')
        app = sp.Popen([command, "-W", "600x400", "-l", "log", "input"], cwd=cwd, env=env)
        try:
            for _ in range(80):
                tree = sp.check_output(["xwininfo", "-root", "-tree"], env=env, text=True)
                match = re.search(r'(0x[0-9a-fA-F]+).*gview.*600x400[+-]', tree)
                if match:
                    break
                time.sleep(.05)
            else:
                raise RuntimeError(f"No gview window for {command}")
            window = C.c_ulong(int(match[1], 16))
            screen.x.XMoveResizeWindow(screen.display, window, 0, 0, 600, 400)
            screen.x.XSync(screen.display, 0)
            frames = {}

            def capture(name):
                time.sleep(.15)
                image = screen.snapshot(name)
                frames[name] = b"".join(image.row(0, y, 600) for y in range(400))

            last = 0

            def menu(index):
                # emenuhit centers the last command under the mouse.
                nonlocal last
                screen.move(310, 130)
                screen.button(3, True)
                screen.move(310, 130 + (index - last) * 17)
                screen.button(3, False)
                last = index

            def sweep(start, end):
                screen.move(*start)
                screen.button(3, True)
                screen.move(*end)
                screen.button(3, False)

            capture("initial")
            menu(0)
            sweep((450, 300), (180, 90))
            capture("zoom-in")
            menu(1)
            sweep((180, 90), (450, 300))
            capture("zoom-out")
            menu(2)
            capture("reset")
            menu(6)
            screen.click(3, 420, 220)
            capture("recenter")
            menu(5)
            capture("square")
            menu(2)
            screen.click(1, 72, 365)
            screen.click(1, 557, 34)
            capture("select")
            menu(3)
            capture("slant")
            menu(4)
            capture("unslant")
            frames["coordinates"] = (cwd / "log").read_bytes()
            return frames
        finally:
            if app.poll() is None:
                app.kill()
            app.wait()


if __name__ == "__main__":
    root = Path(os.environ.get("PLAN9", "../plan9port")).resolve()
    candidate = Path(os.environ.get("NINE", "zig-out/bin/9")).absolute().with_name("gview")
    expected = exercise(root, root / "bin/gview")
    actual = exercise(root, candidate)
    assert expected["coordinates"] == b"0\t0\n10\t10\n"
    assert expected["initial"] == expected["reset"]
    assert expected["zoom-in"] != expected["zoom-out"]
    assert expected["slant"] != expected["unslant"]
    for name, original in expected.items():
        assert original == actual[name], (name, sum(a != b for a, b in zip(original, actual[name])))
