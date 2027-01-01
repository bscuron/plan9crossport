"""Exercise ICCCM client hints on rio's private Xvfb display."""
import ctypes as C
import os
from pathlib import Path
import runpy
import subprocess as sp
import sys
import time

fixture = runpy.run_path(str(Path(__file__).with_name("rio-reference.py")))
client = r"""
#include <X11/Xlib.h>
#include <X11/Xutil.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
int main(int argc, char **argv) {
    Display *d = XOpenDisplay(NULL);
    if (!d) return 1;
    int x = atoi(argv[2]), y = atoi(argv[3]);
    Window w = XCreateSimpleWindow(d, DefaultRootWindow(d), x, y, 240, 150, 1, 0, 0xeeeeee);
    XStoreName(d, w, argv[1]);
    XClassHint class = {.res_name = "probe", .res_class = argv[1]};
    char long_name[451];
    if (!strcmp(argv[1], "hidden-window")) {
        memset(long_name, ' ', 430);
        memset(long_name+430, 'W', 20);
        long_name[450] = 0;
        class.res_name = long_name;
    }
    XSetClassHint(d, w, &class);
    XSizeHints sz = {.flags=PSize, .width=240, .height=150, .x=x, .y=y};
    if (!strcmp(argv[1], "position") || !strcmp(argv[1], "PlacedTerm")) sz.flags |= USPosition;
    if (!strcmp(argv[1], "icon") || !strcmp(argv[1], "IconTerm") || !strcmp(argv[1], "HiddenTerm")) {
        if (!strcmp(argv[1], "IconTerm")) sz.flags |= PPosition;
        XWMHints wm = {.flags=StateHint, .initial_state=IconicState};
        XSetWMHints(d, w, &wm);
    }
    if (argc > 4) XSetTransientForHint(d, w, strtoul(argv[4], NULL, 0));
    if (!strcmp(argv[1], "DialogTerm")) {
        Window owner = XCreateSimpleWindow(d, DefaultRootWindow(d), 700, 100, 200, 160, 1, 0, 0);
        XSetTransientForHint(d, w, owner);
        sz.flags = PMinSize;
        sz.min_width = 100;
        sz.min_height = 50;
    }
    if (!strcmp(argv[1],"fullscreen")) {
        sz.flags |= PMinSize;
        sz.min_width=1280; sz.min_height=800;
    }
    if (!strcmp(argv[1],"undersized")) {
        sz.flags |= PMinSize;
        sz.min_width=260; sz.min_height=170;
    }
    if (!strcmp(argv[1],"aspect") || !strcmp(argv[1],"ChordTerm")) {
        sz.flags |= PAspect;
        sz.min_aspect.x = sz.max_aspect.x = 4;
        sz.min_aspect.y = sz.max_aspect.y = 3;
    }
    if (!strcmp(argv[1],"limited") || !strcmp(argv[1],"aspect") || !strcmp(argv[1],"ChordTerm")) {
        sz.flags |= PMinSize | PMaxSize | PResizeInc;
        sz.min_width=100; sz.min_height=60;
        sz.max_width=330; sz.max_height=240;
        sz.width_inc=20; sz.height_inc=15;
    }
    if (!strcmp(argv[1],"gravity") || !strcmp(argv[1],"GridTerm")) {
        sz.flags |= PBaseSize | PResizeInc | PWinGravity | PMinSize | PMaxSize;
        sz.base_width=74; sz.base_height=45;
        sz.min_width=120; sz.min_height=90;
        sz.max_width=399; sz.max_height=251;
        sz.width_inc=12; sz.height_inc=8;
        sz.win_gravity=SouthEastGravity;
    }
    if (!strcmp(argv[1], "prehold") || !strcmp(argv[1], "HeldTerm")) {
        long one = 1;
        XChangeProperty(d, w, XInternAtom(d, "_9WM_HOLD_MODE", False), 19,
                        32, PropModeReplace, (unsigned char *)&one, 1);
    }
    XSetWMNormalHints(d, w, &sz);
    XSelectInput(d, w, StructureNotifyMask | ButtonPressMask);
    XMapWindow(d, w);
    XFlush(d);
    printf("0x%lx\n", w);
    fflush(stdout);
    for (;;) {
        XEvent e;
        XNextEvent(d, &e);
        if (e.type == ConfigureNotify && e.xconfigure.send_event &&
            (!strcmp(argv[1], "fullscreen") || !strcmp(argv[1], "move") ||
             !strcmp(argv[1], "Term") || !strcmp(argv[1], "PlacedTerm") ||
             !strcmp(argv[1], "IconTerm"))) {
            XConfigureEvent *c = &e.xconfigure;
            FILE *out = fopen("config", "a");
            fprintf(out, "%d %d %d %d %d %d\n", c->x, c->y, c->width, c->height,
                    c->border_width, c->window == w && c->event == w && !c->above && !c->override_redirect);
            fclose(out);
        }
        if (e.type == ButtonPress && !strcmp(argv[1],"gravity")) {
            sz.base_width=101; sz.base_height=59;
            sz.width_inc=20; sz.height_inc=13;
            sz.max_width=315; sz.max_height=198;
            XSetWMNormalHints(d, w, &sz);
        }
    }
}
"""

def exercise(manager, kind=None):
    size = "160x96" if kind == "small" else "1280x800"
    if kind == "duplicates":
        size = "1280x2304"
    elif kind == "scroll":
        size = "320x160"
    with fixture["private_display"](Path(os.environ["PLAN9"]), second=kind in ("scroll", "multinew", "multigrab", "multipull", "multiclip", "multirestore", "multihover"), size=size) as (s, env, cwd):
        src = cwd / "hints.c"
        src.write_text(client)
        sp.run(["cc", "-I/usr/X11R6/include", str(src), "-L/usr/X11R6/lib", "-lX11",
                "-o", str(cwd / "probe")], check=True)
        s.xt.XTestGrabControl(s.display, 1)
        s.x.XSync(s.display, 0)
        procs = []

        def run(*args):
            proc = sp.Popen(args, cwd=cwd, env=env, stdout=sp.PIPE)
            procs.append(proc)
            return proc

        def focus():
            w = C.c_ulong()
            mode = C.c_int()
            s.x.XGetInputFocus(s.display, C.byref(w), C.byref(mode))
            return hex(w.value)

        def probe(name, x, y, *args, expected=None, active=None):
            proc = run("./probe", name, str(x), str(y), *args)
            w = proc.stdout.readline().decode().strip()
            time.sleep(.3)
            geom, visible = dimensions(w)
            assert geom == [*(expected or (x,y)), 240, 150], (name, geom)
            assert visible == (name != "icon"), name
            assert focus() == (active or w), (name, focus(), active or w)
            return w

        def dimensions(w):
            out = sp.check_output(["xwininfo", "-id", w], env=env, text=True)
            geom = [int(line.split()[-1]) for line in out.splitlines()
                    if "Absolute upper-left" in line or "Width:" in line or "Height:" in line]
            border = next(int(line.split()[-1]) for line in out.splitlines() if "Border width:" in line)
            # Original rio reparents clients. Zig uses a native X border.
            geom[:2] = [v + border for v in geom[:2]]
            return geom, "IsViewable" in out

        try:
            if kind in ("blit-focus", "frame-focus"):
                blit = kind == "blit-focus"
                rio = run(manager, *(["-nostalgia"] if blit else []))
                time.sleep(.65)
                a = probe("a", 200, 180)
                b = probe("b", 320, 220)
                def tab(reverse=False):
                    keys = [0xffe9] + ([0xffe1] if reverse else []) + [0xff09]
                    for down, codes in ((1, keys), (0, reversed(keys))):
                        for sym in codes:
                            code = s.x.XKeysymToKeycode(s.display, C.c_ulong(sym))
                            s.xt.XTestFakeKeyEvent(s.display, code, down, C.c_ulong(15))
                    s.x.XSync(s.display, 0)
                    time.sleep(.25)
                thickness = 3 if blit else 4
                def observe(tag, active):
                    shot = s.snapshot(tag)
                    assert focus() == active
                    left, right = ("55aaaa", "9eeeee") if active == a else ("9eeeee", "55aaaa")
                    assert shot.color(199 - thickness, 240) == "4d4d4d"
                    for i in range(thickness):
                        assert shot.color(199-i, 240) == left
                        assert shot.color(560+i, 240) == right
                    # The left edge of B is covered by A only after Alt-Tab.
                    assert shot.color(318, 240) == ("eeeeee" if active == a else right)
                observe("start", b)
                tab(True)
                observe("reverse", b)
                tab()
                observe("forward", a)
                # At the active client's origin the application gets input.
                s.drag(1, 200, 245, -50, 0)
                assert dimensions(a) == ([200, 180, 240, 150], True), dimensions(a)
                s.click(1, 500, 300)
                s.drag(1, 201, 245, -50, 0)
                assert dimensions(a) == ([200, 180, 240, 150], True), dimensions(a)
                # The inactive frame grab includes column and row zero.
                s.click(1, 500, 300)
                s.drag(1, 200, 245, -50, 0)
                edge = 150 + thickness
                assert dimensions(a) == ([edge, 180, 440-edge, 150], True), dimensions(a)
                assert focus() == a
                s.click(1, 500, 300)
                s.drag(1, 250, 180, 0, -30)
                assert dimensions(a) == ([edge, edge, 440-edge, 330-edge], True), dimensions(a)
                assert focus() == a
                return
            if kind == "grey":
                rio = run(manager, "-grey", "-term", "exec ./probe HeldTerm 0 0 >started")
                time.sleep(.7)
                atom = s.x.XInternAtom(s.display, b"_9WM_HOLD_MODE", 0)
                def hold(w, prop_type, *values):
                    data = (C.c_ulong * len(values))(*values)
                    s.x.XChangeProperty(s.display, int(w, 0), atom, prop_type, 32, 0, data, len(values))
                    s.x.XSync(s.display, 0)
                    time.sleep(.2)
                def borders(tag, left, right):
                    shot = s.snapshot(tag)
                    colors = shot.color(198, 140), shot.color(598, 140)
                    assert colors == (left, right), (tag, colors)
                    return shot
                a = probe("prehold", 200, 100)
                shot = borders("prehold", "55aaaa", "ffffff")
                for y in range(2):
                    for x in range(4):
                        assert shot.color(x, y) == ("000000" if x == 2*y else "ffffff")
                b = probe("ordinary", 600, 100)
                borders("ordinary", "9eeeee", "55aaaa")
                hold(a, 19, 1)
                borders("inactive", "9eeeee", "55aaaa")
                s.click(1, 255, 160)
                borders("active", "000099", "9eeeee")
                s.click(1, 655, 160)
                borders("held", "005dbb", "55aaaa")
                hold(a, 19, 0)
                borders("inactive-reset", "005dbb", "55aaaa")
                hold(b, 6, 1)
                borders("cardinal", "005dbb", "55aaaa")
                hold(b, 19, 1, 0)
                borders("array", "005dbb", "000099")
                s.move(842, 170)
                s.button(1, True)
                s.move(880, 170)
                shot = borders("outline", "005dbb", "dd0000")
                assert shot.color(878, 170) == "dd0000"
                s.move(844, 170)
                s.button(1, False)
                s.move(600, 350)
                s.button(3, True)
                shot = borders("grey-menu", "005dbb", "000099")
                assert shot.color(567, 342) == "88cc88"
                assert shot.color(572, 350) == "448844"
                assert shot.color(570, 366) == "e9ffe9"
                s.button(3, False)
                time.sleep(.6)
                s.drag(3, 100, 400, 340, 230)
                shot = borders("terminal", "005dbb", "005dbb")
                assert shot.color(102, 460) == "000099"
                s.click(1, 255, 160)
                borders("reactivate", "55aaaa", "005dbb")
                return
            if kind == "small":
                rio = run(manager, "-virtuals", "8")
                time.sleep(.7)
                def menu(button, x, y):
                    s.move(x, y)
                    s.button(button, True)
                    px, py, child, _ = s.pointer_state()
                    root = C.c_ulong()
                    geom = [C.c_int() for _ in range(6)]
                    assert child and s.x.XGetGeometry(s.display, C.c_ulong(child), C.byref(root),
                                                       *(C.byref(v) for v in geom))
                    result = (px, py, *(v.value for v in geom[:4]))
                    if result[-1] == 128:
                        # The opening warp clamps to y=0. The selected
                        # desktop is still offscreen until real motion.
                        def highlight():
                            s.x.XGetImage.restype = C.c_void_p
                            image = C.c_void_p(s.x.XGetImage(s.display, root, 114, 0, 1, 96, C.c_ulong(-1), 2))
                            assert image
                            try:
                                return [i for i in range(96) if s.x.XGetPixel(image, 0, i) == 0x448844]
                            finally:
                                s.x.XDestroyImage(image)
                        assert highlight() == []
                        s.move(px, 3)
                        assert highlight() == list(range(2, 18))
                    s.move(159 if x < 80 else 0, 95)
                    s.button(button, False)
                    return result
                # Compare the warped pointer and the menu content rectangle.
                assert menu(3, 0, 0) == (33, 8, 0, 0, 67, 80)
                assert menu(3, 159, 95) == (126, 24, 93, 16, 67, 80)
                assert menu(2, 159, 95) == (135, 0, 111, -32, 49, 128)
                for key in (0xffe1, 0xffe3):
                    code = s.x.XKeysymToKeycode(s.display, C.c_ulong(key))
                    s.xt.XTestFakeKeyEvent(s.display, code, 1, C.c_ulong(10))
                assert menu(2, 60, 40) == (0, 40, -483, 32, 643, 16)
                return
            if kind in ("multinew", "multigrab", "multipull", "multiclip", "multirestore", "multihover"):
                s.x.XRootWindow.restype = C.c_ulong
                roots = [s.x.XRootWindow(s.display, i) for i in range(2)]
                command = ('echo "$DISPLAY" >where; read kind dest <next; '
                           'if test -n "$dest"; then export DISPLAY="$dest"; fi; '
                           'exec ./probe "$kind" 0 0 >started')
                if kind in ("multipull", "multiclip"):
                    s.x.XSetWindowBackground(s.display, roots[1], 0x335566)
                    s.x.XClearWindow(s.display, roots[1])
                    s.x.XSync(s.display, 0)
                rio = run(manager, "-term", command)
                time.sleep(.8)
                def warp(screen, x, y):
                    s.x.XWarpPointer(s.display, 0, C.c_ulong(roots[screen]), 0, 0, 0, 0, x, y)
                    s.x.XSync(s.display, 0)
                    time.sleep(.15)
                def launch(screen, name, redirect=False):
                    dest = env["DISPLAY"] + ".0" if redirect else ""
                    (cwd/"next").write_text(f"{name} {dest}\n")
                    started = cwd/"started"
                    started.unlink(missing_ok=True)
                    warp(screen, 100, 420)
                    s.button(3, True)
                    s.button(3, False)
                    for _ in range(30):
                        if started.is_file() and started.stat().st_size:
                            break
                        time.sleep(.1)
                    w = started.read_text().strip()
                    time.sleep(.3)
                    assert (cwd/"where").read_text().strip() == f"{env['DISPLAY']}.{screen}"
                    return w
                if kind == "multihover":
                    x, d = s.x, s.display
                    a = launch(0, "App")
                    b = launch(1, "App")
                    cursor = x.XCreateFontCursor(d, 34)
                    for w in (a, b):
                        x.XDefineCursor(d, int(w, 0), cursor)
                    x.XSync(d, 0)
                    warp(0, 1279, 799)
                    arrow = s.pointer("desktop")
                    s.button(3, True)

                    def inspect(tag, first=None):
                        shot = s.snapshot(tag)
                        rows = [y for y in range(720, 800) if shot.color(1216, y) == "448844"]
                        expected = [] if first is None else list(range(first, min(first + 16, 800)))
                        assert rows == expected, (tag, rows)
                        assert s.pointer("inactive") == arrow, tag

                    # The menu fits its last row against the screen edge.
                    # Traveling to another screen selects the first row.
                    inspect("open", 722)
                    warp(0, 1240, 758)
                    inspect("move", 754)
                    warp(0, 120, 90)
                    inspect("client")
                    warp(0, 1240, 758)
                    warp(1, 120, 90)
                    inspect("cross", 722)
                    warp(0, 1240, 790)
                    inspect("return", 786)
                    warp(0, 120, 90)
                    s.button(3, False)

                    # An inactive client's own crosshair must return when
                    # the menu closes, including when opened over that client.
                    client_cursor = s.pointer("inactive")
                    assert client_cursor != arrow
                    s.button(3, True)
                    assert s.pointer("inactive") == arrow
                    warp(0, 205, 90)
                    s.button(3, False)
                    assert s.pointer("inactive") == client_cursor
                    return
                if kind == "multirestore":
                    a = launch(1, "icon")
                    b = launch(0, "icon")
                    c = launch(1, "icon")
                    x, d = s.x, s.display

                    def restore(screen, client, width, height, first=False):
                        warp(screen, 420, 300)
                        s.button(3, True)
                        if first:
                            warp(screen, 420, 396)
                        root, child = C.c_ulong(), C.c_ulong()
                        pos = [C.c_int() for _ in range(4)]
                        buttons = C.c_uint()
                        assert x.XQueryPointer(d, roots[screen], C.byref(root), C.byref(child),
                                                *(C.byref(v) for v in pos), C.byref(buttons))
                        geom = [C.c_int() for _ in range(6)]
                        assert x.XGetGeometry(d, child, C.byref(root), *(C.byref(v) for v in geom))
                        # The pointer starts on New, then on row 6 even
                        # after the next menu opens on a different screen.
                        top = 292 if first else 196
                        assert [v.value for v in geom[1:4]] == [top, width, height]
                        s.button(3, False)
                        time.sleep(.3)
                        assert focus() == client and dimensions(client)[1]

                    # Initially C,B,A. Hiding B again makes it B,C,A.
                    restore(0, b, 67, 128, first=True)
                    x.XIconifyWindow(d, int(b, 0), 0)
                    x.XSync(d, 0)
                    time.sleep(.3)
                    assert not dimensions(b)[1]
                    x.XSetIconName(d, int(c, 0), b"changed-title:ignored")
                    x.XSync(d, 0)
                    time.sleep(.3)
                    restore(1, c, 121, 128)
                    restore(0, a, 67, 112)
                    assert not dimensions(b)[1]
                    return
                a = launch(1, "move" if kind == "multiclip" else "App")
                if kind == "multigrab":
                    b = launch(1, "App")
                    term = launch(1, "Term")

                    def cross(tag, confined=True):
                        warp(0, 400, 180)
                        root, child = C.c_ulong(), C.c_ulong()
                        pos = [C.c_int() for _ in range(4)]
                        buttons = C.c_uint()
                        same = s.x.XQueryPointer(s.display, roots[1], C.byref(root), C.byref(child),
                                                 *(C.byref(v) for v in pos), C.byref(buttons))
                        assert bool(same) == confined, tag

                    cross("new")
                    warp(1, 315, 265)
                    s.button(3, True)
                    cross("sweep")
                    warp(1, 580, 425)
                    s.button(3, False)
                    assert dimensions(term) == ([319, 269, 257, 152], True), dimensions(term)

                    def pick(first):
                        warp(1, 690, 210)
                        s.button(3, True)
                        if first:
                            warp(1, 690, 226)
                        s.button(3, False)
                        warp(1, 12, 95)
                        s.button(3, True)

                    # Press on A's exposed strip and release on B. The
                    # canceled pick must let the pointer leave screen 1.
                    pick(True)
                    warp(1, 90, 95)
                    s.button(3, False)
                    cross("other", confined=False)
                    assert dimensions(a) == ([4, 4, 240, 150], True), dimensions(a)

                    # A valid pick stays confined into the next sweep.
                    pick(False)
                    cross("pick")
                    warp(1, 12, 95)
                    s.button(3, False)
                    cross("reshape")
                    warp(1, 330, 100)
                    s.button(3, True)
                    cross("during")
                    warp(1, 600, 210)
                    s.button(3, False)
                    assert dimensions(a) == ([334, 104, 262, 102], True), dimensions(a)
                    assert dimensions(b) == ([24, 24, 240, 150], True), dimensions(b)
                    warp(1, 598, 208)
                    s.button(1, True)
                    cross("border")
                    warp(1, 650, 220)
                    s.button(1, False)
                    assert dimensions(a) == ([334, 104, 312, 112], True), dimensions(a)
                    cross("released", confined=False)
                    return
                b = launch(0, "App")
                if kind in ("multipull", "multiclip"):
                    x, d = s.x, s.display
                    atom = x.XInternAtom(d, b"_9WM_HOLD_MODE", 0)

                    def color(screen, px, py):
                        x.XGetImage.restype = C.c_void_p
                        image = C.c_void_p(x.XGetImage(d, roots[screen], px, py, 1, 1, C.c_ulong(-1), 2))
                        assert image
                        value = x.XGetPixel(image, 0, 0)
                        x.XDestroyImage(image)
                        return value

                    if kind == "multiclip":
                        x.XMoveResizeWindow(d, int(a, 0), 200, 100, 800, 600)
                        x.XSync(d, 0)
                        time.sleep(.3)
                        assert dimensions(a) == ([200, 100, 800, 600], True)
                        def edge(px, py, left, top, start):
                            warp(1, px, py)
                            xs = [i for i in range(-5, 5) if color(1, left+i, 300) == 0xdd0000]
                            ys = [i for i in range(-5, 5) if color(1, 450, top+i) == 0xdd0000]
                            assert xs == ys == list(range(start, start+4)), (xs, ys)
                            assert color(0, left, 300) != 0xdd0000
                        warp(1, 90, 340)
                        s.button(3, True)
                        warp(1, 90, 372)
                        s.button(3, False)
                        warp(1, 360, 250)
                        s.button(3, True)
                        # The frame is borderless but the outline still
                        # extends four pixels outside the client.
                        edge(360, 250, 200, 100, -4)
                        edge(175, 170, 15, 20, -4)
                        edge(120, 100, 760, 550, 0)
                        s.button(3, False)
                        time.sleep(.3)
                        assert dimensions(a) == ([-44, -54, 800, 600], True), dimensions(a)
                        assert color(1, 760, 300) == 0x335566
                        # A second Move starts at the logical origin,
                        # so the offset does not accumulate.
                        warp(1, 780, 340)
                        s.button(3, True)
                        s.button(3, False)
                        warp(1, 120, 100)
                        s.button(3, True)
                        edge(360, 250, 200, 100, -4)
                        s.button(3, False)
                        time.sleep(.3)
                        assert dimensions(a) == ([196, 96, 800, 600], True), dimensions(a)
                        assert (cwd / "config").read_text().splitlines() == [
                            "-40 -50 800 600 0 1", "200 100 800 600 0 1"]
                        return
                    assert color(0, 22, 80) == 0x55aaaa
                    assert color(1, 246, 80) == 0x9eeeee
                    assert color(1, 358, 80) == 0x335566
                    for first, last, hold in ((1, 2, 1), (2, 1, 0)):
                        warp(1, 246, 80)
                        s.button(1, True)
                        warp(1, 360, 90)
                        assert color(1, 358, 80) == 0xdd0000
                        s.button(2, True)
                        s.button(first, False)
                        # Canceling erases the outline immediately, but
                        # hold changes on screen 0 wait for the last release.
                        x.XChangeProperty(d, int(b, 0), atom, 19, 32, 0, C.byref(C.c_ulong(hold)), 1)
                        x.XSync(d, 0)
                        time.sleep(.3)
                        assert color(1, 358, 80) == 0x335566
                        assert color(0, 22, 80) == (0x55aaaa if hold else 0x000099)
                        s.button(last, False)
                        time.sleep(.3)
                        assert color(0, 22, 80) == (0x000099 if hold else 0x55aaaa)
                        assert dimensions(a) == ([4, 4, 240, 150], True)
                        assert focus() == b
                    return
                c = launch(1, "App")
                for w, pos in [(a, 4), (b, 24), (c, 44)]:
                    assert dimensions(w) == ([pos, pos, 240, 150], True), dimensions(w)

                def sweep(screen, w):
                    assert not dimensions(w)[1], dimensions(w)
                    warp(screen, 125, 160)
                    s.button(3, True)
                    warp(screen, 580, 425)
                    s.button(3, False)
                    assert dimensions(w) == ([129, 164, 447, 257], True), dimensions(w)

                # Only screen 1 is 800×600, so only screen 0 retains
                # a left border for the following pull.
                for screen, w in [(1, a), (0, b)]:
                    s.x.XMoveResizeWindow(s.display, int(w, 0), 350, 100, 800, 600)
                    s.x.XSync(s.display, 0)
                    time.sleep(.3)
                    warp(screen, 348, 250)
                    s.button(1, True)
                    warp(screen, 300, 250)
                    s.button(1, False)
                    expected = [350, 100, 800, 600] if screen else [304, 100, 846, 600]
                    assert dimensions(w) == (expected, True), dimensions(w)
                d = launch(1, "Term")
                sweep(1, d)
                # The command overrides the inherited screen on this launch.
                e = launch(1, "Term", redirect=True)
                sweep(0, e)
                return
            if kind in ("App", "Term", "PlacedTerm", "IconTerm", "HiddenTerm", "DialogTerm", "LineTerm", "TinyTerm", "GridTerm", "ChordTerm", "AbortTerm"):
                rio = run(manager, "-term", f"exec ./probe {kind} 245 150 >started")
                time.sleep(.8)
                s.click(3, 600, 250)
                started = cwd / "started"
                for _ in range(30):
                    if started.is_file() and started.stat().st_size:
                        break
                    time.sleep(.1)
                w = started.read_text().strip()
                time.sleep(.3)
                if kind == "DialogTerm":
                    # The transient starts resizable. Add PSize and change
                    # the resize grid after rio begins waiting for New.
                    assert not dimensions(w)[1]
                    hints = (C.c_ulong * 18)(8 | 16 | 32 | 64, 0, 0, 0, 0, 155, 96, 350, 190, 25, 10)
                    s.x.XChangeProperty(s.display, int(w, 0), 40, 41, 32, 0, hints, 18)
                    s.x.XSync(s.display, 0)
                if kind in ("Term", "HiddenTerm"):
                    # manage reads initial_state once, before waiting for
                    # the New sweep. Changes cannot reverse that decision.
                    assert not dimensions(w)[1]
                    if kind == "Term":
                        hints = (C.c_ulong * 9)(2, 0, 3)
                        s.x.XChangeProperty(s.display, int(w, 0), 35, 35, 32, 0, hints, 9)
                    else:
                        s.x.XDeleteProperty(s.display, int(w, 0), 35)
                        # The instance used as a fallback label comes
                        # from before the New sweep, even when changed
                        # during placement and again while hidden.
                        klass = b"changed-during-placement\0HiddenTerm\0"
                        s.x.XChangeProperty(s.display, int(w, 0), 67, 31, 8, 0, klass, len(klass))
                    s.x.XSync(s.display, 0)
                if kind in ("ChordTerm", "AbortTerm"):
                    s.move(250, 150)
                    if kind == "ChordTerm":
                        s.button(3, True)
                        s.move(563, 265)
                        time.sleep(.3)
                    s.button(1, True)
                    s.move(705, 480)
                    if kind == "ChordTerm":
                        s.button(3, False)
                    s.button(1, False)
                    time.sleep(.4)
                    if kind == "ChordTerm":
                        assert dimensions(w) == ([254, 154, 300, 105], True), dimensions(w)
                    else:
                        assert sp.run(["xwininfo", "-id", w], env=env, capture_output=True).returncode
                elif kind == "LineTerm":
                    s.move(550, 400)
                    s.button(3, True)
                    # Cross each axis in both directions, measuring the
                    # red outline halfway along its long side.
                    steps = ((0, 190), (1, 190), (-2, 190), (3, 190),
                             (190, 0), (190, -1), (190, 2), (190, -3))
                    for i, (dx, dy) in enumerate(steps):
                        s.move(550 + dx, 400 + dy)
                        time.sleep(.2)
                        shot = s.snapshot(f"line-{i}")
                        xs = [x for x in range(540, 560) if shot.color(x, 500) == "dd0000"]
                        ys = [y for y in range(390, 410) if shot.color(650, y) == "dd0000"]
                        assert xs == (list(range(549, 554)) if dx == 3 else []), (dx, dy, xs)
                        assert ys == (list(range(396, 401)) if dy == -3 else []), (dx, dy, ys)
                    s.move(240, 210)
                    time.sleep(.2)
                    fixture["check_outline"](s.snapshot("reverse"), 240, 210, 310, 190)
                    s.button(3, False)
                    time.sleep(.4)
                    assert dimensions(w) == ([244, 214, 302, 182], True), dimensions(w)
                elif kind == "IconTerm":
                    assert dimensions(w) == ([245, 150, 240, 150], False), dimensions(w)
                    assert (cwd / "config").read_text().splitlines() == ["245 150 240 150 1 1"]
                elif kind == "PlacedTerm":
                    assert dimensions(w) == ([245, 150, 240, 150], True)
                    assert (cwd / "config").read_text().splitlines() == ["245 150 240 150 1 1"]
                    # A positioned terminal also rejects a 59x25 corner pull.
                    s.drag(1, 487, 302, -179, -123)
                    assert dimensions(w) == ([245, 150, 240, 150], True), dimensions(w)
                    s.drag(1, 487, 302, -138, -98)
                    assert dimensions(w) == ([245, 150, 100, 50], True), dimensions(w)
                    # Remapping preserves the terminal minimum without
                    # repeating the initial synthetic ConfigureNotify.
                    s.x.XWithdrawWindow(s.display, int(w, 0), 0)
                    s.x.XSync(s.display, 0)
                    time.sleep(.3)
                    # A new iconic hint on a withdrawn client is not
                    # an initial state request on the next remap.
                    hints = (C.c_ulong * 9)(2, 0, 3)
                    s.x.XChangeProperty(s.display, int(w, 0), 35, 35, 32, 0, hints, 9)
                    s.x.XMapWindow(s.display, int(w, 0))
                    s.x.XSync(s.display, 0)
                    time.sleep(.3)
                    assert dimensions(w) == ([244, 149, 100, 50], True), dimensions(w)
                    s.drag(1, 346, 201, -30, -15)
                    assert dimensions(w) == ([244, 149, 100, 50], True), dimensions(w)
                    assert (cwd / "config").read_text().splitlines() == ["245 150 240 150 1 1"]
                elif kind == "App":
                    assert dimensions(w) == ([245, 150, 240, 150], True)
                else:
                    assert not dimensions(w)[1]
                    s.drag(3, 100, 200, 415 if kind != "TinyTerm" else 70, 275)
                    time.sleep(.5)
                    if kind == "GridTerm":
                        assert dimensions(w) == ([104, 204, 398, 251], True), dimensions(w)
                        (x, y, width, height), _ = dimensions(w)
                        s.drag(1, x+width+2, y+height+2, -360, -218)
                        assert dimensions(w) == ([104, 204, 398, 251], True), dimensions(w)
                    elif kind == "DialogTerm":
                        assert dimensions(w) == ([104, 204, 407, 267], True), dimensions(w)
                        assert focus() == w, (focus(), w)
                        s.drag(1, 513, 473, -188, -140)
                        assert dimensions(w) == ([104, 204, 200, 120], True), dimensions(w)
                        s.drag(1, 306, 326, 250, 160)
                        assert dimensions(w) == ([104, 204, 350, 190], True), dimensions(w)
                    elif kind == "HiddenTerm":
                        assert dimensions(w) == ([104, 204, 407, 267], False), dimensions(w)
                        s.x.XDeleteProperty(s.display, int(w, 0), 39)
                        klass = b"changed-while-hidden\0HiddenTerm\0"
                        s.x.XChangeProperty(s.display, int(w, 0), 67, 31, 8, 0, klass, len(klass))
                        s.x.XSync(s.display, 0)
                        time.sleep(.2)
                        s.move(640, 380)
                        s.button(3, True)
                        popup = s.pointer_state()[2]
                        root = C.c_ulong()
                        geom = [C.c_int() for _ in range(6)]
                        assert popup and s.x.XGetGeometry(s.display, C.c_ulong(popup), C.byref(root),
                                                           *(C.byref(v) for v in geom))
                        assert geom[2].value == 67, geom[2].value
                        s.move(640, 460)
                        s.button(3, False)
                        assert dimensions(w)[1] and focus() == w
                    elif kind == "Term":
                        assert dimensions(w) == ([104, 204, 407, 267], True), dimensions(w)
                        assert (cwd / "config").read_text().splitlines() == ["104 204 407 267 1 1"]
                        # Updating WM_HINTS on a mapped client is also ignored.
                        s.x.XChangeProperty(s.display, int(w, 0), 35, 35, 32, 0, hints, 9)
                        s.x.XSync(s.display, 0)
                        time.sleep(.2)
                        assert dimensions(w)[1]
                    else:
                        assert sp.run(["xwininfo", "-id", w], env=env, capture_output=True).returncode
                return
            if kind == "nostalgia":
                rio = run(manager, "-nostalgia", "-debug", "-virtuals", "-1")
                time.sleep(.7)
                assert rio.poll() is None
                s.move(640, 380)
                assert s.pointer("box")[:2] == (1, 1)
                assert len((s.output / "cursor-box.txt").read_text().splitlines()) == 149
                probe("a", 0, 0, expected=(3, 3))
                s.button(2, True)
                shot = s.snapshot("desktops")
                assert [y for y in range(800) if shot.color(640, y) == "88cc88"] == [372, 373, 438, 439]
                s.move(800, 380)
                s.button(2, False)
                return
            options = ["-nostalgia"] if kind == "blit-border-menu" else []
            rio = run(manager, "-virtuals", "2", *options)
            time.sleep(.6)
            assert rio.poll() is None
            if kind in ("duplicates", "scroll"):
                x, d = s.x, s.display
                root = C.c_ulong(x.XDefaultRootWindow(d))
                hints = (C.c_ulong * 9)(2, 0, 3)  # StateHint, IconicState
                # All titles display identically after truncation at the colon.
                ids = []
                for i in range(128):
                    w = x.XCreateSimpleWindow(d, root, 80, 80, 200, 100, 1, 0, 0)
                    ids.append(hex(w))
                    x.XChangeProperty(d, w, 35, 35, 32, 0, hints, len(hints))
                    x.XSetIconName(d, w, f"duplicate-title:{i}".encode())
                    x.XMapWindow(d, w)
                # Wait for the last MapRequest before opening the full menu.
                marker = x.XCreateSimpleWindow(d, root, 80, 80, 200, 100, 1, 0, 0)
                x.XMapWindow(d, marker)
                x.XSync(d, 0)
                for _ in range(100):
                    if focus() == hex(marker):
                        break
                    time.sleep(.1)
                assert focus() == hex(marker)
                if kind == "scroll":
                    s.move(150, 40)
                    s.button(3, True)
                    assert s.pointer_state()[:2] == (150, 0)
                    # Wheel clicks with button 3 held do not scroll the
                    # oversized menu or change the selected desktop.
                    s.move(150, 80)
                    for button in (5, 5, 4):
                        s.button(button, True)
                        s.button(button, False)
                    popup = s.pointer_state()[2]
                    geom = [C.c_int() for _ in range(6)]
                    assert popup and x.XGetGeometry(d, popup, C.byref(root), *(C.byref(v) for v in geom))
                    assert [v.value for v in geom[:4]] == [81, -1968, 139, 2128]
                    s.button(3, False)
                    time.sleep(.3)
                    assert focus() == ids[5] and dimensions(ids[5])[1]
                    assert dimensions(hex(marker))[1]
                    s.move(150, 40)
                    s.button(3, True)
                    assert s.pointer_state()[:2] == (150, 88)
                    # Cross to the second screen before canceling with
                    # button 5. The next menu remembers its first row.
                    second = x.XRootWindow(d, 1)
                    x.XWarpPointer(d, 0, second, 0, 0, 0, 0, 150, 120)
                    x.XSync(d, 0)
                    time.sleep(.2)
                    s.button(5, True)
                    s.button(3, False)
                    s.button(5, False)
                    x.XWarpPointer(d, 0, root, 0, 0, 0, 0, 150, 40)
                    x.XSync(d, 0)
                    time.sleep(.2)
                    s.button(3, True)
                    assert s.pointer_state()[:2] == (150, 0)
                    s.move(10, 15)
                    s.button(3, False)
                    return
                s.move(640, 100)
                s.button(3, True)
                popup = s.pointer_state()[2]
                geom = [C.c_int() for _ in range(6)]
                assert popup and x.XGetGeometry(d, popup, C.byref(root), *(C.byref(v) for v in geom))
                # Five operations precede all 128 entries, newest first.
                assert (geom[2].value, geom[3].value) == (139, 133 * 16)
                s.move(640, 100 + 132 * 16)
                s.button(3, False)
                time.sleep(.25)
                assert focus() == ids[0] and dimensions(ids[0])[1]
                assert not dimensions(ids[1])[1]
                # The remembered row clamps to the new last entry.
                s.click(3, 640, 100 + 132 * 16)
                time.sleep(.25)
                assert focus() == ids[1] and dimensions(ids[1])[1]
                return
            if kind in ("renames", "menu-rename"):
                w = int(probe("hidden-window", 250, 300), 0)
                s.drag(3, 640, 380, 0, 64)
                s.click(3, 350, 350)
                assert not dimensions(hex(w))[1]
                if kind == "menu-rename":
                    s.move(640, 380)
                    s.button(3, True)
                    s.move(640, 396)
                    popup = s.pointer_state()[2]
                    before = s.snapshot("before")
                    title = b"new name during grab"
                    s.x.XChangeProperty(s.display, w, 39, 31, 8, 0, title, len(title))
                    s.x.XClearArea(s.display, popup, 0, 0, 0, 0, 1)
                    s.x.XSync(s.display, 0)
                    time.sleep(.3)
                    during = s.snapshot("during")
                    # Expose must repaint the old title and highlight. The
                    # rename is still queued while menuhit owns the grab.
                    assert before.color(583, 396) == "448844"
                    assert before.data == during.data
                    s.button(1, True)
                    s.button(3, False)
                    s.button(1, False)
                    time.sleep(.3)
                    assert not dimensions(hex(w))[1]
                    s.button(3, True)
                    popup = s.pointer_state()[2]
                    root = C.c_ulong()
                    geom = [C.c_int() for _ in range(6)]
                    assert popup and s.x.XGetGeometry(s.display, C.c_ulong(popup), C.byref(root),
                                                       *(C.byref(v) for v in geom))
                    assert (geom[2].value, geom[1].value) == (184, 308)
                    s.button(3, False)
                    time.sleep(.3)
                    assert dimensions(hex(w)) == ([250, 300, 240, 150], True)
                    return
                def label(prop, data, width, atom=31):
                    if data is None:
                        s.x.XDeleteProperty(s.display, w, prop)
                    else:
                        s.x.XChangeProperty(s.display, w, prop, atom, 8, 0, data, len(data))
                    s.x.XSync(s.display, 0)
                    time.sleep(.12)
                    s.move(640, 380)
                    s.button(3, True)
                    child = s.pointer_state()[2]
                    root = C.c_ulong()
                    geom = [C.c_int() for _ in range(6)]
                    assert child and s.x.XGetGeometry(s.display, C.c_ulong(child), C.byref(root),
                                                      *(C.byref(v) for v in geom))
                    assert geom[2].value == width, (prop, atom, geom[2].value, width)
                    if (data and data.startswith(b" ")) or width == 4054:
                        shot = s.snapshot("tail")
                        # Only the tail after the leading spaces has ink.
                        assert any(shot.color(x, y) == "000000" for y in range(390, 406)
                                   for x in range(1100, 1279))
                    s.move(1000, 500)
                    s.button(3, False)

                label(39, b"t"*12 + b": ignored", 112)
                label(37, b"i"*19, 175)
                label(39, b"r"*16, 175)
                label(37, b":blank", 67)
                label(37, b"", 148)
                label(37, b"ignored-type", 148, s.x.XInternAtom(s.display, b"UTF8_STRING", 0))
                label(37, None, 148)
                label(39, b" "*255 + b"W"*20, 2479)
                label(39, b"n"*450, 3604)
                # The original 450-byte WM_CLASS instance is longer
                # than the title limit, including after a class change.
                label(39, None, 4054)
                label(67, b"changed-instance\0changed-class\0", 4054)
                return
            if kind == "labels":
                probe("a"*50, 250, 300)
                s.move(640, 380)

                def check_size(tag, width, height):
                    shot = s.snapshot(tag)
                    xs = [x for x in range(1280) if shot.color(x, 380) == "88cc88"]
                    ys = [y for y in range(800) if shot.color(640, y) == "88cc88"]
                    assert xs[-1]-xs[0]+1 == width and ys[-1]-ys[0]+1 == height, (xs, ys)

                codes = [s.x.XKeysymToKeycode(s.display, C.c_ulong(code))
                         for code in (0xffe1, 0xffe3)]
                for code in codes:
                    s.xt.XTestFakeKeyEvent(s.display, code, 1, C.c_ulong(10))
                s.button(2, True)
                check_size("version", 647, 20)
                s.button(2, False)
                for code in codes:
                    s.xt.XTestFakeKeyEvent(s.display, code, 0, C.c_ulong(10))
                s.move(640, 380)
                s.button(3, True)
                s.move(640, 444)
                s.button(3, False)
                s.click(3, 350, 350)
                s.move(640, 380)
                s.button(3, True)
                check_size("long-label", 458, 100)
                s.move(1000, 500)
                s.button(3, False)
                return
            if kind in ("menu-unmap", "menu-destroy"):
                a = int(probe("source", 220, 170), 0)
                b = probe("other", 630, 170)
                x, d = s.x, s.display
                # B would receive the release if A's grab disappeared.
                x.XSelectInput(d, int(b, 0), 8)  # ButtonReleaseMask
                x.XSync(d, 0)
                s.move(320, 210)
                s.button(3, True)
                popup = s.pointer_state()[2]
                if kind == "menu-unmap":
                    x.XUnmapWindow(d, a)
                else:
                    x.XDestroyWindow(d, a)
                x.XSync(d, 0)
                time.sleep(.3)
                assert popup and s.pointer_state()[2] == popup
                s.move(700, 230)
                s.button(3, False)
                s.move(320, 210)
                time.sleep(.25)
                assert not s.pointer_state()[2] and focus() == b
                # The canceled menu must also release deferred maps.
                probe("later", 300, 390)
                return
            if kind == "reshape-cancel":
                a = probe("move", 220, 170)
                b = probe("other", 630, 170)
                s.move(830, 450)
                s.button(3, True)
                s.move(830, 466)
                s.button(3, False)
                s.click(3, 320, 210)
                s.click(1, 510, 310)
                assert dimensions(a) == ([220, 170, 240, 150], True) and focus() == b
                s.move(830, 450)
                s.button(3, True)
                s.move(830, 466)
                s.button(3, False)
                s.drag(3, 320, 210, 70, 100)
                time.sleep(.25)
                # A canceled sweep leaves the client visible, but its
                # logical size is zero and a subsequent Move is rejected.
                assert dimensions(a) == ([220, 170, 240, 150], True), dimensions(a)
                assert focus() == b and not (cwd / "config").exists()

                # A client resize supplies a valid logical size again.
                s.x.XResizeWindow(s.display, int(a, 0), 260, 160)
                s.x.XSync(s.display, 0)
                time.sleep(.3)
                s.click(3, 830, 450)
                s.drag(3, 320, 210, 70, 100)
                time.sleep(.25)
                assert dimensions(a) == ([290, 270, 260, 160], True), dimensions(a)
                assert focus() == a and (cwd / "config").exists()
                return
            if kind == "move-chord":
                a = probe("move", 220, 170)
                b = probe("other", 630, 170)
                # Interrupt a menu move, a border move and a missed
                # menu pick, releasing button 3 before button 1.
                width = 240
                for i, x in enumerate((320, 218, 530)):
                    if x != 218:
                        s.move(830, 450)
                        s.button(3, True)
                        if not i:
                            s.move(830, 482)
                        s.button(3, False)
                    s.move(x, 210)
                    s.button(3, True)
                    s.move(390, 310)
                    s.button(1, True)
                    s.button(3, False)
                    s.move(960, 490)
                    s.button(5, True)
                    s.button(5, False)
                    # The grab must also defer client requests until
                    # button 1 comes up, including after a missed pick.
                    s.x.XResizeWindow(s.display, int(b, 0), width + 10, 150)
                    s.x.XSync(s.display, 0)
                    time.sleep(.3)
                    root = C.c_ulong()
                    geom = [C.c_int() for _ in range(6)]
                    assert s.x.XGetGeometry(s.display, int(b, 0), C.byref(root),
                                            *(C.byref(v) for v in geom))
                    during = geom[2].value
                    s.button(1, False)
                    time.sleep(.3)
                    assert during == width, (x, during, width)
                    width += 10
                    assert dimensions(b) == ([630, 170, width, 150], True), dimensions(b)
                    assert dimensions(a) == ([220, 170, 240, 150], True), dimensions(a)
                    assert focus() == b and not (cwd / "config").exists()
                return
            if kind == "corner-cursor":
                a = probe("source", 220, 170)
                def cursor(tag, x=None, y=None):
                    if x is not None:
                        s.move(x, y)
                    time.sleep(.1)
                    return s.pointer("edge-" + tag)

                arrow = cursor("arrow", 520, 320)
                nw = cursor("nw", 218, 168)
                north = cursor("n", 320, 168)
                west = cursor("w", 218, 230)
                assert len({arrow, nw, north, west}) == 4
                assert cursor("nw-again", 218, 168) == nw
                s.button(1, True)
                assert cursor("drag", 164, 114) == nw
                s.button(1, False)
                assert cursor("release") == arrow
                assert cursor("shift", 165, 115) == nw
                assert dimensions(a) == ([168, 118, 292, 202], True)

                x, d = s.x, s.display
                x.XWithdrawWindow(d, int(a, 0), 0)
                x.XSync(d, 0)
                time.sleep(.3)
                x.XMapWindow(d, int(a, 0))
                x.XSync(d, 0)
                time.sleep(.3)
                assert dimensions(a) == ([167, 117, 292, 202], True)
                s.move(610, 400)
                s.button(3, True)
                assert cursor("menu", 165, 115) == arrow
                s.button(3, False)
                assert cursor("canceled") == arrow
                # Remapping shifts the child but leaves the 25-pixel
                # corner threshold relative to the original frame.
                for dx in (24, 25, 26):
                    assert cursor("n"+str(dx), 164+dx, 115) == (nw if dx <= 25 else north)
                    assert cursor("w"+str(dx), 165, 114+dx) == (nw if dx <= 25 else west)
                s.move(189, 115)
                s.button(1, True)
                assert cursor("second-press") == nw
                s.move(105, 75)
                s.button(1, False)
                assert cursor("second-release") == nw
                assert dimensions(a) == ([109, 79, 351, 241], True), dimensions(a)
                return
            if kind == "menu-wheel":
                a = probe("source", 220, 170)
                x, d = s.x, s.display
                x.XMoveResizeWindow(d, int(a, 0), 200, 100, 1280, 800)
                x.XSync(d, 0)
                time.sleep(.3)
                b = probe("other", 630, 170)
                s.move(90, 180)
                arrow = s.pointer("arrow")
                for release_menu_first in (False, True):
                    s.move(250, 240)
                    s.button(3, True)
                    popup = s.pointer_state()[2]
                    root = C.c_ulong()
                    g = [C.c_int() for _ in range(6)]
                    assert x.XGetGeometry(d, popup, C.byref(root), *(C.byref(v) for v in g))
                    assert [v.value for v in g[:2]] == [213, 228]
                    s.move(628, 245)
                    assert s.pointer("during") == arrow
                    s.button(5, True)
                    if release_menu_first:
                        s.button(3, False)
                        s.move(100, 470)
                        s.button(5, False)
                    else:
                        s.button(5, False)
                        s.button(3, False)
                        assert s.pointer("after") == arrow
                        s.move(628, 247)
                        assert s.pointer("edge") != arrow
                    time.sleep(.3)
                    assert dimensions(a) == ([200, 100, 1280, 800], True)
                    assert dimensions(b) == ([630, 170, 240, 150], True)
                    assert focus() == b
                s.click(5, 100, 470)
                time.sleep(.3)
                assert not dimensions(a)[1] and not dimensions(b)[1]
                return
            if kind in ("border-menu", "blit-border-menu"):
                a = probe("move", 220, 170)
                b = probe("other", 630, 170)
                x, d = s.x, s.display
                frame = 3 if kind == "blit-border-menu" else 4
                # Both requests set a one-pixel border on the parent.
                for width in (0, 7):
                    x.XSetWindowBorderWidth(d, int(a, 0), width)
                    x.XSync(d, 0)
                    time.sleep(.3)
                    assert focus() == b
                    s.move(320, 240)
                    s.button(3, True)
                    popup = s.pointer_state()[2]
                    root = C.c_ulong()
                    g = [C.c_int() for _ in range(6)]
                    assert x.XGetGeometry(d, popup, C.byref(root), *(C.byref(v) for v in g))
                    top = 231 if width == 0 else 199
                    assert [v.value for v in g[:2]] == [286, top]
                    # Select Move at the first pixel below Reshape.
                    # A one-pixel origin error picks the wrong action.
                    s.move(320, 265 if width == 0 else 224)
                    s.button(3, False)
                    if width == 0:
                        s.drag(3, 330, 230, 35, 20)
                        expected = [256, 191, 240, 150]
                    else:
                        s.click(3, 330, 230)
                        s.drag(3, 220, 160, 320, 250)
                        expected = [221 + frame, 161 + frame, 320 - 2*frame, 250 - 2*frame]
                    assert dimensions(a) == (expected, True), dimensions(a)
                    assert (cwd / "config").read_text().splitlines() == [f"255 190 240 150 {frame} 1"]
                    s.click(1, 730, 210)
                return
            if kind == "move":
                a = probe("move", 220, 170)
                b = probe("other", 630, 170)
                config = cwd / "config"

                def check(x, y, *, canceled=False, offset=0, width=240):
                    time.sleep(.25)
                    assert dimensions(a) == ([x + offset, y + offset, width, 150], True), dimensions(a)
                    assert focus() == (b if canceled else a), focus()
                    events = config.read_text().splitlines() if config.exists() else []
                    border = 4 if offset else 1
                    expected = [] if canceled or width != 240 else [f"{x} {y} {width} 150 {border} 1"]
                    assert events == expected, (events, expected)
                    config.unlink(missing_ok=True)

                def choose(offset=0):
                    s.move(830, 450)
                    s.button(3, True)
                    s.move(830, 450 + 16*offset)
                    s.button(3, False)

                # Move without motion, then cancel a second drag with button 2.
                choose(2)
                s.click(3, 320, 210)
                check(220, 170)
                s.click(1, 705, 225)
                choose()
                s.move(320, 210)
                s.button(3, True)
                s.move(390, 310)
                s.button(2, True)
                s.button(2, False)
                s.button(3, False)
                check(220, 170, canceled=True)

                # Move across the origin, then use the border for both buttons.
                choose()
                s.drag(3, 320, 210, -300, 122)
                check(-80, 292)
                s.click(3, 161, 340)
                check(-80, 292)
                s.drag(3, 161, 340, 233, -80)
                check(153, 212)
                s.click(1, 151, 250)
                check(153, 212)

                # Sweep the same size, request a border and move again.
                choose(-1)
                s.click(3, 200, 265)
                s.drag(3, 310, 410, 248, 158)
                check(314, 414)
                s.x.XSetWindowBorderWidth(s.display, int(a, 0), 3)
                s.x.XSync(s.display, 0)
                time.sleep(.3)
                choose(1)
                s.drag(3, 400, 450, 66, 72)
                check(380, 486, offset=1)
                s.drag(1, 622, 562, 20, 0)
                check(380, 486, offset=1, width=258)
                return
            if kind == "aspect":
                a = probe("aspect", 200, 200)
                def pick(first=False):
                    s.move(940, 160)
                    s.button(3, True)
                    if first:
                        s.move(940, 176)
                    s.button(3, False)
                    s.click(3, 250, 225)
                pick(True)
                s.drag(3, 200, 200, 313, 115)
                # The reference enforces the grid but ignores PAspect.
                assert dimensions(a) == ([204, 204, 300, 105], True), dimensions(a)
                pick()
                s.move(700, 250)
                s.button(3, True)
                s.move(850, 520)
                s.button(1, True)
                s.button(3, False)
                s.click(5, 850, 520)
                s.button(1, False)
                time.sleep(.25)
                # The wheel must not change desktops while button 1 remains down.
                assert dimensions(a) == ([204, 204, 300, 105], True), dimensions(a)
                s.click(4, 850, 520)
                pick()
                s.drag(3, 540, 600, -115, -341)
                assert dimensions(a) == ([436, 356, 100, 240], True), dimensions(a)
                return
            if kind == "grid-preview":
                a = probe("limited", 220, 170)
                x, d = s.x, s.display
                hints = (C.c_ulong * 18)(16 | 64, 0, 0, 0, 0, 175, 110, 0, 0, 30, 20)
                x.XChangeProperty(d, int(a, 0), 40, 41, 32, 0, hints, 18)
                x.XSync(d, 0)
                time.sleep(.3)
                s.move(900, 240)
                s.button(3, True)
                s.move(900, 256)
                s.button(3, False)
                s.click(3, 250, 200)
                s.move(550, 310)
                s.button(3, True)
                # Even before motion, draw the original 100x60 minimum
                # with both frame edges. Use the new increments on motion.
                fixture["check_outline"](s.outline_snapshot("initial"), 550, 310, 108, 68)
                s.move(855, 501)
                time.sleep(.15)
                shot = s.snapshot("snapped")
                fixture["check_outline"](shot, 550, 310, 288, 188)
                assert shot.color(656, 340) != "dd0000"
                s.button(3, False)
                assert dimensions(a) == ([554, 314, 280, 180], True), dimensions(a)
                return
            if kind == "dynamic-grid":
                a = probe("limited", 220, 170)
                x, d = s.x, s.display
                hints = (C.c_ulong * 18)(16 | 32 | 64, 0, 0, 0, 0, 175, 110, 325, 136, 30, 20)
                x.XChangeProperty(d, int(a, 0), 40, 41, 32, 0, hints, 18)
                x.XSync(d, 0)
                time.sleep(.3)
                # An off-grid maximum on the untouched axis applies at
                # press. Motion rounds it again from the old minimum.
                s.drag(1, 462, 215, 125, 0)
                assert dimensions(a) == ([220, 170, 325, 120], True), dimensions(a)
                x.XResizeWindow(d, int(a, 0), 360, 120)
                x.XSync(d, 0)
                time.sleep(.3)
                s.drag(1, 265, 292, 0, 140)
                assert dimensions(a) == ([220, 170, 310, 136], True), dimensions(a)
                # Removing the hints drops both increments and maximum.
                x.XDeleteProperty(d, int(a, 0), 40)
                x.XSync(d, 0)
                time.sleep(.3)
                s.drag(1, 532, 308, 65, 55)
                assert dimensions(a) == ([220, 170, 373, 189], True), dimensions(a)
                return
            if kind == "remap-hints":
                a = probe("limited", 220, 170)
                w = int(a, 0)
                x, d = s.x, s.display
                x.XWithdrawWindow(d, w, 0)
                x.XSync(d, 0)
                time.sleep(.3)
                assert not dimensions(a)[1]
                hints = (C.c_ulong * 18)(16 | 32 | 64, 0, 0, 0, 0, 150, 90, 315, 198, 30, 24)
                x.XChangeProperty(d, w, 40, 41, 32, 0, hints, 18)
                x.XMapWindow(d, w)
                x.XSync(d, 0)
                time.sleep(.4)
                assert dimensions(a) == ([219, 169, 240, 150], True), dimensions(a)
                # Keep the original 100x60 minimum and grid origin, but
                # use the new 30x24 increments and 315x198 maximum.
                for end_x, end_y, expected in ((275, 202, [100, 60]), (473, 322, [220, 132]),
                                               (633, 425, [315, 198])):
                    (left, top, width, height), _ = dimensions(a)
                    sx, sy = left + width + 2, top + height + 2
                    s.drag(1, sx, sy, end_x - sx, end_y - sy)
                    assert dimensions(a) == ([220, 170, *expected], True), dimensions(a)
                return
            if kind == "reshape":
                a = probe("limited", 250, 180)
                parent = int(a, 0)
                for dx in (10, 100):
                    child = s.x.XCreateSimpleWindow(s.display, parent, dx, 10, 70, 30, 0, 0, 0x88cc88)
                    s.x.XSelectInput(s.display, child, 4 | 8)
                    s.x.XMapWindow(s.display, child)
                s.x.XSync(s.display, 0)
                b = probe("other", 910, 480)
                def pick(first=False):
                    s.move(850, 120)
                    s.button(3, True)
                    if first:
                        s.move(850, 136)
                    s.button(3, False)
                    (x, y, _, _), _ = dimensions(a)
                    s.move(x+30, y+20)
                    s.button(3, True)
                    # Cross another top-level window, then release on a
                    # different child control of the original client.
                    s.move(930, 520)
                    s.move(x+120, y+20)
                    s.button(3, False)
                pick(True)
                assert focus() == b and dimensions(a) == ([250, 180, 240, 150], True)
                s.drag(3, 330, 200, 285, 194)
                assert focus() == a and dimensions(a) == ([334, 204, 260, 180], True)
                pick()
                # A hint change during selection applies to the next sweep.
                hints = (C.c_ulong * 18)(16 | 32 | 64, 0, 0, 0, 0, 100, 60, 260, 160, 50, 40)
                def update():
                    s.x.XChangeProperty(s.display, parent, 40, 41, 32, 0, hints, 18)
                    s.x.XSync(s.display, 0)
                    time.sleep(.3)
                update()
                s.drag(3, 750, 440, -363, -269)
                assert dimensions(a) == ([416, 196, 330, 240], True), dimensions(a)
                pick()
                s.drag(3, 300, 250, 363, 269)
                assert dimensions(a) == ([304, 254, 260, 160], True), dimensions(a)
                pick()
                hints[7] = 180
                update()
                s.click(1, 600, 300)
                assert dimensions(a) == ([304, 254, 260, 160], True), dimensions(a)
                pick()
                s.drag(3, 300, 250, 363, 269)
                assert dimensions(a) == ([304, 254, 180, 160], True), dimensions(a)
                pick()
                s.drag(3, 440, 370, -3, -5)
                assert dimensions(a) == ([336, 306, 100, 60], True), dimensions(a)
                return
            if kind == "corners":
                a = probe("small-client", 200, 200)

                def pull(width, height, x, y, dx, dy, expected):
                    s.x.XMoveResizeWindow(s.display, int(a, 0), 200, 200, width, height)
                    s.x.XSync(s.display, 0)
                    time.sleep(.3)
                    assert dimensions(a) == ([200, 200, width, height], True), dimensions(a)
                    s.drag(1, x, y, dx, dy)
                    assert dimensions(a) == (expected, True), (x, y, dimensions(a))

                # The bottom border falls within 25 pixels of the top.
                # Pulling the left strip at the same y still uses NW.
                pull(240, 16, 211, 218, -56, 60, [159, 200, 281, 74])
                pull(240, 16, 320, 218, 0, 60, [200, 200, 240, 74])
                pull(240, 16, 429, 218, 56, 60, [200, 200, 281, 74])
                pull(240, 16, 198, 218, -43, -78, [159, 144, 281, 72])
                # The right border overlaps the left corner region. It
                # has no direction in the middle, and NW or SW at the ends.
                pull(16, 150, 218, 265, 55, 38, [200, 200, 16, 150])
                pull(16, 150, 218, 198, 55, 38, [224, 240, 45, 110])
                pull(16, 150, 218, 352, 55, 38, [224, 200, 45, 186])
                return
            if kind == "large":
                x, d = s.x, s.display
                root = x.XDefaultRootWindow(d)
                # First map always frames the client, even if it already
                # spans the screen. Only windows at (0,0) advance the cascade.
                cases = ((0, 0, 1280, 800, 4, 4), (210, 110, 1340, 840, 210, 110),
                         (0, 0, 1280, 800, 24, 24))
                for i, (px, py, width, height, left, top) in enumerate(cases):
                    w = x.XCreateSimpleWindow(d, root, px, py, width, height, 2, 0, 0xeeeeee)
                    if i == 2:
                        x.XMoveResizeWindow(d, w, px, py, width, height)
                    x.XMapWindow(d, w)
                    x.XSync(d, 0)
                    time.sleep(.4)
                    assert dimensions(hex(w)) == ([left, top, width, height], True), dimensions(hex(w))
                    shot = s.snapshot(f"large-{i}")
                    assert all(shot.color(left - j, 340) == "55aaaa" for j in range(1, 5))
                    # The same size requested after map removes the frame.
                    x.XMoveResizeWindow(d, w, 210, 110, width, height)
                    x.XSync(d, 0)
                    time.sleep(.4)
                    assert dimensions(hex(w)) == ([210, 110, width, height], True), dimensions(hex(w))
                    assert s.snapshot(f"configured-{i}").color(209, 340) == "4d4d4d"
                    x.XDestroyWindow(d, w)
                    x.XSync(d, 0)
                    time.sleep(.2)
                return
            if kind == "fullscreen":
                a = probe("fullscreen", 200, 120)
                def resize(w, h):
                    s.x.XMoveResizeWindow(s.display, int(a, 0), 200, 100, w, h)
                    s.x.XSync(s.display, 0)
                    time.sleep(.3)
                def sweep(first=False):
                    s.move(90, 320)
                    s.button(3, True)
                    if first:
                        s.move(90, 336)
                    s.button(3, False)
                    s.click(3, 400, 220)
                    s.drag(3, 310, 190, 120, 160)
                def check(tag, framed):
                    origin = (314, 194) if framed else (310, 190)
                    assert dimensions(a) == ([*origin, 1280, 800], True), dimensions(a)
                    shot = s.snapshot(tag)
                    assert shot.color(310, 200) == ("55aaaa" if framed else "eeeeee")

                # The minimum forces each sweep to the screen size.
                # Only a change in size moves the child inside its frame.
                resize(1280, 800)
                sweep(True)
                check("same", False)
                resize(1320, 825)
                sweep()
                check("different", True)
                s.drag(1, 312, 192, -80, -65)
                assert dimensions(a) == ([236, 131, 1358, 863], True), dimensions(a)
                resize(1280, 800)
                sweep()
                check("back", False)
                assert (cwd / "config").read_text().splitlines() == ["314 194 1280 800 0 1"] * 2
                return
            if kind == "edges":
                # Offset a screen-sized window to leave room for the menu.
                a = probe("a", 200, 120)
                s.x.XMoveResizeWindow(s.display, int(a, 0), 200, 0, 1280, 800)
                s.x.XSync(s.display, 0)
                time.sleep(.3)
                assert dimensions(a) == ([200, 0, 1280, 800], True), dimensions(a)
                s.move(90, 320)
                s.button(3, True)
                s.move(90, 336)
                s.button(3, False)
                s.click(3, 400, 220)
                # Sweep backward from the last screen pixel, then pull
                # the restored frame toward the top left.
                s.drag(3, 1279, 799, -350, -241)
                assert dimensions(a) == ([933, 562, 342, 233], True), dimensions(a)
                s.drag(1, 931, 560, -150, -75)
                assert dimensions(a) == ([785, 489, 490, 306], True), dimensions(a)
                b = probe("b", -60, -35)
                s.drag(1, 182, 117, 1097, 682)
                assert dimensions(b) == ([-60, -35, 1335, 830], True), dimensions(b)
                return
            if kind == "legacy-grid":
                x, d = s.x, s.display
                # XGetWMNormalHints only exposes PBaseSize for a complete
                # 18-word property, even when both base words are present.
                for words in (15, 17, 18):
                    w = x.XCreateSimpleWindow(d, x.XDefaultRootWindow(d), 200, 200, 240, 150, 1, 0, 0xeeeeee)
                    hints = (C.c_ulong * 18)(8 | 16 | 64 | 256, 0, 0, 240, 150,
                                            100, 60, 0, 0, 20, 15, 0, 0, 0, 0, 75, 47, 0)
                    x.XChangeProperty(d, w, 40, 41, 32, 0, hints, words)
                    x.XMapWindow(d, w)
                    x.XSync(d, 0)
                    time.sleep(.3)
                    s.move(900, 240)
                    s.button(3, True)
                    if words == 15:
                        s.move(900, 256)
                    s.button(3, False)
                    s.click(3, 250, 250)
                    s.drag(3, 400, 300, 30, 20)
                    minimum = [75, 47] if words == 18 else [100, 60]
                    assert dimensions(hex(w)) == ([404, 304, *minimum], True), (words, dimensions(hex(w)))
                    s.click(3, 900, 240)
                    s.click(3, 430, 330)
                    s.drag(3, 400, 300, 263, 199)
                    snapped = [255, 182] if words == 18 else [240, 180]
                    assert dimensions(hex(w)) == ([404, 304, *snapped], True), (words, dimensions(hex(w)))
                    x.XDestroyWindow(d, w)
                    x.XSync(d, 0)
                    time.sleep(.2)
                return
            if kind == "offgrid":
                a = probe("gravity", 400, 300)
                s.click(1, 398, 350)
                assert dimensions(a) == ([410, 300, 230, 149], True), dimensions(a)
                b = probe("undersized", 100, 100)
                s.move(900, 240)
                s.button(3, True)
                s.move(900, 272)
                s.button(3, False)
                s.drag(3, 150, 150, 45, 60)
                assert dimensions(b) == ([100, 100, 240, 150], True), dimensions(b)
                s.drag(3, 98, 140, 45, 60)
                assert dimensions(b) == ([100, 100, 240, 150], True), dimensions(b)
                s.click(1, 342, 252)
                assert dimensions(b) == ([100, 100, 260, 170], True), dimensions(b)
                # The same menu Move now succeeds with the corrected size.
                s.move(900, 240)
                s.button(3, True)
                s.button(3, False)
                s.drag(3, 150, 150, 45, 60)
                assert dimensions(b) == ([145, 160, 260, 170], True), dimensions(b)
                return
            if kind == "gravity":
                a = probe("gravity", 400, 300)
                s.drag(1, 398, 298, -50, -47)
                assert dimensions(a) == ([362, 261, 278, 189], True), dimensions(a)
                # The client changes base size, increments and maximum on click.
                s.click(1, 450, 350)
                time.sleep(.3)
                s.drag(1, 642, 452, 7, 4)
                assert dimensions(a) == ([362, 261, 274, 188], True), dimensions(a)
                (x, y, width, height), _ = dimensions(a)
                s.drag(3, x-2, y+50, 23, 38)
                assert dimensions(a) == ([385, 299, 274, 188], True), dimensions(a)
                (x, y, width, height), _ = dimensions(a)
                s.drag(1, x+width+2, y+height+2, 80, 40)
                assert dimensions(a) == ([385, 299, 315, 198], True), dimensions(a)
                return
            if kind == "gestures":
                a = probe("a", 300, 100)
                b = probe("b", 375, 190)
                s.click(1, 298, 175)
                assert focus() == a
                s.click(1, 590, 300)
                assert focus() == b
                for stack in (s.x.XRaiseWindow, s.x.XLowerWindow):
                    stack(s.display, int(a, 0))
                    s.x.XSync(s.display, 0)
                    time.sleep(.3)
                    assert focus() == a
                    assert s.snapshot("stack").color(373, 202) == "eeeeee"
                s.move(298, 175)
                s.button(1, True)
                assert s.snapshot("press").color(298, 175) == "dd0000"
                s.button(1, False)
                assert dimensions(a) == ([300, 100, 240, 150], True)
                s.drag(1, 298, 175, 400, 0)
                time.sleep(.3)
                assert dimensions(a) == ([548, 100, 146, 150], True)
                return
            s.move(850, 500)
            s.pointer("box")
            cursor = (s.output / "cursor-box.txt").read_text().splitlines()
            assert len(cursor) == 201 and cursor[0].startswith("0 0 "), cursor[:2]
            first = probe("first", 0, 0, expected=(4, 4))
            second = probe("second", 0, 0, expected=(24, 24))
            probe("position", 350, 180, active=second)
            probe("icon", 600, 350, active=second)
            probe("transient1", 300, 420, first, active=second)
            probe("transient2", 400, 450, second)
            limited = probe("limited", 800, 100)
            for dx, dy, width, height in [(50, 55, 280, 195), (132, 70, 330, 240),
                                          (-310, -205, 100, 60)]:
                (x, y, w, h), _ = dimensions(limited)
                s.drag(1, x+w+2, y+h+2, dx, dy)
                time.sleep(.4)
                actual, _ = dimensions(limited)
                assert actual == [800, 100, width, height], actual
            window = int(second, 0)
            def sync():
                s.x.XSync(s.display, 0)
                time.sleep(.35)
            def frame(name):
                return s.snapshot(name).color(22, 80)
            assert frame("initial") == "9eeeee"
            child = s.x.XCreateSimpleWindow(s.display, window, 10, 10, 20, 20, 0, 0, 0)
            s.x.XMapWindow(s.display, child)
            sync()
            s.x.XSetInputFocus(s.display, child, 1, 0)
            sync()
            assert focus() == second and frame("taken") == "55aaaa"
            s.x.XMoveResizeWindow(s.display, window, 0, 0, 1280, 800)
            sync()
            assert dimensions(second) == ([0, 0, 1280, 800], True)
            info = sp.check_output(["xwininfo", "-id", second], env=env, text=True)
            assert int(info.split("Border width:")[1].splitlines()[0]) == 0
            s.x.XMoveResizeWindow(s.display, window, 159, 233, 360, 230)
            sync()
            assert dimensions(second) == ([159, 233, 360, 230], True)
            assert s.snapshot("restore").color(157, 246) == "55aaaa"
            s.move(850, 300)
            s.button(3, True)
            for y, top in [(300, True), (311, True), (315, False), (308, False), (305, True)]:
                s.move(850, y)
                im = s.snapshot(f"menu-{y}")
                assert im.color(825, 300 if top else 316) == "448844", y
            right = max(i for i in range(850, 1050) if im.color(i, 300) == "448844")
            for delta, color in [(1, "448844"), (2, "e9ffe9")]:
                s.move(right+delta, 300)
                assert s.snapshot(f"right-{delta}").color(825, 300) == color
            s.move(850, 300)
            s.button(1, True)
            s.button(1, False)
            assert s.snapshot("chord").color(825, 300) == "448844"
            s.move(1000, 500)
            s.button(3, False)
            s.move(521, 340)
            s.button(1, True)
            s.move(572, 340)
            s.button(2, True)
            time.sleep(.3)
            s.button(2, False)
            s.button(1, False)
            sync()
            assert dimensions(second) == ([159, 233, 360, 230], True)
            s.click(5, 850, 300)
            s.button(2, True)
            shot = s.snapshot("desktops")
            assert shot.color(840, 316) == "4d4d4d" and shot.color(840, 284) != "4d4d4d"
            s.move(950, 300)
            s.button(2, False)
        finally:
            for proc in reversed(procs):
                if proc.poll() is None:
                    proc.terminate()
                    proc.wait(timeout=5)

if __name__ == "__main__":
    for kind in sys.argv[2:] or ("corner-cursor", "menu-wheel", "border-menu", "blit-border-menu", "grid-preview", "dynamic-grid", "legacy-grid", "reshape-cancel", "menu-unmap", "menu-destroy", "duplicates", "scroll", "menu-rename", "move", "move-chord", "aspect", "ChordTerm", "AbortTerm", "remap-hints", "reshape", "blit-focus", "frame-focus", "grey", "renames", "small", "multinew", "multigrab", "multipull", "multiclip", "multirestore", "multihover", "corners", "large", "fullscreen", "edges", "offgrid", "gravity", "GridTerm", "nostalgia", "labels", "gestures", None, "App", "Term", "PlacedTerm", "IconTerm", "HiddenTerm", "DialogTerm", "LineTerm", "TinyTerm"):
        exercise(str(Path(sys.argv[1]).absolute()), kind)
