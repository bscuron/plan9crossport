"""ConfigureRequest origins and stacking under rio on private Xvfb."""
import ctypes as C
import os
from pathlib import Path
import runpy
import subprocess as sp
import sys
import time


class Changes(C.Structure):
    _fields_ = [(field, C.c_int) for field in ("x", "y", "width", "height", "border_width")]
    _fields_ += [("sibling", C.c_ulong), ("stack_mode", C.c_int)]


fixture = runpy.run_path(str(Path(__file__).with_name("rio-reference.py")))


def exercise(case):
    with fixture["private_display"](Path(os.environ["PLAN9"])) as (s, env, cwd):
        x, d = s.x, s.display
        x.XDefaultRootWindow.restype = x.XCreateSimpleWindow.restype = C.c_ulong
        root = x.XDefaultRootWindow(d)
        windows = {}

        def create(name, x0):
            w = x.XCreateSimpleWindow(d, root, x0, 150, 240, 180, 2, 0, 0xeeeeee)
            windows[w] = name
            return w

        def tree(w):
            root, parent = C.c_ulong(), C.c_ulong()
            n = C.c_uint()
            children = C.POINTER(C.c_ulong)()
            assert x.XQueryTree(d, w, C.byref(root), C.byref(parent), C.byref(children), C.byref(n))
            ids = children[:n.value]
            if children:
                x.XFree(children)
            return parent.value, ids

        def check(active, order, *geometry):
            x.XSync(d, 0)
            time.sleep(.3)
            child, focus = C.c_ulong(), C.c_ulong()
            x.XGetInputFocus(d, C.byref(focus), C.byref(C.c_int()))
            frames = {}
            for w, name in windows.items():
                parent, _ = tree(w)
                frames[w if parent == root else parent] = name
            stack = "".join(frames[w] for w in tree(root)[1] if w in frames)
            g = [C.c_int() for _ in range(6)]
            assert x.XGetGeometry(d, a, C.byref(child), *(C.byref(v) for v in g))
            assert x.XTranslateCoordinates(d, a, root, 0, 0, C.byref(g[0]), C.byref(g[1]), C.byref(child))
            # Compare client origins. The reference puts its border on a
            # separate frame until it exits.
            actual = (windows.get(focus.value, "-"), stack, *(v.value for v in g[:len(geometry)]))
            assert actual == (active, order, *geometry), (actual, active, order, geometry)

        manager = str(Path(sys.argv[1]).resolve())
        rio = sp.Popen([manager], env=env, cwd=cwd)
        try:
            time.sleep(.8)
            a = create("A", 100)
            if case == "stack":
                x.XMapWindow(d, a)
                check("A", "A", 100, 150, 240, 180)
                b = create("B", 200)
                x.XMapWindow(d, b)
                c = create("C", 300)
                x.XMapWindow(d, c)
                check("C", "ABC", 100, 150, 240, 180)
                # Below, TopIf, BottomIf and Opposite are ignored. Above
                # raises to the top even with a lower sibling specified.
                for mode in (1, 2, 3, 4, 0):
                    req = Changes(sibling=b, stack_mode=mode)
                    assert x.XReconfigureWMWindow(d, a, 0, 32 | 64, C.byref(req))
                    if mode:
                        check("C", "ABC", 100, 150, 240, 180)
                    else:
                        check("A", "BCA", 100, 150, 240, 180)
                x.XMoveWindow(d, a, -11, 72)
                check("A", "BCA", -11, 72, 240, 180)
                req = Changes(y=190, width=263, stack_mode=1)
                x.XConfigureWindow(d, a, 2 | 4 | 64, C.byref(req))
                check("A", "BCA", -11, 190, 263, 180)
                x.XSetWindowBorderWidth(d, a, 7)
                check("A", "BCA", -10, 191, 263, 180)
                x.XMoveWindow(d, a, 155, 200)
                check("A", "BCA", 156, 201, 263, 180)
                x.XSetWindowBorderWidth(d, a, 0)
                check("A", "BCA", 156, 201, 263, 180)
                x.XWithdrawWindow(d, a, 0)
                check("C", "BCA", 155, 200, 263, 180, 0)
                x.XMapWindow(d, a)
                check("C", "BCA", 155, 200, 263, 180)
                x.XRaiseWindow(d, a)
                check("A", "BCA", 156, 201, 263, 180)
                x.XResizeWindow(d, a, 310, 145)
                check("A", "BCA", 156, 201, 310, 145)
                final = ("-", "BCA", 159, 204, 310, 145, 4)
            elif case == "premap":
                x.XMoveWindow(d, a, 95, 20)
                check("-", "A", 95, 20, 240, 180, 0)
                x.XMapWindow(d, a)
                check("A", "A", 95, 20, 240, 180)
                final = ("-", "A", 99, 24, 240, 180, 4)
            elif case == "withdraw":
                x.XMoveWindow(d, a, 95, 20)
                check("-", "A", 95, 20, 240, 180, 0)
                x.XMapWindow(d, a)
                check("A", "A", 95, 20, 240, 180)
                b = create("B", 200)
                x.XMapWindow(d, b)
                check("B", "AB", 95, 20, 240, 180)
                x.XWithdrawWindow(d, a, 0)
                check("B", "BA", 95, 20, 240, 180, 0)
                x.XMapWindow(d, a)
                check("B", "BA", 94, 19, 240, 180)
                x.XLowerWindow(d, a)
                check("B", "BA", 95, 20, 240, 180)
                x.XWithdrawWindow(d, a, 0)
                check("B", "BA", 95, 20, 240, 180, 0)
                x.XMoveResizeWindow(d, a, 123, 456, 260, 240)
                check("B", "BA", 4, 4, 260, 240, 0)
                x.XMapWindow(d, a)
                check("B", "BA", 122, 455, 260, 240)
                x.XSetWindowBorderWidth(d, a, 0)
                check("B", "BA", 124, 457, 260, 240)
                x.XIconifyWindow(d, a, 0)
                check("B", "BA", 124, 457, 260, 240)
                x.XResizeWindow(d, a, 132, 231)
                check("B", "BA", 124, 457, 132, 231)
                x.XMapWindow(d, a)
                check("A", "BA", 124, 457, 132, 231)
                x.XWithdrawWindow(d, a, 0)
                check("B", "BA", 123, 456, 132, 231, 0)
                final = ("-", "AB", 127, 460, 132, 231, 4)
            else:
                x.XMapWindow(d, a)
                check("A", "A", 100, 150, 240, 180)
                x.XMoveResizeWindow(d, a, 13, 31, 1280, 800)
                check("A", "A", 13, 31, 1280, 800, 0)
                x.XWithdrawWindow(d, a, 0)
                check("-", "A", 13, 31, 1280, 800, 0)
                x.XMapWindow(d, a)
                check("-", "A", 16, 34, 1280, 800)
                x.XResizeWindow(d, a, 330, 210)
                check("-", "A", 13, 31, 330, 210)
                final = ("-", "A", 17, 35, 330, 210, 4)
            sp.run([manager, "exit"], cwd=cwd, env=env, check=True, timeout=5)
            rio.wait(timeout=5)
            check(*final)
            print(case, "passed", flush=True)
        finally:
            if rio.poll() is None:
                rio.terminate()
                rio.wait(timeout=5)


for case in ("stack", "premap", "withdraw", "fullscreen"):
    exercise(case)
