"""Compare libdraw click indicators, popup pixels and selections with the original C client."""
import ctypes as C
import os
from pathlib import Path
import runpy
import select
import subprocess as sp
import tempfile
import time

fixture = runpy.run_path(str(Path(__file__).with_name("rio-reference.py")))
plan9 = Path(os.environ["PLAN9"]).resolve()
ported = Path(os.environ.get("NINE", "zig-out/bin/9")).resolve().with_name("devdraw")
source = r"""
#include <u.h>
#include <libc.h>
#include <draw.h>
#include <thread.h>
#include <mouse.h>

void threadmain(int argc, char **argv) {
    char *shortlist[]={"alpha","beta","gamma",nil};
    char *longlist[31]={0};
    Menu menu={shortlist,nil,1};
    Mousectl *mc;
    int i, hit;
    winsize="210x190";
    if(initdraw(nil,"*default*","menu")<0) sysfatal("initdraw: %r");
    if(getwindow(display,Refbackup)<0)sysfatal("getwindow: %r");
    drawtopwindow();
    if(getenv("visibleclicks")){
        Mouse m;
        Image *base=allocimage(display,Rect(0,0,8,8),screen->chan,0,DBlack);
        Screen *stack=allocscreen(base,display->black,0);
        Image *w=allocwindow(stack,Rect(0,0,4,4),Refbackup,DWhite);
        if(!w)sysfatal("click window: %r");
        int resized, buttons[]={1,3,7,6,4,0,1,0,1};
        draw(screen,screen->r,display->black,nil,ZP);
        flushimage(display,1);
        print("ready\n");
        for(i=0;i<nelem(buttons);i++){
            do {
                if(_displayrdmouse(display,&m,&resized)<0)sysfatal("rdmouse: %r");
            } while(m.buttons!=buttons[i]);
            if(m.buttons==3)originwindow(w,ZP,Pt(2,2));
            else if(m.buttons==7)_displaymoveto(display,Pt(145,100));
            else if(m.buttons==6)freeimage(w);
            else if(m.buttons==4)freescreen(stack);
            else flushimage(display,1);
            print("done\n");
        }
        threadexitsall(nil);
    }
    mc=initmouse(nil,screen);
    if(!mc) sysfatal("initmouse: %r");
    for(i=0;i<30;i++) longlist[i]=smprint("row%02d",i);
    draw(screen,screen->r,display->black,nil,ZP);
    flushimage(display,1);
    print("ready\n");
    for(i=0;i<3;i++){
        if(i==2){menu.item=longlist;menu.lasthit=15;}
        do readmouse(mc); while(mc->m.buttons!=4);
        hit=menuhit(3,mc,&menu,i==1?_screen:nil);
        print("%d %d\n",hit,menu.lasthit);
    }
    threadexitsall(nil);
}
"""


def exercise(client, server, clicks=False):
    with fixture["private_display"](plan9) as (screen, env, cwd):
        screen.move(900, 600)
        env.update(PLAN9_DISPLAY="x11", DEVDRAW=str(server), P9_TEST_MENU_SERVER=str(server))
        if clicks:
            env["visibleclicks"] = "1yes"
        with sp.Popen([client], stdout=sp.PIPE, cwd=cwd, env=env) as proc:
            def reply():
                if not select.select([proc.stdout], [], [], 10)[0]:
                    raise TimeoutError((client, server))
                return proc.stdout.readline().strip()

            try:
                assert reply() == b"ready"
                x, d = screen.x, screen.display
                focus, revert = C.c_ulong(), C.c_int()
                x.XGetInputFocus(d, C.byref(focus), C.byref(revert))
                x.XGetImage.restype = C.POINTER(fixture["visual"]["XImage"])
                def move(px, py):
                    x.XWarpPointer(d, 0, focus, 0, 0, 0, 0, px, py)
                    x.XSync(d, 0)
                    time.sleep(.12)

                def pixels():
                    raw = x.XGetImage(d, focus, 0, 0, 210, 190, C.c_ulong(-1), 2)
                    try:
                        frame = raw.contents
                        assert frame.bits_per_pixel == 32 and frame.order == 0
                        return tuple(C.string_at(frame.data + frame.stride*y, 840)[i::4]
                                     for y in range(190) for i in range(3))
                    finally:
                        x.XDestroyImage(raw)

                frames, hits = [], []
                if clicks:
                    move(105, 90)
                    for i, button in enumerate((1, 2, 3, -1, -2, -3, 1, -1, 1)):
                        if i == 6:
                            move(18, 16)
                        screen.button(abs(button), button > 0)
                        assert reply() == b"done"
                        if i != 8:
                            frames.append(pixels())
                    assert proc.wait(timeout=5) == 0
                    return hits, frames
                for path in ([(105, 108)], [(15, 15)], [(78, 156), (110, 50), (111, 50)]):
                    move(105, 90)
                    screen.button(3, True)
                    frames.append(pixels())
                    for point in path:
                        move(*point)
                        frames.append(pixels())
                    screen.button(3, False)
                    hits.append(reply())
                    if len(hits) < 3:
                        frames.append(pixels())
                assert proc.wait(timeout=5) == 0
                return hits, frames
            finally:
                if proc.poll() is None:
                    proc.kill()


with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    c, zig = root / "c-menu", root / "zig-menu"
    (root / "menu.c").write_text(source)
    sp.run(["cc", "-I"+str(plan9/"include"), root/"menu.c", "-L"+str(plan9/"lib"),
            "-lthread", "-ldraw", "-lmux", "-l9", "-lm", "-lpthread", "-o", c], check=True)
    sp.run(["zig", "test", "src/drawclient_test.zig", "-lc", "--test-filter",
            "libdraw popup on isolated X11", "--test-no-exec", f"-femit-bin={zig}"], check=True)
    hits, frames = exercise(c, plan9/"bin/devdraw")
    print("C selections", hits, flush=True)
    for server in (plan9/"bin/devdraw", ported):
        actual, images = exercise(zig, server)
        assert hits == actual, (server, hits, actual)
        for i, (old, new) in enumerate(zip(frames, images)):
            assert old == new, (server, i, sum(a != b for a, b in zip(old, new)))
        print(server, "menu selections and pixels passed")

    _, clicks = exercise(c, plan9/"bin/devdraw", True)
    assert not any(map(any, clicks[5])) and clicks[5] == clicks[7]
    assert len(set(clicks)) == 7
    for server in (plan9/"bin/devdraw", ported):
        _, images = exercise(zig, server, True)
        for i, (old, new) in enumerate(zip(clicks, images)):
            assert old == new, (server, i, sum(a != b for a, b in zip(old, new)))
        print(server, "visibleclicks pixels passed")
