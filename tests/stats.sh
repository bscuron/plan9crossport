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
export PATH="$tmp:$PLAN9/bin:$PATH"
cat >auxstats <<'SH'
#!/bin/sh
echo "$*" >>"$PWD/args"
/bin/sleep 0.45
printf 'mem =50 100\nswap =25 100\n'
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
int main(void){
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
    XResizeWindow(d,w,320,240);
    XSync(d,False);
    usleep(1500000);
    XImage *im=XGetImage(d,w,0,0,320,240,AllPlanes,ZPixmap);
    for(int y=0;y<240;y++)for(int x=0;x<320;x++){
        unsigned long pixel=XGetPixel(im,x,y);
        putchar(pixel>>16); putchar(pixel>>8); putchar(pixel);
    }
    XDestroyImage(im);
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

def run(cmd,args):
    Path("args").write_text("")
    p=sp.Popen([cmd,*args])
    try:
        data=sp.check_output(["./probe"],timeout=6)
        status=p.wait(timeout=5)
        return data,status,sorted(Path("args").read_text().splitlines())
    finally:
        if p.poll() is None: p.kill()
        p.wait()

for args in (["-Ymw","-W320x240"],["-LS2","-nI","local.example","other.example:fixture"]):
    a=run("./ref",args)
    b=run(sys.argv[1],args)
    assert a[1:] == b[1:], (a[1:], b[1:])
    assert a[0] == b[0], (args, sum(i!=j for i,j in zip(a[0],b[0])))
for flag in ("-z", "-S0", "-T", "-F", "-W"):
    a=sp.run(["./ref",flag],capture_output=True,timeout=5)
    b=sp.run([sys.argv[1],flag],capture_output=True,timeout=5)
    assert (a.returncode,a.stderr)==(b.returncode,b.stderr), (flag,a,b)
PY
