"""Compare menu glyph positions and colors on private Xvfb displays."""
import ctypes as C
import os
from pathlib import Path
import runpy
import subprocess as sp
import sys
import time

fixture = runpy.run_path(str(Path(__file__).with_name("rio-reference.py")))
plan9 = Path(os.environ["PLAN9"]).resolve()


def capture(manager, font):
    with fixture["private_display"](plan9) as (s, env, cwd):
        x, d = s.x, s.display
        x.XDefaultRootWindow.restype = C.c_ulong
        x.XCreateSimpleWindow.restype = C.c_ulong
        root = C.c_ulong(x.XDefaultRootWindow(d))
        rio = sp.Popen([manager, "-font", font], cwd=cwd, env=env)
        try:
            time.sleep(.7)
            assert rio.poll() is None, (manager, font)
            w = C.c_ulong(x.XCreateSimpleWindow(d, root, 80, 80, 200, 100, 1, 0, 0))
            hints = (C.c_ulong * 9)(2, 0, 3)  # StateHint, IconicState
            x.XChangeProperty(d, w, 35, 35, 32, 0, hints, len(hints))
            x.XSetIconName(d, w, b"WW iii 1234 \x80\x81\x82\x83 \xe9\xff")
            x.XMapWindow(d, w)
            x.XSync(d, 0)
            time.sleep(.35)
            s.move(640, 380)
            s.button(3, True)
            menu = C.c_ulong(s.pointer_state()[2])
            geom = [C.c_int() for _ in range(6)]
            assert menu.value and x.XGetGeometry(d, menu, C.byref(root), *(C.byref(v) for v in geom))
            left, top, width, height = (v.value for v in geom[:4])
            assert height % 6 == 0, (manager, font, height)

            def pixels():
                x.XGetImage.restype = C.POINTER(fixture["visual"]["XImage"])
                image = x.XGetImage(d, menu, 0, 0, width, height, C.c_ulong(-1), 2)
                try:
                    return C.string_at(image.contents.data, image.contents.stride * height)
                finally:
                    x.XDestroyImage(image)

            before = pixels()
            s.move(640, 380 + 5 * (height // 6))
            time.sleep(.15)
            after = pixels()
            s.move(1000, 650)
            s.button(3, False)
            return (left, top, width, height), before, after
        finally:
            if rio.poll() is None:
                rio.terminate()
                rio.wait(timeout=5)


for font in sys.argv[2:] or ["fixed", "variable", "9x15bold", "lucidasans-14", "cursor"]:
    ref = capture(plan9/"bin/rio", font)
    actual = capture(Path(sys.argv[1]).resolve(), font)
    assert ref[1] != ref[2], (font, "icon row was not highlighted")
    assert actual[0] == ref[0], (font, actual[0], ref[0])
    assert actual[1] == ref[1], (font, "initial menu differs")
    assert actual[2] == ref[2], (font, "highlighted icon row differs")
    print(font, "passed", flush=True)
