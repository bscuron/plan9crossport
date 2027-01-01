"""Compare cmapcube rendering and gestures with plan9port on private Xvfb."""
import ctypes as C
import os
from pathlib import Path
import re
import runpy
import subprocess as sp
import time

private_display = runpy.run_path(str(Path(__file__).with_name("rio-reference.py")))["private_display"]


def exercise(plan9, command, args):
    with private_display(plan9) as (screen, env, cwd):
        env["PLAN9_DISPLAY"] = "x11"
        app = sp.Popen([command, *args], cwd=cwd, env=env)
        try:
            for _ in range(80):
                tree = sp.check_output(["xwininfo", "-root", "-tree"], env=env, text=True)
                match = re.search(r'(0x[0-9a-fA-F]+).*cmapcube.*\d+x\d+[+-]', tree)
                if match:
                    break
                time.sleep(.05)
            else:
                raise RuntimeError(f"No cmapcube window for {command}")
            window = C.c_ulong(int(match[1], 16))

            def resize(width, height):
                screen.x.XMoveResizeWindow(screen.display, window, 0, 0, width, height)
                screen.x.XSync(screen.display, 0)

            def frame(name, width=520, height=370):
                # Wait for the complete image, including the edge of the circle.
                previous = None
                for _ in range(20):
                    time.sleep(.1)
                    image = screen.snapshot(name)
                    pixels = b"".join(image.row(0, y, width) for y in range(height))
                    if pixels == previous and any(pixels):
                        return pixels
                    previous = pixels
                raise RuntimeError(f"Unstable cmapcube frame {name}")

            resize(520, 370)
            initial = frame("initial")
            # The middle button also picks samples hidden by -n.
            screen.click(2, 194, 128)
            selected = frame("selected")
            assert selected[:520*20*3] != initial[:520*20*3]
            screen.move(260, 195)
            screen.button(1, True)
            screen.move(323, 246)
            screen.button(1, False)
            rotated = frame("rotated")
            assert selected != rotated
            resize(401, 499)
            resized = frame("resized", 401, 499)
            assert not any(resized[:401*20*3])
            screen.button(3, True)
            assert app.poll() is None
            screen.button(3, False)
            assert app.wait(timeout=5) == 0
            return initial, selected, rotated, resized
        finally:
            if app.poll() is None:
                app.kill()
            app.wait()


if __name__ == "__main__":
    root = Path(os.environ.get("PLAN9", "../plan9port")).resolve()
    candidate = Path(os.environ.get("NINE", "zig-out/bin/9")).absolute().with_name("cmapcube")
    for options in ([], ["-nb"], ["-w"]):
        expected = exercise(root, root / "bin/cmapcube", options)
        actual = exercise(root, candidate, options)
        for name, original, port in zip(("initial", "selected", "rotated", "resized"), expected, actual):
            assert original == port, (options, name, sum(a != b for a, b in zip(original, port)))
