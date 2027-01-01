#!/bin/sh
# Exercise a private X server. No physical display or user input is needed.
set -eu
tmp=$(mktemp -d)
server=
trap 'if test -n "$server"; then kill "$server" 2>/dev/null || :; wait "$server" || :; fi; rm -f "$tmp/probe" "$tmp/probe.c" "$tmp/auth"; rmdir "$tmp"' EXIT
export DISPLAY=:$((13000 + $$ % 3000)) XAUTHORITY="$tmp/auth"
touch "$XAUTHORITY"
xauth add "$DISPLAY" . "$(openssl rand -hex 16)"
Xvfb "$DISPLAY" -screen 0 800x600x24 -nolisten tcp -auth "$XAUTHORITY" &
server=$!
cat >"$tmp/probe.c" <<'C'
#include <X11/Xlib.h>
#include <X11/Xutil.h>
#include <X11/extensions/XTest.h>
#include <stdio.h>
#include <unistd.h>

static int capture(Display *d, Window w, int width, int height, int colors){
    XResizeWindow(d,w,width,height);
    XSync(d,False);
    int clicked=0;
    for(int i=0;i<150;i++){
        usleep(20000);
        XWindowAttributes a;
        XGetWindowAttributes(d,w,&a);
        if(a.width!=width || a.height!=height) continue;
        XImage *im=XGetImage(d,w,0,0,width,height,AllPlanes,ZPixmap);
        int radius=(width<height ? width : height)/2-8;
        int ready=XGetPixel(im,width/2+radius,height/2)==0x0000ff &&
            XGetPixel(im,0,0)==0xeaffff;
        if(colors==2){
            ready=XGetPixel(im,10,height-8)==0x448844 &&
                  XGetPixel(im,width-10,height-8)==0xeaffea;
        }else if(colors){
            ready=0;
            if(!clicked && XGetPixel(im,0,0)==0xffffff && XGetPixel(im,width-10,height-10)==0){
                XEvent e={0};
                e.xbutton.type=ButtonPress;
                e.xbutton.button=1;
                e.xbutton.window=w;
                e.xbutton.x=width/3;
                e.xbutton.y=height/2;
                XSendEvent(d,w,False,ButtonPressMask,&e);
                e.xbutton.type=ButtonRelease;
                e.xbutton.state=Button1Mask;
                XSendEvent(d,w,False,ButtonReleaseMask,&e);
                XSync(d,False);
                clicked=1;
            }else if(clicked){
                for(int y=2;y<22;y++)
                    for(int x=2;x<50;x++)
                        if(XGetPixel(im,x,y)==0) ready=1;
            }
        }
        if(ready){
            for(int y=0;y<height;y++)
                for(int x=0;x<width;x++){
                    unsigned long pixel=XGetPixel(im,x,y);
                    putchar(pixel>>16);
                    putchar(pixel>>8);
                    putchar(pixel);
                }
            XDestroyImage(im);
            return 1;
        }
        XDestroyImage(im);
    }
    return 0;
}

int main(int argc, char **argv){
    Display *d=XOpenDisplay(0);
    if(!d) return 1;
    Window root=DefaultRootWindow(d), parent, *wins, w=None;
    unsigned n;
    for(int i=0;i<200 && !w;i++){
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
    if(argc==3){
        XWindowAttributes a;
        XSizeHints hints;
        long supplied;
        usleep(150000);
        XGetWindowAttributes(d,w,&a);
        if(!XGetWMNormalHints(d,w,&hints,&supplied)) return 6;
        printf("%d %d %d %d %ld\n",a.x,a.y,a.width,a.height,hints.flags);
        if(!capture(d,w,300,40,2) || !capture(d,w,420,80,2)) return 5;
        XEvent e={0};
        e.xkey.type=KeyPress;
        e.xkey.window=w;
        e.xkey.keycode=XKeysymToKeycode(d,'q');
        XSendEvent(d,w,False,KeyPressMask,&e);
        XSync(d,False);
        return 0;
    }
    if(argc>1){
        if(!capture(d,w,530,334,1)) return 3;
    }else if(!capture(d,w,240,200,0) || !capture(d,w,201,301,0)) return 4;
    XWarpPointer(d,None,w,0,0,0,0,100,100);
    XTestFakeButtonEvent(d,3,True,CurrentTime);
    XSync(d,False);
    usleep(200000);
    XImage *menu=XGetImage(d,w,30,70,140,60,AllPlanes,ZPixmap);
    for(int y=0;y<60;y++)
        for(int x=0;x<140;x++){
            unsigned long pixel=XGetPixel(menu,x,y);
            putchar(pixel>>16);
            putchar(pixel>>8);
            putchar(pixel);
        }
    XDestroyImage(menu);
    XTestFakeButtonEvent(d,3,False,CurrentTime);
    XSync(d,False);
    return 0;
}
C
cc -I/usr/X11R6/include "$tmp/probe.c" -L/usr/X11R6/lib -lXtst -lX11 -o "$tmp/probe"
export PLAN9=${PLAN9:-$(cd ../plan9port && pwd)}
PATH="$PLAN9/bin:$PATH" PLAN9_DISPLAY=x11 python3 - "${NINE:-zig-out/bin/9}" "$tmp/probe" <<'PY'
import os, pathlib, subprocess, sys, time, tempfile
nine = pathlib.Path(sys.argv[1]).resolve()
reference = pathlib.Path(os.environ['PLAN9']) / 'bin/clock'

def capture(*command, server=None, log=None):
    env = os.environ.copy()
    if server is not None:
        env['DEVDRAW'] = str(server)
    p = subprocess.Popen(command, env=env, stderr=log)
    try:
        probe = [sys.argv[2]]
        if command[0].name in ("colors", "tcolors") or "tcolors" in command:
            probe.append("colors")
        data = subprocess.check_output(probe, timeout=12)
        assert p.wait(timeout=5)==0, command
        return data
    finally:
        if p.poll() is None:
            p.kill()
        p.wait()

# Retry if the clocks sampled different minutes.
for _ in range(3):
    minute = time.time()//60
    expected = capture(reference)
    actual = capture(nine.with_name('clock'))
    if minute == time.time()//60:
        assert expected == actual, sum(a!=b for a,b in zip(expected, actual))
        break
else:
    raise AssertionError("clock samples crossed a minute boundary")
for program in ("colors", "tcolors"):
    for args in ([], ["-r"], ["-x"], ["-rx"]):
        expected = capture(reference.with_name(program), *args)
        actual = capture(nine.with_name(program), *args)
        assert expected == actual, (program, args, sum(a!=b for a,b in zip(expected,actual)),
                                    next(i//3 for i,(a,b) in enumerate(zip(expected,actual)) if a!=b))
    if program == "tcolors":
        assert capture(nine, program, "-rx") == expected
        for path, server in ((reference, nine), (nine, reference)):
            with tempfile.TemporaryFile() as log:
                assert capture(path.with_name(program), "-Drx", server=server.with_name("devdraw"), log=log) == expected
                log.seek(0)
                trace = log.read()
                for msg in (b"Tinit", b"Rinit", b"Twrdraw", b"Rwrdraw", b"Trdmouse", b"Rrdmouse"):
                    assert msg in trace, (path, msg, trace[:300])
def bar(path,args):
    p = subprocess.Popen([path,*args,"copy"],stdin=subprocess.PIPE)
    try:
        p.stdin.write(b"1 2\n")
        p.stdin.flush()
        data = subprocess.check_output([sys.argv[2],"status","bar"],timeout=12)
        assert p.wait(timeout=5)==1
        return data
    finally:
        if p.poll() is None:
            p.kill()
        p.wait()
        p.stdin.close()

# Keep libthread's main process alive while updateproc runs. On OpenBSD
# returning from threadmain otherwise fails before the first update.
with tempfile.TemporaryDirectory() as tmp:
    root = pathlib.Path(os.environ['PLAN9'])
    src = (root / "src/cmd/draw/statusbar.c").read_text()
    i = src.rindex("}")
    (pathlib.Path(tmp)/"ref.c").write_text(src[:i]+"recvp(chancreate(sizeof(void*),0));\n"+src[i:])
    subprocess.run(["9c","ref.c"],cwd=tmp,check=True)
    subprocess.run(["9l","-o","ref","ref.o","-lpthread"],cwd=tmp,check=True)
    ref = pathlib.Path(tmp)/"ref"
    for args, bounds in (([], (100,100,300,40)), (["-W","300x40"], (0,0,300,40)),
                         (["-W320x70@20,30"], (20,30,320,70)),
                         (["-W","20 30 340 100"], (20,30,320,70))):
        expected = bar(ref,args)
        actual = bar(nine.with_name("statusbar"),args)
        assert tuple(map(int, expected.split(b"\n",1)[0].split()[:4])) == bounds
        assert expected == actual, (args, sum(a!=b for a,b in zip(expected,actual)))
    for cmd in (ref, nine.with_name("statusbar")):
        result = subprocess.run([cmd, "-W300x40@bad", "copy"], capture_output=True, timeout=5)
        assert result.returncode == 1 and b"bad syntax in window size '300x40@bad'" in result.stderr

    data = (b"0 10\n1 10\n1 10\n'010' 0x10 extra\n1 0\ninvalid\n-1 4\n"
            b"10 10\n2 10\n3 10\n" + b"X"*8192 + b"\n9 10\n")
    def textbar(cmd):
        p = subprocess.run([cmd,"-ktW400x60","--","copy"],input=data,capture_output=True,timeout=6)
        return p.returncode, p.stdout, p.stderr

    expected = textbar(ref)
    assert expected[1].startswith(b"|"+b"-"*59+b"|   0% ")
    assert textbar(nine.with_name("statusbar")) == expected
PY
