"""Check rio ownership changes and transferred clients on private Xvfb."""
import ctypes as C
import os
from pathlib import Path
import runpy
import subprocess as sp
import sys
import time

class SelectionNotify(C.Structure):
    _fields_ = [("type", C.c_int), ("serial", C.c_ulong), ("sent", C.c_int),
                ("display", C.c_void_p), ("requestor", C.c_ulong),
                ("selection", C.c_ulong), ("target", C.c_ulong),
                ("property", C.c_ulong), ("time", C.c_ulong),
                ("padding", C.c_long * 24)]


fixture = runpy.run_path(str(Path(__file__).with_name("rio-reference.py")))


def exercise(case):
    with fixture["private_display"](Path(os.environ["PLAN9"])) as (s, env, cwd):
        x, d = s.x, s.display
        x.XDefaultRootWindow.restype = x.XCreateSimpleWindow.restype = C.c_ulong
        x.XGetSelectionOwner.restype = x.XInternAtom.restype = C.c_ulong
        root = x.XDefaultRootWindow(d)
        running = x.XInternAtom(d, b"_9WM_RUNNING", 0)
        missing = x.XInternAtom(d, b"UNOWNED_TEST_SELECTION", 0)
        names = {root: "root"}

        def sync():
            x.XSync(d, 0)
            time.sleep(.3)

        def create(name, origin):
            w = x.XCreateSimpleWindow(d, root, origin, 100, 350, 165, 1, 0, 0xeeeeee)
            names[w] = name
            x.XStoreName(d, w, name.encode())
            x.XMapWindow(d, w)
            sync()
            return w

        def check(active, state, origin, *, visible=True, container=None):
            w = b
            sync()
            focus, child, parent = C.c_ulong(), C.c_ulong(), C.c_ulong()
            n = C.c_uint()
            children = C.POINTER(C.c_ulong)()
            x.XQueryTree(d, w, C.byref(child), C.byref(parent), C.byref(children), C.byref(n))
            if children:
                x.XFree(children)
            x.XGetInputFocus(d, C.byref(focus), C.byref(C.c_int()))
            cx, cy = C.c_int(), C.c_int()
            x.XTranslateCoordinates(d, w, root, 0, 0, C.byref(cx), C.byref(cy), C.byref(child))
            info = sp.check_output(["xwininfo", "-id", hex(w)], env=env, text=True, timeout=5)
            wmstate = sp.check_output(["xprop", "-id", hex(w), "_NET_WM_STATE"], env=env, text=True, timeout=5)
            actual = names.get(focus.value, "-"), "IsViewable" in info, (cx.value, cy.value)
            assert actual == (active, visible, origin), (actual, active, visible, origin)
            assert wmstate.strip().endswith(f"= {state:#x}, 0x0"), wmstate
            if container is not None:
                assert parent.value == container, (parent.value, container)

        log = cwd / "rio.log"
        manager = str(Path(sys.argv[1]).resolve())
        with log.open("w") as stream:
            rio = sp.Popen([manager], cwd=cwd, env=env, stderr=stream)
        try:
            time.sleep(.8)
            a = create("A", 100)
            b = create("B", 280)
            owner = x.XGetSelectionOwner(d, running)
            assert owner
            x.XConvertSelection(d, running, 31, 31, a, 0)
            notify = SelectionNotify(31, 0, 1, d, owner, missing, 31, 0, 0)
            x.XSendEvent(d, owner, 0, 0, C.byref(notify))
            x.XSetSelectionOwner(d, running, a, 0)
            x.XCirculateSubwindowsUp(d, root)
            check("B", 1, (280, 100))
            assert x.XGetSelectionOwner(d, running) == a
            if case == "hidden":
                # An iconic window retains its frame until manager cleanup.
                x.XIconifyWindow(d, b, 0)
                check("A", 3, (280, 100), visible=False)
                x.XReparentWindow(d, b, a, 10, 15)
                check("A", 3, (110, 115), visible=False, container=a)
                x.XMapWindow(d, b)
                check("A", 3, (110, 115), container=a)
                final = (3, (281, 101))
            elif case == "direct":
                # Reparenting a live window directly to the root implicitly
                # withdraws it. The server still maps the borderless client.
                x.XReparentWindow(d, b, root, 640, 250)
                check("A", 0, (280, 100), container=root)
                final = (0, (280, 100))
            else:
                # The same implicit withdrawal from a live transfer restores
                # the old origin. A later map request uses the retained frame.
                x.XReparentWindow(d, b, a, 10, 15)
                check("A", 0, (280, 100), container=root)
                x.XReparentWindow(d, b, root, 640, 250)
                check("A", 1, (279, 99))
                final = (1, (281, 101))
            sp.run([manager, "exit"], env=env, cwd=cwd, check=True, timeout=5)
            assert rio.wait(timeout=5) == 0
            check("-", *final, container=root)
            assert x.XGetSelectionOwner(d, running) == a
            expected = [f"rio: Selection{kind} (this should not happen)"
                        for kind in ("Request", "Notify", "Clear")]
            expected.append("It must be the warlock Krill!")
            assert log.read_text().splitlines() == expected, log.read_text()
            print(case, "passed", flush=True)
        finally:
            if rio.poll() is None:
                rio.terminate()
                rio.wait(timeout=5)


for case in ("transfer", "hidden", "direct"):
    exercise(case)
