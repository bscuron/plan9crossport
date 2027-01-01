#!/bin/sh
# Private display, deterministic auxstats streams, no remote machines.
set -eu
tmp=$(mktemp -d)
server=
trap 'if test -n "$server"; then kill "$server" 2>/dev/null || :; wait "$server" || :; fi; rm -rf "$tmp"' EXIT
export DISPLAY=:$((19000 + $$ % 3000)) XAUTHORITY="$tmp/auth"
touch "$XAUTHORITY"
xauth add "$DISPLAY" . "$(openssl rand -hex 16)"
Xvfb "$DISPLAY" -screen 0 800x600x24 -nolisten tcp -auth "$XAUTHORITY" &
server=$!
export PLAN9=${PLAN9:-$(cd ../plan9port && pwd)} PLAN9_DISPLAY=x11 sysname=local.example
stats=${STATS:-$PWD/zig-out/bin/stats}
cd "$tmp"
export PATH="$tmp:$PLAN9/bin:$PATH" HOME="$tmp"
cat >auxstats <<'SH'
#!/bin/sh
echo "$*" >>"$PWD/args"
/bin/sleep 0.45
printf 'mem =50 100\nswap =25 100\n'
printf 'cpu =130 100\nbattery =-1 100\n'
SH
chmod +x auxstats
# Keep threadmain attached on OpenBSD while updateproc and keyboard run.
cp "$PLAN9/src/cmd/draw/stats.c" ref.c
python3 - <<'PY'
from pathlib import Path
p=Path("ref.c")
s=p.read_text()
i=s.index("\n}", s.index("proccreate(updateproc"))
p.write_text(s[:i]+"\n\trecvp(chancreate(sizeof(void*),0));"+s[i:])
PY
9c ref.c
9l -o ref ref.o -lpthread
cat >probe.c <<'C'
#include <X11/Xlib.h>
#include <X11/Xutil.h>
#include <X11/extensions/XTest.h>
#include <stdio.h>
#include <unistd.h>
static void capture(Display *d, Window w){
    XSync(d,False);
    usleep(220000);
    XImage *im=XGetImage(d,w,0,0,320,240,AllPlanes,ZPixmap);
    for(int y=0;y<240;y++)for(int x=0;x<320;x++){
        unsigned long pixel=XGetPixel(im,x,y);
        putchar(pixel>>16); putchar(pixel>>8); putchar(pixel);
    }
    XDestroyImage(im);
}

int main(int argc, char **argv){
    Display *d=XOpenDisplay(0);
    if(!d) return 1;
    Window root=DefaultRootWindow(d), parent, *wins, w=None;
    unsigned n;
    for(int i=0;i<160 && !w;i++){
        usleep(20000);
        XQueryTree(d,root,&root,&parent,&wins,&n);
        for(unsigned j=0;j<n;j++){
            XWindowAttributes a;
            XGetWindowAttributes(d,wins[j],&a);
            if(a.map_state==IsViewable && a.width>1) w=wins[j];
        }
        XFree(wins);
    }
    if(!w) return 2;
    if(argc==2 && argv[1][0]=='g'){
        XWindowAttributes a;
        XSizeHints h;
        long supplied;
        usleep(180000);
        XGetWindowAttributes(d,w,&a);
        if(!XGetWMNormalHints(d,w,&h,&supplied)) return 4;
        printf("%d %d %d %d %ld %d %d\n",a.x,a.y,a.width,a.height,h.flags,h.max_width,h.max_height);
        goto done;
    }
    XResizeWindow(d,w,320,240);
    XSync(d,False);
    if(argc == 3){
        /* A changed maximum redraws the graph, clearing the overflow text.
           The next sample prints it until the window is resized. */
        usleep(1250000);
        capture(d,w);
        usleep(750000);
        capture(d,w);
        XResizeWindow(d,w,321,240);
        capture(d,w);
    }else if(argc == 1){
        usleep(1250000);
        capture(d,w);
    }else{
        /* libdraw retries the initial display lock after a second. Add
           the over-limit CPU graph after the first sample in both builds,
           well before the next -T30 sample can scroll it into view. */
        usleep(1500000);
        XWarpPointer(d,None,w,0,0,0,0,160,120);
        XTestFakeButtonEvent(d,3,True,CurrentTime);
        capture(d,w);
        XWarpPointer(d,None,w,0,0,0,0,160,argv[1][0]=='d' ? 56 : 86);
        capture(d,w);
        XTestFakeButtonEvent(d,3,False,CurrentTime);
        capture(d,w);
        /* Reopen on the previous selection. With -cc the first drop
           changes context to "add" despite the remaining copy. */
        XWarpPointer(d,None,w,0,0,0,0,305,235);
        XTestFakeButtonEvent(d,3,True,CurrentTime);
        capture(d,w);
        if(argv[1][0]!='d') XWarpPointer(d,None,w,0,0,0,0,5,5);
        XTestFakeButtonEvent(d,3,False,CurrentTime);
        capture(d,w);
        /* Scroll to the last rows and select a previously hidden item. */
        XWarpPointer(d,None,w,0,0,0,0,160,120);
        XTestFakeButtonEvent(d,3,True,CurrentTime);
        XSync(d,False);
        usleep(220000);
        XImage *im=XGetImage(d,w,0,0,320,240,AllPlanes,ZPixmap);
        int left=0;
        while(left<320 && XGetPixel(im,left,80)!=0x88cc88) left++;
        XDestroyImage(im);
        if(left>=320) return 3;
        XWarpPointer(d,None,w,0,0,0,0,left+8,229);
        capture(d,w);
        XWarpPointer(d,None,w,0,0,0,0,160,224);
        capture(d,w);
        XWarpPointer(d,None,w,0,0,0,0,161,225);
        capture(d,w);
        XTestFakeButtonEvent(d,3,False,CurrentTime);
        capture(d,w);
    }
done:
    XSetInputFocus(d,w,RevertToParent,CurrentTime);
    XTestFakeKeyEvent(d,XKeysymToKeycode(d,'q'),True,CurrentTime);
    XTestFakeKeyEvent(d,XKeysymToKeycode(d,'q'),False,CurrentTime);
    XSync(d,False);
    return 0;
}
C
cc -I/usr/X11R6/include probe.c -L/usr/X11R6/lib -lXtst -lX11 -o probe
python3 - "$stats" <<'PY'
import subprocess as sp,sys
from pathlib import Path

def run(cmd,args,*mode):
    Path("args").write_text("")
    p=sp.Popen([cmd,*args])
    try:
        data=sp.check_output(["./probe"] + list(mode),timeout=6)
        status=p.wait(timeout=5)
        return data,status,sorted(Path("args").read_text().splitlines())
    finally:
        if p.poll() is None: p.kill()
        p.wait()

Path(".Xdefaults").write_text("stats.geometry: 375x270+11+13\n")
for spec in ("", "320x240@20,30", "20 30 340 270", "0x140x0360@024,0x1e"):
    args=["-W",spec] if spec else []
    a=run("./ref",args,"geometry")
    b=run(sys.argv[1],args,"geometry")
    assert a==b,(spec,a,b)
    assert tuple(map(int,a[0].split()[:4])) == ((20,30,320,240) if spec else (11,13,375,270))
Path(".Xdefaults").unlink()
for spec in ("300X240", "300x240@-5,6"):
    def malformed(cmd):
        p=sp.run([cmd,"-W",spec],capture_output=True,timeout=5)
        return p.returncode,[line.split(b": ",1)[1] for line in p.stderr.splitlines()]
    a,b=malformed("./ref"),malformed(sys.argv[1])
    assert a==b and a[0]==1,(spec,a,b)
size=320*240*3
a=run("./ref",["-YCb"],"overflow","resize")
b=run(sys.argv[1],["-YCb"],"overflow","resize")
assert a[1:] == b[1:]
for i in range(3):
    x,y=(data[0][i*size:(i+1)*size] for data in (a,b))
    assert len(x)==size and x==y, (i, sum(c!=d for c,d in zip(x,y)))
for args in (["-Ymw","-W320x240"],["-LS2","-nI","local.example","other.example:fixture"]):
    a=run("./ref",args)
    b=run(sys.argv[1],args)
    assert a[1:] == b[1:], (a[1:], b[1:])
    assert a[0] == b[0], (args, sum(i!=j for i,j in zip(a[0],b[0])))
for flag,mode in (("-l","menu"),("-cc","duplicate")):
    a=run("./ref",["-T30",flag],mode)
    b=run(sys.argv[1],["-T30",flag],mode)
    assert a[1:] == b[1:]
    for i in range(9):
        x,y=(data[0][i*size:(i+1)*size] for data in (a,b))
        assert x==y, (mode, i, sum(c!=d for c,d in zip(x,y)))
for flag in ("-z", "-S0", "-T", "-F", "-W"):
    a=sp.run(["./ref",flag],capture_output=True,timeout=5)
    b=sp.run([sys.argv[1],flag],capture_output=True,timeout=5)
    assert (a.returncode,a.stderr)==(b.returncode,b.stderr), (flag,a,b)
PY
