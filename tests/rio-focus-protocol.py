"""Observe focus protocol messages and WM_CHANGE_STATE on private Xvfb."""
from pathlib import Path
import os
import runpy
import select
import subprocess as sp
import sys
import time

fixture = runpy.run_path(str(Path(__file__).with_name("rio-reference.py")))
client = r"""
#include <X11/Xlib.h>
#include <X11/Xutil.h>
#include <stdio.h>

int main(void) {
    Display *d = XOpenDisplay(NULL);
    if (!d) return 1;
    Window root = DefaultRootWindow(d), w[4] = {0};
    long masks[] = {KeyPressMask, ExposureMask, ButtonPressMask};
    Atom protocols = XInternAtom(d,"WM_PROTOCOLS",False);
    Atom state = XInternAtom(d,"_NET_WM_STATE",False);
    Atom change = XInternAtom(d,"WM_CHANGE_STATE",False);
    Atom proto[] = {XInternAtom(d,"WM_TAKE_FOCUS",False),
                    XInternAtom(d,"_9WM_LOSE_FOCUS",False)};
    for (int i = 0; i < 3; i++) {
        w[i] = XCreateSimpleWindow(d,root,100+350*i,180,300,230,1,0,0xeeeeee);
        XStoreName(d,w[i],"client: title");
        XSelectInput(d,w[i],masks[i]);
        XSetWMProtocols(d,w[i],proto,2);
        XMapWindow(d,w[i]);
    }
    XSync(d,False);
    printf("0x%lx\n",w[1]);
    fflush(stdout);
    char line[20];
    while (fgets(line,sizeof line,stdin)) {
        if (line[0] == 'd' || line[0] == 't') {
            w[3] = XCreateSimpleWindow(d,root,145,90,280,150,1,0,0xeeeeee);
            XSelectInput(d,w[3],ExposureMask);
            if (line[0] == 't') {
                XClassHint klass = {"probe","HeldTerm"};
                XWMHints hints = {.flags=InputHint,.input=True};
                XSetClassHint(d,w[3],&klass);
                XSetWMHints(d,w[3],&hints);
            }
            XSetWMProtocols(d,w[3],proto,line[0] == 't' ? 1 : 2);
            XMapWindow(d,w[3]);
        }
        if (line[0] == 'u' || line[0] == 'i') {
            Window client = w[line[0] == 'u' ? 3 : 0];
            XWMHints hints = {.flags=InputHint,.input=False};
            XSetWMHints(d,client,&hints);
            XSetWMProtocols(d,client,proto+1,1);
        }
        if (line[0] == 'x') XDestroyWindow(d,w[3]);
        if (line[0] == 'h') XIconifyWindow(d,w[1],DefaultScreen(d));
        if (line[0] == 'm') XMapWindow(d,w[1]);
        if (line[0] == 'r') XDeleteProperty(d,w[1],protocols);
        if (line[0] == 'w') XWithdrawWindow(d,w[1],DefaultScreen(d));
        if (line[0] == 'n') XSetIconName(d,w[1],"new: icon");
        if (line[0] == 'a' || line[0] == '8' || line[0] == '1') {
            XEvent e = {0};
            e.xclient.type = ClientMessage;
            e.xclient.window = w[1];
            e.xclient.message_type = line[0] == 'a' ? XInternAtom(d,"_NET_ACTIVE_WINDOW",False) : change;
            e.xclient.format = line[0] == '8' ? 8 : 32;
            e.xclient.data.l[0] = line[0] == '8' ? IconicState : NormalState;
            XSendEvent(d,root,False,SubstructureRedirectMask|SubstructureNotifyMask,&e);
        }
        XSync(d,False);
        Window focus;
        int revert;
        XGetInputFocus(d,&focus,&revert);
        XWindowAttributes a;
        XGetWindowAttributes(d,w[1],&a);
        Atom type;
        int format, x, y;
        Window child;
        unsigned long n, after;
        unsigned char *data = NULL;
        XGetWindowProperty(d,w[1],state,0,2,False,state,&type,&format,&n,&after,&data);
        long wmstate = type == state && n == 2 && format == 32 ? *(long *)data : -1;
        if (data) XFree(data);
        XTranslateCoordinates(d,w[1],root,0,0,&x,&y,&child);
        printf("%c%d%ld/%d/%d",focus==w[0]?'A':focus==w[1]?'B':focus==w[2]?'C':w[3]&&focus==w[3]?'D':'-',a.map_state,wmstate,x,y);
        while (XPending(d)) {
            XEvent e;
            XNextEvent(d,&e);
            if (e.type != ClientMessage || e.xclient.message_type != protocols) continue;
            if (e.xclient.format != 32 ||
                (e.xclient.data.l[0] != proto[0] && e.xclient.data.l[0] != proto[1])) return 2;
            for (int i = 0; i < 4; i++)
                if (e.xclient.window == w[i])
                    printf(" %c%c:%u",'A'+i,e.xclient.data.l[0]==proto[0]?'+':'-',
                           (unsigned int)e.xclient.data.l[1]);
        }
        puts("");
        fflush(stdout);
    }
    return 0;
}
"""

with fixture["private_display"](Path(os.environ["PLAN9"])) as (s, env, cwd):
    src = cwd / "client.c"
    src.write_text(client)
    sp.run(["cc", "-I/usr/X11R6/include", str(src), "-L/usr/X11R6/lib", "-lX11",
            "-o", str(cwd / "probe")], check=True)
    s.xt.XTestGrabControl(s.display, 1)
    s.x.XSync(s.display, 0)
    app = sp.Popen(["./probe"], cwd=cwd, env=env, stdin=sp.PIPE, stdout=sp.PIPE, text=True)
    rio = None

    def read():
        assert select.select([app.stdout], [], [], 4)[0], "X client timed out"
        return app.stdout.readline().strip()

    def query(command="?"):
        print(command, file=app.stdin, flush=True)
        return read()

    def check(cmd, expected):
        # A remap can race the first round trip. Accumulate both sets of
        # messages and check the state after the manager handles the request.
        messages = []
        if cmd in "ABC":
            s.click(1, 150 + "ABC".index(cmd) * 350, 220)
        elif cmd in "45":
            s.click(int(cmd), 50, 110)
        elif cmd != "start":
            messages.extend(query(cmd).split()[1:])
            time.sleep(.3)
        state, *pending = query().split()
        messages.extend(pending)
        labels = [m.split(":")[0] for m in messages]
        stamps = [int(m.split(":")[1]) for m in messages]
        assert [state, *labels] == expected.split(), (cmd, state, messages, expected)
        assert all(stamps) and len(set(stamps)) <= 1, (cmd, stamps)

    try:
        window = read()
        log = cwd / "manager.log"
        with log.open("w") as f:
            rio = sp.Popen([str(Path(sys.argv[1]).resolve()), "-virtuals", "2", "-term", "true"], env=env, cwd=cwd, stderr=f)
        time.sleep(.8)
        # Each state records focus, B's map_state and rio state, then
        # B's client origin. Only A and B match sendcmessage's event mask.
        check("start", "-21/450/180 A- B-")
        # A is already managed. Clearing InputHint.input and removing
        # WM_TAKE_FOCUS must still leave both kinds of focus intact.
        check("i", "-21/450/180")
        check("A", "A21/450/180 A+")
        # New reads WM_PROTOCOLS before the sweep. Replacing take with
        # lose and clearing the input flag while it waits do not change
        # the focus messages or prevent X input focus on the terminal.
        s.click(3, 1000, 500)
        check("t", "A21/450/180")
        check("u", "A21/450/180")
        s.move(130, 450)
        s.button(3, True)
        s.move(530, 660)
        s.button(3, False)
        check("start", "D21/450/180 A- D+")
        check("A", "A21/450/180 A+")
        check("x", "A21/450/180")
        check("B", "B21/450/180 A- B+")
        check("B", "B21/450/180")
        check("C", "C21/450/180 B-")
        check("A", "A21/450/180 A+")
        check("B", "B21/450/180 A- B+")
        check("h", "A03/450/180 B- B- A+")
        check("m", "B21/450/180 A- B+")
        check("w", "A00/450/180 B- B- A+")
        check("m", "A21/449/179")
        check("w", "A00/450/180")
        check("m", "A21/449/179")
        check("1", "A21/449/179")
        check("8", "A21/449/179")
        check("w", "A00/450/180")
        check("r", "A00/450/180")
        check("m", "A21/449/179")
        check("B", "B21/449/179 A- B+")
        # A desktop switch makes B iconic but leaves it out of the
        # hidden menu. A plain MapRequest cannot move it to desktop 2.
        check("5", "-03/449/179 B-")
        check("n", "-03/449/179")
        check("m", "-03/449/179")
        check("4", "B21/449/179 B+")
        expected = f"rio: unhidec: not hidden: new({window})"
        assert expected in log.read_text().splitlines(), log.read_text()
        # Explicitly hiding B does let MapRequest move it to desktop 2.
        check("h", "-03/449/179 B-")
        check("5", "-03/449/179")
        check("m", "B21/449/179 B+")
        check("4", "-03/449/179 B-")
        check("5", "B21/449/179 B+")
        # B remaps immediately but keeps its desktop across withdrawal.
        check("w", "-00/450/180 B-")
        check("4", "-00/450/180")
        check("m", "-21/449/179")
        check("5", "-21/449/179")
        check("4", "-03/449/179")
        check("5", "-21/449/179")
        # Withdrawing a menu entry transfers it to the current desktop.
        check("B", "B21/449/179 B+")
        check("h", "-03/449/179 B-")
        check("4", "-03/449/179")
        check("w", "-00/450/180")
        check("5", "-00/450/180")
        check("m", "-21/449/179")
        check("4", "-21/449/179")
        check("5", "-03/449/179")
        if "--ewmh" in sys.argv:
            # The port also offers explicit activation for winwatch.
            check("a", "B21/449/179 B+")
            check("4", "-03/449/179 B-")
        else:
            check("4", "-21/449/179")
            # Reverting after a hide sends two losses. A desktop
            # switch between active clients sends just one.
            check("A", "A21/449/179 A+")
            check("B", "B21/449/179 A- B+")
            check("h", "A03/449/179 B- B- A+")
            check("5", "-03/449/179 A-")
            check("m", "B21/449/179 B+")
            check("4", "A03/449/179 B- A+")
            check("5", "B21/449/179 A- B+")
            check("4", "A03/449/179 B- A+")
            check("w", "A00/450/180")
            assert log.read_text().splitlines().count(expected) == 2, log.read_text()
            # B withdrew while desktop 1 was current. Switching back
            # restores B logically, without a take message on remap.
            check("5", "-00/450/180 A-")
            check("m", "-21/449/179")
            check("B", "-21/449/179")
            check("d", "D21/449/179 B- D+")
            check("x", "B21/449/179 B+")
            check("4", "A03/449/179 B- A+")
            # Remap B before switching this time. A reverts through
            # nofocus, which sends two losses. Destroying D must again
            # give B exactly one WM_TAKE_FOCUS.
            check("w", "A00/450/180")
            check("m", "A21/449/179")
            check("5", "B21/449/179 A- A- B+")
            check("d", "D21/449/179 B- D+")
            check("x", "B21/449/179 B+")
            check("4", "A03/449/179 B- A+")
            check("5", "B21/449/179 A- B+")
        for fmt, data in [(32, 1), (8, 3)]:
            expected = f"rio: WM_CHANGE_STATE: format {fmt} data {data} w {window}"
            assert expected in log.read_text().splitlines(), log.read_text()
        assert rio.poll() is None
        print("focus protocols, iconify, withdrawal and remap passed")
    finally:
        for proc in (rio, app):
            if proc is not None and proc.poll() is None:
                proc.terminate()
                proc.wait(timeout=5)
