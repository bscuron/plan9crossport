"""Compare gview viewport commands and selection logs on private Xvfb."""
import ctypes as C
import os
from pathlib import Path
import re
import runpy
import subprocess as sp
import time

private_display = runpy.run_path(str(Path(__file__).with_name("rio-reference.py")))["private_display"]


def exercise(plan9, command, dense=False):
    with private_display(plan9) as (screen, env, cwd):
        env["PLAN9_DISPLAY"] = "x11"
        (cwd / "input").write_text('0 0\n10 10\n"Thick Blue"\n0 10\n10 0\nRed\n4 7\nGreen\n')
        if dense:
            (cwd / "input").write_text('0 0\n.06 .06\n1 8\n3 3\n10 10\nRed\n10 0\nBlue\n')
        app = sp.Popen([command, "-m", "-W", "600x400", "-l", "log", "input"], cwd=cwd, env=env)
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

            if dense:
                # The first click includes two knots. Later clicks project
                # onto different clipped segments and a singleton.
                capture("dense")
                for i, xy in enumerate(((72, 365), (74, 362), (95, 240), (290, 215), (310, 200), (557, 365))):
                    screen.click(1, *xy)
                    capture(f"hit{i}")
                frames["dense-log"] = (cwd / "log").read_bytes()
                return frames

            last = {2: 0, 3: 0}

            def menu(index, button=3):
                # emenuhit centers the last command under the mouse.
                screen.move(310, 180)
                screen.button(button, True)
                screen.move(310, 180 + (index - last[button]) * 17)
                screen.button(button, False)
                last[button] = index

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
            menu(2)
            menu(0, 2)
            capture("palette")
            screen.click(2, 590, 174)
            capture("recolor")
            menu(1, 2)
            capture("thin")
            menu(3, 2)
            capture("unthin")
            menu(2, 2)
            capture("delete")
            # C requires a selection to open the edit menu after deletion.
            screen.click(1, 72, 34)
            menu(3, 2)
            capture("undelete")
            menu(8)
            menu(3, 2)
            capture("uncolor")
            menu(4, 2)
            screen.move(280, 35)
            screen.button(2, True)
            screen.move(330, 100)
            screen.button(2, False)
            capture("rotate")
            menu(3, 2)
            capture("unrotate")
            screen.move(266, 134)
            screen.button(1, True)
            time.sleep(.45)
            screen.move(340, 80)
            screen.button(1, False)
            capture("move")
            menu(3, 2)
            capture("unmove")
            menu(7)
            screen.click(3, 590, 90)
            capture("recolor-all")
            (cwd / "extra").write_text('1 4\n9 4\n"Thick Blueberry"\n')
            (cwd / "bad").write_text('0 0\nRed\nwrong input\n')
            screen.x.XSetInputFocus(screen.display, window, 1, C.c_ulong(0))
            menu(10)
            screen.type("sav")
            capture("prompt")
            screen.type("ed\n")
            capture("write")
            frames["saved"] = (cwd / "saved").read_bytes()
            menu(9)
            screen.type("extra\n")
            capture("read")
            menu(9)
            screen.type("missing\n")
            capture("missing")
            menu(9)
            screen.type("bad\n")
            capture("bad-line")
            menu(10)
            screen.type("missing/dir\n")
            capture("bad-save")
            menu(10)
            screen.type("combined\n")
            frames["combined"] = (cwd / "combined").read_bytes()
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
    assert expected["recolor"] != expected["thin"]
    assert expected["recolor"] == expected["unthin"]
    assert expected["delete"] != expected["undelete"]
    assert expected["rotate"] != expected["unrotate"]
    assert expected["move"] != expected["unmove"]
    assert expected["recolor-all"] != expected["unmove"]
    assert expected["read"] != expected["missing"]
    assert expected["saved"] in expected["combined"]
    assert expected["combined"].endswith(b'1\t4\n9\t4\n"Thick Blueberry"\n0\t0\n"Red"\n')
    expected.update(exercise(root, root / "bin/gview", dense=True))
    actual.update(exercise(root, candidate, dense=True))
    assert expected["dense-log"].startswith(b"0.06\t0.06\n0.06\t0.06\n")
    for name, original in expected.items():
        assert original == actual[name], (name, sum(a != b for a, b in zip(original, actual[name])))
