"""Check MapRequest and keyboard focus while X11 rio holds the pointer."""
import ctypes as C
import os
from pathlib import Path
import runpy
import subprocess as sp
import sys
import time

fixture = runpy.run_path(str(Path(__file__).with_name("rio-reference.py")))


def exercise(case):
    startup = case.startswith("startup-")
    with fixture["private_display"](Path(os.environ["PLAN9"]), second=not startup or case == "startup-dual") as (s, env, cwd):
        x, d = s.x, s.display
        x.XRootWindow.restype = x.XCreateSimpleWindow.restype = C.c_ulong
        s.xt.XTestGrabControl(d, 1)
        x.XSync(d, 0)
        names = {}
        state = x.XInternAtom(d, b"_NET_WM_STATE", 0)

        def set_group(w, group):
            hints = (C.c_ulong * 9)(1 << 6, 0, 0, 0, 0, 0, 0, 0, group)
            x.XChangeProperty(d, w, 35, 35, 32, 0, hints, 9)

        def create(name, screen=0, owner=None, mapped=True, group=None):
            w = x.XCreateSimpleWindow(d, x.XRootWindow(d, screen), 100 + 290*len(names),
                                      100, 230, 150, 1, 0, 0xeeeeee)
            names[w] = name
            x.XStoreName(d, w, name.encode())
            if owner is not None:
                x.XSetTransientForHint(d, w, owner)
            if group is not None:
                set_group(w, group)
            if name in ("T", "U"):
                instance = b"t" * 401 if case == "two-terminals" and name == "T" else b"probe"
                klass = instance + b"\0HeldTerm\0"
                if case == "instance-only" and name == "T":
                    klass = instance
                if case == "empty-class" and name == "T":
                    klass = b""
                x.XChangeProperty(d, w, 67, 31, 8, 0, klass, len(klass))
            if mapped:
                x.XMapWindow(d, w)
            x.XSync(d, 0)
            time.sleep(.25)
            return w

        def tab(reverse=False):
            keys = [0xffe9] + ([0xffe1] if reverse else []) + [0xff09]
            for down, codes in [(1, keys), (0, reversed(keys))]:
                for sym in codes:
                    code = x.XKeysymToKeycode(d, C.c_ulong(sym))
                    s.xt.XTestFakeKeyEvent(d, code, down, C.c_ulong(15))
            x.XSync(d, 0)
            time.sleep(.25)

        def check(label, active="B", expected="AB"):
            x.XSync(d, 0)
            time.sleep(.2)
            focus = C.c_ulong()
            x.XGetInputFocus(d, C.byref(focus), C.byref(C.c_int()))
            managed = ""
            for w, name in names.items():
                ty, n, after = C.c_ulong(), C.c_ulong(), C.c_ulong()
                fmt = C.c_int()
                data = C.c_void_p()
                assert not x.XGetWindowProperty(d, w, state, 0, 2, 0, state, C.byref(ty),
                                               C.byref(fmt), C.byref(n), C.byref(after), C.byref(data))
                if data.value:
                    if n.value and C.c_ulong.from_address(data.value).value == 1:
                        managed += name
                    x.XFree(data)
            actual = (names.get(focus.value, "-"), managed)
            assert actual == (active, expected), (case, label, actual, active, expected)

        def origin(w):
            px, py, child = C.c_int(), C.c_int(), C.c_ulong()
            assert x.XTranslateCoordinates(d, w, x.XRootWindow(d, 0), 0, 0,
                                           C.byref(px), C.byref(py), C.byref(child))
            return px.value, py.value

        def delayed():
            first = create("A", mapped=False)
            create("B")
            create("C")
            return first, create("D", mapped=False)

        if case == "startup-iconic":
            a = create("A", mapped=False)
            b = create("B")
            c = create("C", mapped=False)
            iconic = (C.c_ulong * 2)(3, 0)
            for w in (a, b, c):
                x.XChangeProperty(d, w, state, state, 32, 0, iconic, 2)
            wm = x.XInternAtom(d, b"WM_STATE", 0)
            x.XChangeProperty(d, c, wm, wm, 32, 0, iconic, 2)
            x.XSync(d, 0)
        elif case in ("startup-late", "startup-forget", "startup-raise", "startup-lower"):
            first, last = delayed()
        elif startup:
            create("A")
            create("B")
            create("C", screen=int(case == "startup-dual"))
        change_owner = case in ("change-hidden", "change-withdrawn")
        rio = sp.Popen([str(Path(sys.argv[1]).resolve()), "-virtuals", "2", "-term", "true"],
                       cwd=cwd, env=env, stderr=sp.PIPE if change_owner else None)
        try:
            time.sleep(.8)
            if case == "startup-iconic":
                def visible(expected):
                    for w, name in names.items():
                        info = sp.check_output(["xwininfo", "-id", hex(w)], env=env,
                                               text=True, timeout=5)
                        assert ("IsViewable" in info) == (name in expected), (name, expected, info)

                # scanwins only hid B. The first request for A applies
                # its initial state, and the second unhides it.
                check("startup", "-", "")
                visible("")
                x.XMapWindow(d, a)
                check("initial map", "-", "")
                visible("")
                x.XMapWindow(d, a)
                check("unhide", "A", "A")
                visible("A")
                sp.run([str(Path(sys.argv[1]).resolve()), "restart"], env=env,
                       cwd=cwd, check=True, timeout=5)
                time.sleep(1)
                check("restart", "-", "A")
                visible("A")
                x.XMapWindow(d, b)
                check("restore B", "B", "AB")
                visible("AB")
                # C never requested a map, so exit must leave it alone.
                rio.terminate()
                rio.wait(timeout=5)
                visible("AB")
                print(case, "passed", flush=True)
                return
            if case in ("startup-raise", "startup-lower"):
                # A leaves the root before its first map, then returns
                # with a fresh position. D never maps at all.
                check("startup", "-", "BC")
                x.XReparentWindow(d, first, last, 0, 0)
                check("inside D", "-", "BC")
                x.XReparentWindow(d, first, x.XRootWindow(d, 0), 100, 100)
                x.XDestroyWindow(d, last)
                del names[last]
                check("returned", "-", "BC")
                create("E")
                change = x.XRaiseWindow if case == "startup-raise" else x.XLowerWindow
                change(d, first)
                check("configure before map", "E", "BCE")
                x.XMapWindow(d, first)
                check("mapped", "A", "ABCE")
                for expected in ("CEAC" if case == "startup-raise" else "CAEC"):
                    tab()
                    check("forward", expected, "ABCE")
                assert rio.poll() is None
                print(case, "passed", flush=True)
                return
            if case in ("startup-late", "startup-forget", "late-map"):
                if not startup:
                    first, last = delayed()
                def cycle(sequence, visible):
                    check("initial", sequence[0], visible)
                    for expected in sequence[1:]:
                        tab()
                        check("forward", expected, visible)
                if case == "startup-forget":
                    # Destroying the unmapped first client makes B
                    # the excluded tail of the reference client list.
                    x.XDestroyWindow(d, first)
                    del names[first]
                    cycle("-CCCC", "BC")
                else:
                    # A and D reserve their places before either maps.
                    cycle("-BCBC" if startup else "CBCBC", "BC")
                    x.XMapWindow(d, last)
                    cycle("DDBCD", "BCD")
                    x.XMapWindow(d, first)
                    cycle("ABCDB" if startup else "AABCD", "ABCD")
                assert rio.poll() is None
                print(case, "passed", flush=True)
                return
            if startup:
                check("startup", "-", "ABC")
                reverse = 0 if case == "startup-dual" else int(case[-1])
                for _ in range(reverse):
                    tab(True)
                    check("reverse", "-", "ABC")
                # scanwins leaves the first client at the list tail.
                # Forward shuffle excludes that link. Rotating once
                # or twice moves rio's own windows there instead.
                cycle = ("BCBCBCDBCD", "ABCABCADBC", "ABCABCADBC", "ABABABDABD")[reverse]
                for i, expected in enumerate(cycle):
                    if i == 4:
                        create("D")
                        check("new client", "D", "ABCD")
                    tab()
                    check("forward", expected, "ABC" if i < 4 else "ABCD")
                assert rio.poll() is None
                print(case, "passed", flush=True)
                return
            if change_owner:
                a = create("A")
                b = create("B")
                dialog = create("D", owner=b, group=a)
                check("dialog", "D", "ABD")
                set_group(dialog, b)
                x.XSetTransientForHint(d, dialog, a)
                check("switch owner and group", "D", "ABD")
                if case == "change-hidden":
                    x.XIconifyWindow(d, a, 0)
                else:
                    x.XWithdrawWindow(d, a, 0)
                check("owner gone", "D", "BD")
                # Above makes A current in rio, but X cannot focus it
                # while unmapped. Restoring A leaves X focus on D.
                x.XRaiseWindow(d, a)
                check("raise owner", "D", "BD")
                x.XMapWindow(d, a)
                check("restore owner", "D", "ABD")
                x.XWithdrawWindow(d, dialog, 0)
                check("withdraw dialog", "-", "AB")
                x.XMapWindow(d, dialog)
                check("remap dialog", "D", "ABD")
                x.XIconifyWindow(d, dialog, 0)
                check("return to new owner", "A", "AB")
                assert rio.poll() is None
                rio.terminate()
                _, errors = rio.communicate(timeout=5)
                expected = f"rio: X_SetInputFocus({a:#x}): BadMatch (invalid parameter attributes)"
                assert errors.decode().splitlines().count(expected) == 1, errors
                print(case, "passed", flush=True)
                return
            if case in ("hidden-owner", "hidden-owner-switch", "withdrawn-owner-switch"):
                leader = create("G", mapped=False)
                a = create("A", group=leader)
                b = create("B", owner=a, group=leader)
                check("dialog")
                x.XIconifyWindow(d, a, 0)
                check("hide owner", "B", "B")
                # Compare an uninterrupted revert chain with a desktop
                # round trip while A is either hidden or withdrawn.
                if case == "withdrawn-owner-switch":
                    x.XWithdrawWindow(d, a, 0)
                    check("withdraw owner", "B", "B")
                if case != "hidden-owner":
                    s.click(5, 50, 50)
                    check("away", "-", "")
                    s.click(4, 50, 50)
                    check("back", "B", "B")
                if case != "withdrawn-owner-switch":
                    x.XWithdrawWindow(d, a, 0)
                    check("withdraw owner", "B", "B")
                x.XMapWindow(d, a)
                check("return owner")
                x.XIconifyWindow(d, b, 0)
                check("hide dialog", "A" if case == "hidden-owner" else "-", "A")
                assert rio.poll() is None
                print(case, "passed", flush=True)
                return
            a = create("A")
            b = create("B")
            check("start")
            s.move(1000, 300)
            if case.startswith("owner-remap-"):
                count = int(case.rsplit("-", 1)[1])
                c = create("C")
                create("D", owner=c)
                check("dialog", "D", "ABCD")
                s.click(1, 720, 150)
                check("owner", "C", "ABCD")
                x.XWithdrawWindow(d, c, 0)
                check("withdraw", "D", "ABD")
                # The first reverse rotation moves the withdrawn owner.
                for _ in range(count):
                    tab(True)
                    check("reverse", "D", "ABD")
                x.XMapWindow(d, c)
                check("remap", "D", "ABCD")
                for expected in ("ABDCAB", "ABDCAB", "ABCABC", "DACDAC")[count]:
                    tab()
                    check("forward", expected, "ABCD")
                assert rio.poll() is None
                print(case, "passed", flush=True)
                return
            if case == "owner-destroy":
                c = create("C", owner=b)
                dialog = create("D", owner=a)
                x.XSetTransientForHint(d, dialog, c)
                check("changed owner", "C", "ABCD")
                s.button(2, True)
                x.XDestroyWindow(d, c)
                del names[c]
                check("destroyed", "-", "ABD")
                s.move(1140, 300)
                s.button(2, False)
                # nofocus restores B without raising it above D in
                # the client list used by subsequent Alt-Tab presses.
                check("released", "B", "ABD")
                for expected in "ABD":
                    tab()
                    check("tab", expected, "ABD")
                assert rio.poll() is None
                print(case, "passed", flush=True)
                return
            if case in ("menu-unmap", "menu-withdraw", "sweep-unmap", "sweep-withdraw"):
                sweeping = case.startswith("sweep")
                if sweeping:
                    s.button(3, True)
                    s.move(1000, 316)
                    s.button(3, False)
                    s.click(3, 420, 160)
                    s.move(110, 375)
                    s.button(3, True)
                    s.move(410, 640)
                else:
                    s.button(2, True)
                if case.endswith("withdraw"):
                    x.XWithdrawWindow(d, b, 0)
                else:
                    x.XUnmapWindow(d, b)
                # The server releases focus immediately. rio processes the
                # unmap only after the gesture completes.
                check("unmapped", "-", "AB")
                if sweeping:
                    s.button(3, False)
                else:
                    s.move(1140, 300)
                    s.button(2, False)
                check("released", "A", "A")
                px, py = (114, 379) if sweeping else (390, 100)
                assert origin(b) == (px, py), (case, origin(b))
                x.XMapWindow(d, b)
                check("remapped", "A", "AB")
                assert origin(b) == (px - 1, py - 1), (case, origin(b))
                assert rio.poll() is None
                print(case, "passed", flush=True)
                return
            # A queued terminal-class map can start a second grab after
            # New. The next application must wait for that sweep too.
            if case in ("instance-only", "empty-class"):
                # New accepts a present WM_CLASS even if the second
                # string is missing or the property is empty.
                s.click(3, 1000, 300)
                create("T")
                check("class missing", "T", "ABT")
                create("U")
                check("no second sweep", "U", "ABTU")
                assert rio.poll() is None
                print(case, "passed", flush=True)
                return
            if case == "two-terminals":
                # New belongs to T even though its class name follows
                # a long instance. U requests a map while T waits.
                s.click(3, 1000, 300)
                t = create("T")
                check("waiting")
                u = create("U", owner=t)
                check("queued")
                s.move(130, 400)
                s.button(3, True)
                s.move(530, 660)
                check("sweeping")
                s.button(3, False)
                check("released", "U", "ABTU")
                assert origin(t) == (134, 404), origin(t)
                x.XWithdrawWindow(d, u, 0)
                check("revert", "T", "ABT")
                assert rio.poll() is None
                print(case, "passed", flush=True)
                return
            if case == "terminal":
                s.button(3, True)
                create("T")
                create("C")
                check("menu")
                s.button(3, False)
                check("waiting")
                s.move(130, 400)
                s.button(3, True)
                s.move(530, 660)
                check("sweeping")
                s.button(3, False)
            elif case == "sweep":
                # Reshape spans the target pick and the sweep itself.
                s.button(3, True)
                s.move(1000, 316)
                s.button(3, False)
                create("C")
                check("picking")
                s.click(3, 150, 160)
                create("D")
                check("waiting")
                s.move(110, 375)
                s.button(3, True)
                s.move(410, 640)
                create("E")
                check("sweeping")
                s.button(3, False)
            else:
                s.button(2, True)
                if case == "before":
                    tab()
                if case == "hide":
                    x.XIconifyWindow(d, b, 0)
                else:
                    create("C", int(case == "dual"))
                check("menu")
                if case == "after":
                    tab()
                check("held")
                if case == "desktop":
                    s.move(1000, 316)
                else:
                    s.move(1140, 300)
                s.button(2, False)
            # Alt-Tab before a map leaves the new app current. The
            # reverse order activates the oldest previously mapped app.
            expected = {
                "before": ("C", "ABC"), "after": ("A", "ABC"),
                "dual": ("C", "ABC"), "hide": ("A", "A"),
                "sweep": ("E", "ABCDE"), "terminal": ("C", "ABTC"),
                "desktop": ("C", "C"),
            }
            check("released", *expected[case])
            if case == "desktop":
                s.click(4, 50, 50)
                check("returned")
                s.click(5, 50, 50)
                check("second", "C", "C")
            assert rio.poll() is None
            print(case, "passed", flush=True)
        finally:
            if rio.poll() is None:
                rio.terminate()
                rio.wait(timeout=5)


for case in sys.argv[2:] or ("before", "after", "owner-destroy", "dual", "sweep", "terminal",
                              "two-terminals", "instance-only", "empty-class", "desktop", "hide",
                              "startup-iconic", "startup-late", "startup-forget", "startup-raise", "startup-lower", "late-map",
                              "startup-0", "startup-1", "startup-2", "startup-3", "startup-dual",
                              "change-hidden", "change-withdrawn",
                              "hidden-owner", "hidden-owner-switch", "withdrawn-owner-switch",
                              "owner-remap-0", "owner-remap-1", "owner-remap-2", "owner-remap-3",
                              "menu-unmap", "menu-withdraw", "sweep-unmap", "sweep-withdraw"):
    exercise(case)
