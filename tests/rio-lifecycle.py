"""Observe rio's deletion protocol and client withdrawal on private Xvfb."""
import ctypes as C
import os
from pathlib import Path
import runpy
import select
import signal
import subprocess as sp
import sys
import time

fixture = runpy.run_path(str(Path(__file__).with_name("rio-reference.py")))
client = r"""
#include <X11/Xlib.h>
#include <X11/Xatom.h>
#include <X11/Xutil.h>
#include <stdio.h>
#include <stdlib.h>

int main(int argc, char **argv) {
    Display *d = XOpenDisplay(NULL);
    if (!d) return 1;
    int screen = DefaultScreen(d);
    Window w = XCreateSimpleWindow(d, RootWindow(d, screen), 100, 180, 300, 230, 1, 0, 0xeeeeee);
    Atom tick = XInternAtom(d,"_TEST_RIO_TIMESTAMP",False);
    XSelectInput(d,w,PropertyChangeMask);
    Atom protocols = XInternAtom(d,"WM_PROTOCOLS",False);
    Atom del = XInternAtom(d,"WM_DELETE_WINDOW",False);
    Atom list[21];
    int count = atoi(argv[1]);
    if (count > 0 && count <= 21) {
        for (int i = 0; i < count; i++) list[i] = XInternAtom(d,"WM_TAKE_FOCUS",False);
        list[count - 1] = del;
        XSetWMProtocols(d, w, list, count);
    }
    if (count < 0)
        XChangeProperty(d,w,protocols,XA_CARDINAL,32,PropModeReplace,(unsigned char *)&del,1);
    XStoreName(d, w, "disposable");
    XMapWindow(d, w);
    XSync(d, False);
    puts("ready");
    fflush(stdout);
    char line[20];
    while (fgets(line, sizeof line, stdin)) {
        switch (line[0]) {
        case 't': XChangeProperty(d,w,tick,XA_STRING,8,PropModeReplace,(unsigned char *)"x",1); break;
        case 'r': XDeleteProperty(d, w, protocols); break;
        case 'a': XSetWMProtocols(d, w, &del, 1); break;
        case 'h': XIconifyWindow(d, w, screen); break;
        case 'w': XWithdrawWindow(d, w, screen); break;
        case 'm': XMapWindow(d, w); break;
        }
        XSync(d, False);
        unsigned long stamp = 0, now = 0;
        int closed = 0;
        while (XPending(d)) {
            XEvent e;
            XNextEvent(d,&e);
            if (e.type == PropertyNotify && e.xproperty.atom == tick) now = e.xproperty.time;
            if (e.type == ClientMessage && e.xclient.window == w &&
                e.xclient.message_type == protocols && e.xclient.format == 32 &&
                e.xclient.data.l[0] == del) {
                closed++;
                stamp = (unsigned int)e.xclient.data.l[1];
            }
        }
        XWindowAttributes attr;
        XGetWindowAttributes(d,w,&attr);
        printf("%d %d %lu %lu\n",attr.map_state,closed,stamp,now);
        fflush(stdout);
    }
    return 0;
}
"""


def exercise(manager, mode):
    chord = mode in ("hide-chord", "delete-chord")
    with fixture["private_display"](Path(os.environ["PLAN9"]), second=chord) as (s, env, cwd):
        src = cwd / "client.c"
        src.write_text(client)
        sp.run(["cc", "-I/usr/X11R6/include", str(src), "-L/usr/X11R6/lib", "-lX11",
                "-o", str(cwd / "probe")], check=True)
        s.xt.XTestGrabControl(s.display, 1)
        s.x.XSync(s.display, 0)
        count = {"late": 0, "long": 21, "last": 20, "type": -1}.get(mode, 2)
        app = sp.Popen(["./probe", str(count)], cwd=cwd, env=env,
                       stdin=sp.PIPE, stdout=sp.PIPE, stderr=sp.DEVNULL, text=True)
        rio = None

        def read():
            assert select.select([app.stdout], [], [], 4)[0], "X client timed out"
            return app.stdout.readline().strip()

        def request(command="?"):
            print(command, file=app.stdin, flush=True)
            line = read()
            return tuple(map(int, line.split())) if line else None

        try:
            assert read() == "ready"
            # Background shells can leave SIGINT ignored. Both managers
            # preserve that disposition, so launch the signal probes with
            # the foreground default in the child.
            def reset_signals():
                for sig in (signal.SIGINT, signal.SIGHUP, signal.SIGTERM):
                    signal.signal(sig, signal.SIG_DFL)

            rio = sp.Popen([manager], env=env, cwd=cwd, preexec_fn=reset_signals)
            time.sleep(.8)
            assert rio.poll() is None
            assert request()[0] == 2
            if mode in ("withdraw", "remap", "int", "hup"):
                def transition(op, visible):
                    request(op)
                    time.sleep(.3)
                    assert request()[0] == (2 if visible else 0), (mode, op)
                transition("h", False)
                if mode == "withdraw":
                    transition("w", False)
                elif mode == "remap":
                    transition("m", True)
                    transition("h", False)
                sig = {"int": signal.SIGINT, "hup": signal.SIGHUP}.get(mode, signal.SIGKILL)
                rio.send_signal(sig)
                rio.wait(timeout=4)
                time.sleep(.2)
                # A withdrawn window is out of the save set. A managed
                # iconic window must be visible when the manager dies.
                assert request()[0] == (0 if mode == "withdraw" else 2), mode
                return
            if mode in ("remove", "late"):
                request("r" if mode == "remove" else "a")
            s.move(900, 120)
            s.button(3, True)
            s.move(900, 184 if mode == "hide-chord" else 168)
            s.button(3, False)
            s.move(160, 220)
            if chord:
                x, d = s.x, s.display
                x.XRootWindow.restype = C.c_ulong
                second = C.c_ulong(x.XRootWindow(d, 1))

                def cross_screen():
                    x.XWarpPointer(d, 0, second, 0, 0, 0, 0, 360, 250)
                    x.XSync(d, 0)
                    root, child = C.c_ulong(), C.c_ulong()
                    pos = [C.c_int() for _ in range(4)]
                    buttons = C.c_uint()
                    return x.XQueryPointer(d, second, C.byref(root), C.byref(child),
                                           *(C.byref(v) for v in pos), C.byref(buttons))

                # Cancel the target with button 1. Exercise both release
                # orders and try to leave the original screen mid-chord.
                first, last = (3, 1) if mode == "hide-chord" else (1, 3)
                s.button(3, True)
                s.button(1, True)
                s.button(first, False)
                assert not cross_screen(), mode
                s.button(last, False)
                time.sleep(.25)
                assert cross_screen(), mode
                assert request()[:2] == (2, 0), mode
                return
            shift = s.x.XKeysymToKeycode(s.display, C.c_ulong(0xffe1))

            def set_shift(down):
                s.xt.XTestFakeKeyEvent(s.display, shift, int(down), C.c_ulong(10))
                s.x.XSync(s.display, 0)

            # selectwin uses the modifiers at release, including changes
            # while the right button is down over the chosen window.
            if mode == "unshift":
                set_shift(True)
            s.button(3, True)
            if mode in ("shift", "unshift"):
                set_shift(mode == "shift")
            # Bracket the release with timestamps from this X server.
            before = request("t")[3]
            s.button(3, False)
            if mode == "shift":
                set_shift(False)
            time.sleep(.25)
            reply = request("t")
            if mode in ("late", "long", "type", "shift"):
                assert reply is None, (mode, reply)
                assert app.wait(timeout=4) != 0
            else:
                assert reply is not None, mode
                mapped, closed, stamp, after = reply
                assert (mapped, closed) == (2, 1), (mode, reply)
                assert 0 < stamp and (stamp - before) % 2**32 <= (after - before) % 2**32, (mode, before, reply)
            assert rio.poll() is None
        finally:
            for proc in (rio, app):
                if proc is not None and proc.poll() is None:
                    proc.terminate()
                    proc.wait(timeout=5)


for mode in sys.argv[2:] or ["delete", "hide-chord", "delete-chord", "remove", "late", "last", "long", "type",
                            "shift", "unshift", "withdraw", "remap", "int", "hup"]:
    exercise(str(Path(sys.argv[1]).resolve()), mode)
    print(mode, "passed", flush=True)
