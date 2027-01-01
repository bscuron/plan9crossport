"""Check rio's transient owners and focus decisions on private Xvfb roots."""
import ctypes as C
from pathlib import Path
import os
import runpy
import subprocess as sp
import sys
import time

fixture = runpy.run_path(str(Path(__file__).with_name("rio-reference.py")))
with fixture["private_display"](Path(os.environ["PLAN9"]), second=True) as (s, env, cwd):
    x, d = s.x, s.display
    x.XRootWindow.restype = x.XCreateSimpleWindow.restype = C.c_ulong
    x.XInternAtom.restype = C.c_ulong
    transient = x.XInternAtom(d, b"WM_TRANSIENT_FOR", 0)
    names = {}

    def map_twice(w):
        # The private server must see both requests before rio can
        # process the first one and make the client viewable.
        x.XGrabServer(d)
        try:
            x.XMapWindow(d, w)
            x.XMapWindow(d, w)
        finally:
            x.XUngrabServer(d)

    def create(name, owner=None, *, screen=0, ty=33, fmt=32, normal=None,
               group=None, iconic=None, active=None, hidden="", twice=False):
        w = x.XCreateSimpleWindow(d, x.XRootWindow(d, screen), 50 + 250*(len(names)%4),
                                  100 + 200*(len(names)//4), 200, 120, 1, 0, 0xeeeeee)
        names[w] = name
        if owner is not None:
            value = C.c_ulong(owner)
            x.XChangeProperty(d, w, transient, ty, fmt, 0, C.byref(value), 32//fmt)
        if normal is not None:
            hints = (C.c_ulong * 18)(16)
            x.XChangeProperty(d, w, 40, normal, 32, 0, C.byref(hints), 18)
        if group is not None:
            hints = (C.c_ulong * 9)(1 << 6, 0, 0, 0, 0, 0, 0, 0, group)
            x.XChangeProperty(d, w, 35, 35, 32, 0, C.byref(hints), 9)
        if iconic is not None:
            hints = (C.c_ulong * 9)(1 << 1, 0, 3)
            ty, count = iconic
            x.XChangeProperty(d, w, 35, ty, 32, 0, C.byref(hints), count)
        if twice:
            map_twice(w)
        else:
            x.XMapWindow(d, w)
        check(active or name, hidden)
        return w

    def check(active, hidden=""):
        x.XSync(d, 0)
        time.sleep(.25)
        w = C.c_ulong()
        revert = C.c_int()
        x.XGetInputFocus(d, C.byref(w), C.byref(revert))
        assert names.get(w.value) == active, (names, names.get(w.value), active)
        for window, name in names.items():
            info = sp.check_output(["xwininfo", "-id", hex(window)], env=env,
                                   text=True, timeout=5)
            assert ("IsViewable" in info) == (name not in hidden), (name, hidden, info)

    rio = sp.Popen([str(Path(sys.argv[1]).resolve())], env=env, cwd=cwd)
    try:
        time.sleep(.7)
        # Neither an inactive owner nor a hidden owner controls the
        # visibility of its dialog. Hide and restore each independently.
        a = create("A")
        b = create("B")
        other_dialog = create("C", a, active="B", twice=True)
        dialog = create("D", b, twice=True)
        # Hiding D skips an iconic client on either side of the
        # fallback in focus history. Withdrawing the skipped window
        # and remapping it as an inactive dialog must not revive it.
        for skipped, fallback in [(b, a), (a, b)]:
            x.XIconifyWindow(d, skipped, 0)
            check("D", names[skipped])
            x.XIconifyWindow(d, dialog, 0)
            check(names[fallback], names[skipped] + "D")
            x.XSetTransientForHint(d, skipped, other_dialog)
            x.XWithdrawWindow(d, skipped, 0)
            check(names[fallback], names[skipped] + "D")
            x.XMapWindow(d, skipped)
            check(names[fallback], "D")
            x.XIconifyWindow(d, fallback, 0)
            check(None, names[fallback] + "D")
            x.XDeleteProperty(d, skipped, transient)
            x.XIconifyWindow(d, skipped, 0)
            check(None, "ABD")
            x.XMapWindow(d, a)
            check("A", "BD")
            x.XMapWindow(d, b)
            check("B", "D")
            x.XMapWindow(d, dialog)
            check("D")
        # A withdrawn dialog follows its updated owner on the next map.
        for owner, active in [(a, "B"), (b, "D")]:
            x.XWithdrawWindow(d, dialog, 0)
            check("B", "D")
            x.XSetTransientForHint(d, dialog, owner)
            x.XMapWindow(d, dialog)
            check(active)
        # A property change after a MapRequest affects only the next
        # remap, even when both requests reach the server together.
        x.XSetTransientForHint(d, dialog, a)
        check("D")
        s.xt.XTestGrabControl(d, 1)
        for owner, active, menu in [(b, "B", False), (None, "D", False), (b, "B", True)]:
            x.XWithdrawWindow(d, dialog, 0)
            check("B", "D")
            if menu:
                s.move(1100, 370)
                s.button(3, True)
            else:
                x.XGrabServer(d)
            try:
                x.XMapWindow(d, dialog)
                # C's timestamp() can consume the first PropertyNotify
                # during activation. Keep the owner change separate.
                x.XStoreName(d, dialog, b"remap")
                if owner is None:
                    x.XDeleteProperty(d, dialog, transient)
                else:
                    x.XSetTransientForHint(d, dialog, owner)
            finally:
                if menu:
                    s.move(850, 370)
                    s.button(3, False)
                else:
                    x.XUngrabServer(d)
            check(active)
        x.XWithdrawWindow(d, dialog, 0)
        check("B", "D")
        x.XMapWindow(d, dialog)
        check("D")
        # Current is global across both roots.
        other = create("E", dialog, screen=1, twice=True)
        create("F", other)
        # Wrong type or format on WM_TRANSIENT_FOR leaves no owner.
        create("G", a, ty=6)
        create("H", a, fmt=8)
        create("I", a, fmt=16)
        # An invalid WM_NORMAL_HINTS falls back to a fixed-size client.
        # Valid PMinSize without PSize allows placement and activation.
        create("J", a, normal=6, active="I", twice=True)
        placed = create("K", a, normal=41)
        # A window group alone neither inhibits focus nor groups hides.
        member = create("L", group=a)
        x.XIconifyWindow(d, a, 0)
        check("L", "A")
        x.XIconifyWindow(d, member, 0)
        check("K", "AL")
        # Wrongly typed or short WM_HINTS must not start a dialog hidden.
        one = create("M", placed, iconic=(6, 9), hidden="AL")
        two = create("N", one, iconic=(35, 3), hidden="AL")
        create("O", two, iconic=(35, 8), active="N", hidden="ALO")
        create("P", two, iconic=(35, 9), active="N", hidden="ALOP")
        # Removing the owner leaves the dialog current. A duplicate
        # remap with that stale owner must not take focus from K.
        x.XDestroyWindow(d, one)
        del names[one]
        check("N", "ALOP")
        x.XWithdrawWindow(d, two, 0)
        check("K", "ALNOP")
        map_twice(two)
        check("K", "ALOP")
        assert rio.poll() is None
        print("transient focus, groups, hints and independent hides passed")
    finally:
        rio.terminate()
        rio.wait(timeout=5)
