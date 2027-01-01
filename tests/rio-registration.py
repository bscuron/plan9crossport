"""Exercise rio's root client registration on an isolated Xvfb display."""
import ctypes as C
import os
from pathlib import Path
import runpy
import subprocess as sp
import sys
import time

fixture = runpy.run_path(str(Path(__file__).with_name("rio-reference.py")))
with fixture["private_display"](Path(os.environ["PLAN9"])) as (s, env, cwd):
    x, d = s.x, s.display
    x.XDefaultRootWindow.restype = x.XCreateSimpleWindow.restype = C.c_ulong
    root = x.XDefaultRootWindow(d)
    hold = x.XInternAtom(d, b"_9WM_HOLD_MODE", 0)
    names = {}

    def create(name, origin):
        w = x.XCreateSimpleWindow(d, root, origin, 100, 230, 165, 1, 0, 0xeeeeee)
        names[w] = name
        x.XStoreName(d, w, name.encode())
        return w

    def change(w, atom, ty, *values):
        data = (C.c_ulong * len(values))(*values)
        x.XChangeProperty(d, w, atom, ty, 32, 0, data, len(values))

    def check(w, active, state, origin):
        x.XSync(d, 0)
        time.sleep(.3)
        focus, child = C.c_ulong(), C.c_ulong()
        x.XGetInputFocus(d, C.byref(focus), C.byref(C.c_int()))
        cx, cy = C.c_int(), C.c_int()
        x.XTranslateCoordinates(d, w, root, 0, 0, C.byref(cx), C.byref(cy), C.byref(child))
        info = sp.check_output(["xwininfo", "-id", hex(w)], env=env, text=True, timeout=5)
        wmstate = sp.check_output(["xprop", "-id", hex(w), "_NET_WM_STATE"], env=env, text=True, timeout=5)
        actual = names.get(focus.value, "-"), "IsViewable" in info, (cx.value, cy.value)
        assert actual == (active, state == 1, origin), (names[w], actual, state, origin)
        if state is None:
            assert "not found" in wmstate, wmstate
        else:
            assert wmstate.strip().endswith(f"= {state:#x}, 0x0"), wmstate

    a = create("A", 100)
    change(a, 35, 35, 2, 0, 3, 0, 0, 0, 0, 0, 0)
    x.XSync(d, 0)
    log = cwd / "rio.log"
    with log.open("w") as stream:
        rio = sp.Popen([str(Path(sys.argv[1]).resolve()), "-virtuals", "2"],
                       cwd=cwd, env=env, stderr=stream)
    try:
        time.sleep(.8)
        # An unmapped client present at startup can revise its initial
        # state before it first maps. Do not consume its hints early.
        check(a, "-", None, (101, 101))
        x.XDeleteProperty(d, a, 35)
        b = create("B", 400)
        x.XIconifyWindow(d, b, 0)
        check(b, "-", None, (401, 101))
        assert "WM_CHANGE_STATE" not in log.read_text(), log.read_text()
        # Both windows were registered on desktop 1 but map on desktop 2.
        s.click(5, 30, 30)
        x.XMapWindow(d, a)
        check(a, "A", 1, (100, 100))
        x.XMapWindow(d, b)
        check(b, "B", 1, (400, 100))
        for button, active, state in [(4, "B", 1), (5, "-", 3), (4, "-", 1)]:
            s.click(button, 30, 30)
            check(a, active, state, (100, 100))
            check(b, active, state, (400, 100))
        # Repeat with a current client that leaves the screen. When
        # C goes iconic, nofocus can still revert to E. switch_to
        # clears the current pointer afterwards, so E isn't saved.
        e = create("E", 700)
        s.click(5, 30, 30)
        x.XMapWindow(d, e)
        check(e, "E", 1, (700, 100))
        c = create("C", 950)
        x.XMapWindow(d, c)
        check(c, "C", 1, (950, 100))
        for button, active, state in [(4, "E", 1), (5, "C", 3), (4, "-", 1)]:
            s.click(button, 30, 30)
            check(e, active, state, (700, 100))
            check(c, active, 3 if state == 1 else 1, (950, 100))
        # rio still observes changes to hold mode while B is withdrawn.
        x.XWithdrawWindow(d, b, 0)
        check(b, "-", 0, (400, 100))
        change(b, hold, 19, 1)
        x.XSync(d, 0)
        time.sleep(.2)
        x.XMapWindow(d, b)
        check(b, "-", 1, (399, 99))
        s.click(1, 450, 160)
        assert s.snapshot("hold").color(398, 150) == "000099"
        # A withdrawn window leaving the root loses its old frame. On
        # return it is a new top-level window at its new coordinates.
        x.XWithdrawWindow(d, b, 0)
        check(b, "-", 0, (400, 100))
        parent = create("parent", 700)
        x.XReparentWindow(d, b, parent, 0, 0)
        x.XSync(d, 0)
        time.sleep(.2)
        x.XReparentWindow(d, b, root, 750, 320)
        x.XMapWindow(d, b)
        check(b, "B", 1, (750, 320))
        assert rio.poll() is None
        print("client registration, hold updates and reparenting passed")
    finally:
        rio.terminate()
        rio.wait(timeout=5)
