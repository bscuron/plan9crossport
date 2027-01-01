"""Observe rio gestures on disposable clients with and without WM_DELETE_WINDOW."""
from pathlib import Path
import ctypes as C
import os
import runpy
import subprocess as sp
import sys
import time

fixture = runpy.run_path(str(Path(__file__).with_name("rio-reference.py")))
check = fixture["check"]
client = r"""
#include <X11/Xlib.h>
#include <stdio.h>
#include <stdlib.h>
int main(int argc, char **argv) {
    Display *d = XOpenDisplay(NULL);
    if (!d) return 1;
    Window w = XCreateSimpleWindow(d, DefaultRootWindow(d), atoi(argv[1]), 180, 300, 230, 1, 0, 0xeeeeee);
    XStoreName(d, w, argv[1]);
    XSelectInput(d,w,ButtonPressMask|StructureNotifyMask|FocusChangeMask);
    Atom del = XInternAtom(d,"WM_DELETE_WINDOW",False);
    Atom proto[] = {del, XInternAtom(d,"WM_TAKE_FOCUS",False)};
    if (argc > 2) XSetWMProtocols(d,w,proto,2);
    XMapWindow(d,w);
    printf("0x%lx\n", w);
    fflush(stdout);
    for (;;) {
        XEvent e;
        XNextEvent(d,&e);
        if (e.type == ButtonPress) printf("B%d\n",e.xbutton.button);
        if (e.type == ClientMessage && e.xclient.data.l[0] == del) puts("close");
        if (e.type == ClientMessage && e.xclient.data.l[0] == proto[1]) puts("takefocus");
        if (e.type == DestroyNotify) puts("destroy");
        fflush(stdout);
    }
}
"""


def exercise(manager, stop):
    with fixture["private_display"](Path(os.environ["PLAN9"]), second=stop.startswith("dual")) as (s, env, cwd):
        src = cwd / "client.c"
        src.write_text(client)
        sp.run(["cc", "-I/usr/X11R6/include", str(src), "-L/usr/X11R6/lib", "-lX11",
                "-o", str(cwd / "probe")], check=True)
        s.xt.XTestGrabControl(s.display, 1)
        s.x.XSync(s.display, 0)
        procs = []
        def run(*args, output=None, display=env["DISPLAY"]):
            p = sp.Popen(args, cwd=cwd, env=dict(env, DISPLAY=display), stdout=output, stderr=sp.DEVNULL)
            procs.append(p)
            time.sleep(.4)
            return p

        def state(w):
            out = sp.check_output(["xwininfo", "-id", w], env=env, text=True)
            return [int(line.split()[-1]) for line in out.splitlines()
                    if "Absolute upper-left" in line or "Width:" in line or "Height:" in line] + ["IsViewable" in out]

        def menu(offset):
            s.move(900, 120)
            s.button(3, True)
            s.move(900, 120 + 16*offset)
            s.button(3, False)

        try:
            a = run("./probe", "100", output=open(cwd/"a", "w"))
            display = env["DISPLAY"] + (".1" if stop.startswith("dual") else "")
            b = run("./probe", "500", "delete", output=open(cwd/"b", "w"), display=display)
            wa, wb = [(cwd/file).read_text().splitlines()[0] for file in ("a", "b")]
            if stop in ("history", "revert"):
                c = run("./probe", "900", output=open(cwd / "c", "w"))
                wc = (cwd / "c").read_text().splitlines()[0]
            rio = run(manager, "-virtuals", "2")
            time.sleep(.5)
            assert rio.poll() is None
            initial = state(wa)
            print("initial", initial, state(wb), flush=True)
            if stop == "clicks":
                s.click(1, 600, 310)
                for button in (4, 5):
                    s.click(button, 170, 310)
                    s.click(button, 600, 310)
                def wheels(client):
                    return [line for line in (cwd/client).read_text().splitlines() if line in ("B4", "B5")]
                check(not wheels("a"), "Inactive client received wheel events")
                check(wheels("b") == ["B4", "B5"], "Active client missed wheel events")
                for offset in (1, 2, 1):  # Reshape, Delete, Hide
                    menu(offset)
                    s.move(170, 310)
                    s.button(3, True)
                    check(a.poll() is None and state(wa) == initial, "Action ran on press")
                    s.move(600, 310)
                    s.button(3, False)
                    check(a.poll() is None and state(wa) == initial, "Action ran after crossing clients")
                    old = (cwd/"b").read_text().count("B1")
                    s.click(1, 600, 310)
                    check((cwd/"b").read_text().count("B1") == old + 1, "Target grab persisted")
                for button in (1, 2, 3, 4, 5):
                    s.click(button, 98, 280)
                    check(state(wa) == initial, "Stationary border click changed geometry")
                for x, y in ((98, 282), (99, 280)):
                    s.move(98, 280)
                    s.button(1, True)
                    s.move(x, y)
                    s.button(1, False)
                    check(state(wa) == initial, "Motion inside border changed geometry")
                s.move(98, 280)
                s.button(1, True)
                s.move(150, 280)
                s.move(98, 280)
                s.button(1, False)
                check(state(wa)[2] == 298, "Returning to press position canceled a real pull")
                return
            if stop in ("revert", "grabs", "chord", "focus", "history", "no-prior", "dual", "dual-switch"):
                def focus():
                    window, revert = C.c_ulong(), C.c_int()
                    s.x.XGetInputFocus(s.display, C.byref(window), C.byref(revert))
                    return hex(window.value)
                def alt_tab(shift):
                    keys = [0xffe9] + ([0xffe1] if shift else []) + [0xff09]
                    for down, codes in ((1, keys), (0, reversed(keys))):
                        for sym in codes:
                            code = s.x.XKeysymToKeycode(s.display, C.c_ulong(sym))
                            s.xt.XTestFakeKeyEvent(s.display, code, down, C.c_ulong(15))
                    s.x.XSync(s.display, 0)
                    time.sleep(.25)
                if stop == "grabs":
                    x, d = s.x, s.display
                    child = x.XCreateSimpleWindow(d, int(wa, 0), 20, 20, 60, 45, 0, 0, 0xeeeeee)
                    x.XMapWindow(d, child)
                    x.XSync(d, 0)
                    s.click(1, 600, 310)
                    s.move(145, 220)
                    check(focus() == wb, "Ordinary pointer entry promoted the owner")
                    for keyboard in (False, True):
                        for window in (int(wa, 0), child):
                            s.click(1, 600, 310)
                            check(focus() == wb, "Initial focus")
                            if keyboard:
                                status = x.XGrabKeyboard(d, window, 0, 1, 1, 0)
                            else:
                                status = x.XGrabPointer(d, window, 0, 0, 1, 1, 0, 0, 0)
                            check(status == 0, "Grab failed")
                            time.sleep(.3)
                            held = focus()
                            if keyboard:
                                x.XUngrabKeyboard(d, 0)
                            else:
                                x.XUngrabPointer(d, 0)
                            x.XSync(d, 0)
                            time.sleep(.3)
                            # Only a child grab produces NotifyNonlinearVirtual
                            # for the client. Releasing it preserves focus.
                            expected = wa if window == child else wb
                            check(held == expected and focus() == expected,
                                  f"Grab focus mismatch keyboard={keyboard} child={window == child}")
                    return
                if stop == "chord":
                    s.click(1, 170, 310)
                    s.click(1, 600, 310)
                    s.move(920, 300)
                    s.button(2, True)
                    popup = s.pointer_state()[2]
                    check(popup, "Missing desktop menu")
                    s.move(920, 316)
                    s.button(1, True)
                    s.button(2, False)
                    check(s.pointer_state()[2] == popup, "Menu disappeared during chord")
                    s.button(3, True)
                    check(s.pointer_state()[2] == popup, "Button 3 replaced the canceled menu")
                    s.move(1040, 300)
                    s.button(3, False)
                    s.button(1, False)
                    check(focus() == wb and state(wa)[-1], "Chord switched desktops")
                    s.move(920, 300)
                    s.button(2, True)
                    child = s.pointer_state()[2]
                    root = C.c_ulong()
                    geom = [C.c_int() for _ in range(6)]
                    assert child and s.x.XGetGeometry(s.display, C.c_ulong(child), C.byref(root),
                                                       *(C.byref(v) for v in geom))
                    check(geom[1].value == 276, "Canceled row was forgotten")
                    alt_tab(False)
                    check(focus() == wb, "Alt-Tab changed focus inside the menu")
                    s.move(1040, 300)
                    s.button(2, False)
                    check(focus() == wa, "Alt-Tab lost after the menu closed")
                    menu(4)  # Hide awaits a button 3 target.
                    alt_tab(False)
                    check(focus() == wa, "Alt-Tab changed focus during target selection")
                    s.click(1, 900, 120)
                    check(focus() == wb, "Alt-Tab lost after canceling the target")
                    return
                if stop.startswith("dual"):
                    def click(screen, x):
                        s.x.XRootWindow.restype = C.c_ulong
                        root = C.c_ulong(s.x.XRootWindow(s.display, screen))
                        s.x.XWarpPointer(s.display, 0, root, 0, 0, 0, 0, x, 310)
                        s.x.XSync(s.display, 0)
                        time.sleep(.1)
                        s.button(1, True)
                        s.button(1, False)
                    order = []
                    for screen, x in [(0, 170), (1, 600), (0, 170), (1, 600)]:
                        click(screen, x)
                        order.append({wa: "A", wb: "B"}.get(focus(), "-"))
                    expected = ["A", "B", "A", "B", "A"]
                    if stop == "dual-switch":
                        for button in [5, 4]:
                            s.click(button, 50, 110)
                            time.sleep(.25)
                            order.append({wa: "A", wb: "B"}.get(focus(), "-"))
                        expected = ["A", "B", "A", "B", "-", "B", "-"]
                    b.terminate()
                    b.wait(timeout=5)
                    time.sleep(.5)
                    order.append({wa: "A", wb: "B"}.get(focus(), "-"))
                    check(order == expected, f"Cross-screen focus sequence {order}")
                    return
                if stop == "revert":
                    def transition(op, window, active):
                        w = int(window, 0)
                        if op == "map":
                            s.x.XMapWindow(s.display, w)
                        elif op == "hide":
                            s.x.XIconifyWindow(s.display, w, 0)
                        else:
                            s.x.XWithdrawWindow(s.display, w, 0)
                        s.x.XSync(s.display, 0)
                        time.sleep(.25)
                        actual = focus()
                        if actual not in (wa, wb, wc):
                            actual = None
                        check(actual == active, f"{op} {window} focus {actual}, expected {active}")

                    # Withdraw the only focused client. The next focus
                    # chain starts empty even if that client remaps.
                    s.click(1, 600, 310)
                    transition("withdraw", wb, None)
                    s.click(1, 170, 310)
                    transition("map", wb, wa)
                    transition("hide", wa, None)
                    # Explicitly hiding the current client skips it when
                    # choosing a fallback, even after withdrawal and remap.
                    transition("map", wa, wa)
                    s.click(1, 600, 310)
                    transition("hide", wb, wa)
                    transition("withdraw", wb, wa)
                    transition("map", wb, wa)
                    transition("hide", wa, None)
                    # Ordinary withdrawal preserves a live revert chain.
                    transition("map", wa, wa)
                    s.click(1, 600, 310)
                    transition("withdraw", wb, wa)
                    transition("map", wb, wa)
                    transition("hide", wa, wb)
                    # An inactive hidden client also retains its place.
                    transition("map", wa, wa)
                    s.click(1, 600, 310)
                    s.click(1, 1010, 310)
                    transition("hide", wb, wc)
                    transition("withdraw", wb, wc)
                    transition("map", wb, wc)
                    menu(3)
                    s.click(3, 1010, 310)
                    c.wait(timeout=5)
                    time.sleep(.25)
                    check(focus() == wb, "Delete skipped the remapped client")
                    return
                if stop == "history":
                    s.click(1, 170, 310)
                    s.click(1, 600, 310)
                    s.click(1, 1010, 310)
                    check(focus() == wc, "Expected third client to have focus")
                    alt_tab(True)
                    alt_tab(True)
                    check(focus() == wc, "Lowering clients changed keyboard focus")
                    for offset, x, hidden, previous in [(4, 1010, wc, wb), (0, 600, wb, wa)]:
                        menu(offset)
                        s.click(3, x, 310)
                        time.sleep(.25)
                        check(not state(hidden)[-1], "Hide did not unmap the selected client")
                        check(focus() == previous, "Hide reverted by stacking order instead of focus")
                    return
                if stop == "no-prior":
                    s.click(1, 170, 310)
                    check(focus() == wa, "First client did not gain focus")
                    menu(4)
                    s.click(3, 170, 310)
                    time.sleep(.25)
                    check(not state(wa)[-1] and focus() not in (wa, wb),
                          "Hide activated a client that never received focus")
                    return
                print("focus",wa,wb,focus(),flush=True)
                s.click(1,170,310)
                s.click(1,170,310)
                check(focus() == wa and (cwd/"a").read_text().splitlines()[1:] == ["B1"],
                      "Inactive B1 must focus and consume only the first click")
                s.click(2,600,310)
                check(focus() == wb and "B2" not in (cwd/"b").read_text(), "Inactive B2 focus")
                alt_tab(False)
                check(focus() == wa, "Alt-Tab focus")
                alt_tab(True)
                check(focus() == wa, "Shift-Alt-Tab changed focus")
                s.click(1,600,310)
                s.move(170,310)
                s.button(3,True)
                menu_image=s.snapshot("inactive")
                check(menu_image.color(145,310) == "448844", "Inactive B3 menu")
                s.move(400,400)
                s.button(3,False)
                return
            if stop == "delete":
                menu(3)
                s.move(150, 215)
                s.button(3, True)
                check(a.poll() is None and state(wa)[-1], "Delete fired before release")
                s.button(3, False)
                time.sleep(.3)
                check(a.poll() is not None, "Delete left the X connection alive")
                menu(0)
                s.click(3, 600, 310)
                check(b.poll() is None and "close" in (cwd/"b").read_text(), "Missing WM_DELETE_WINDOW")
                menu(0)
                shift = s.x.XKeysymToKeycode(s.display, C.c_ulong(0xffe1))
                s.xt.XTestFakeKeyEvent(s.display,shift,1,C.c_ulong(10))
                s.click(3,600,310)
                s.xt.XTestFakeKeyEvent(s.display,shift,0,C.c_ulong(10))
                s.x.XSync(s.display,0)
                check(b.poll() is not None, "Shift-Delete ignored")
                return
            s.click(1, 600, 310)
            s.click(1, 170, 310)
            s.click(1, 170, 310)
            s.click(2, 600, 310)
            print("events", (cwd/"a").read_text().splitlines()[1:], (cwd/"b").read_text().splitlines()[1:], flush=True)
            s.click(1, 98, 280)
            check(state(wa) == initial, "Click changed the border geometry")
            s.click(5, 98, 280)
            check(state(wa) == initial, "Wheel tick changed the border geometry")
            menu(4)
            s.move(150, 215)
            s.button(3, True)
            check(state(wa)[-1], "Hide fired before release")
            s.move(940, 430)
            s.button(3, False)
            check(state(wa)[-1], "Release off target did not cancel Hide")
            menu(0)
            s.click(3, 150, 215)
            check(not state(wa)[-1], "Hide on release failed")
            if stop == "restart":
                sp.run([manager, "restart"], env=env, cwd=cwd, check=True, timeout=5)
                time.sleep(1)
            elif stop == "kill":
                rio.kill()
                rio.wait(timeout=4)
            else:
                rio.terminate()
                rio.wait(timeout=4)
            check(state(wa)[-1] == (stop != "restart"), f"{stop} hidden window state")
            check(state(wb)[-1], f"{stop} lost visible client")
        finally:
            for p in reversed(procs):
                if p.poll() is None:
                    p.terminate()
                    p.wait(timeout=5)


for action in sys.argv[2:] or ["revert", "grabs", "chord", "clicks", "focus", "history", "no-prior", "dual", "dual-switch", "delete", "restart", "term", "kill"]:
    exercise(str(Path(sys.argv[1]).resolve()), action)
    print(action, "passed", flush=True)
