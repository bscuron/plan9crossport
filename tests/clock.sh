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
#include <stdio.h>
#include <unistd.h>

static int capture(Display *d, Window w, int width, int height){
    XResizeWindow(d,w,width,height);
    XSync(d,False);
    for(int i=0;i<150;i++){
        usleep(20000);
        XWindowAttributes a;
        XGetWindowAttributes(d,w,&a);
        if(a.width!=width || a.height!=height) continue;
        XImage *im=XGetImage(d,w,0,0,width,height,AllPlanes,ZPixmap);
        int radius=(width<height ? width : height)/2-8;
        if(XGetPixel(im,width/2+radius,height/2)==0x0000ff &&
           XGetPixel(im,0,0)==0xeaffff){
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

int main(void){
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
    if(!w || !capture(d,w,240,200) || !capture(d,w,201,301)) return 2;
    XEvent e={0};
    e.xbutton.type=ButtonPress;
    e.xbutton.button=3;
    e.xbutton.window=w;
    e.xbutton.x=100;
    e.xbutton.y=100;
    XSendEvent(d,w,False,ButtonPressMask,&e);
    XSync(d,False);
    usleep(150000);
    e.xbutton.type=ButtonRelease;
    e.xbutton.state=Button3Mask;
    XSendEvent(d,w,False,ButtonReleaseMask,&e);
    XSync(d,False);
    return 0;
}
C
cc -I/usr/X11R6/include "$tmp/probe.c" -L/usr/X11R6/lib -lX11 -o "$tmp/probe"
export PLAN9=${PLAN9:-$(cd ../plan9port && pwd)}
PATH="$PLAN9/bin:$PATH" PLAN9_DISPLAY=x11 python3 - "${NINE:-zig-out/bin/9}" "$tmp/probe" <<'PY'
import os, pathlib, subprocess, sys, time
nine = pathlib.Path(sys.argv[1]).resolve()
reference = pathlib.Path(os.environ['PLAN9']) / 'bin/clock'

def capture(*command):
    p = subprocess.Popen(command)
    try:
        data = subprocess.check_output([sys.argv[2]], timeout=12)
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
PY
