#!/bin/sh
# Exercise a private X server. No physical display or user input is needed.
set -eu
tmp=$(mktemp -d)
server=
trap 'if test -n "$server"; then kill "$server" 2>/dev/null || :; wait "$server" || :; fi; rm -f "$tmp/probe" "$tmp/probe.c" "$tmp/auth"; rmdir "$tmp"' EXIT
export DISPLAY=:$((9000 + $$ % 3000)) XAUTHORITY="$tmp/auth"
touch "$XAUTHORITY"
xauth add "$DISPLAY" . "$(openssl rand -hex 16)"
Xvfb "$DISPLAY" -screen 0 800x600x24 -nolisten tcp -auth "$XAUTHORITY" &
server=$!
cat >"$tmp/probe.c" <<'C'
#include <X11/Xlib.h>
#include <X11/Xutil.h>
#include <stdlib.h>
#include <unistd.h>

int main(int argc, char **argv){
    Display *d = XOpenDisplay(0);
    if(!d || (argc != 2 && argc != 3)) return 1;
    Window root = DefaultRootWindow(d), parent, *wins;
    unsigned n;
    int size = atoi(argv[1]);
    for(int i=0; i<200; i++){
        usleep(25000);
        XQueryTree(d,root,&root,&parent,&wins,&n);
        for(unsigned j=0; j<n; j++){
            Window w = wins[j];
            XWindowAttributes a;
            XGetWindowAttributes(d,w,&a);
            if(a.map_state != IsViewable || a.width != size || a.height != size) continue;
            if(argc==3) return a.x==31 && a.y==47 ? 0 : 2;
            XImage *im = XGetImage(d,w,0,0,size,size,AllPlanes,ZPixmap);
            int ok = XGetPixel(im,0,0)==0x404040 && XGetPixel(im,1,0)==0x808080
                && XGetPixel(im,size-1,size-1)==(size>100 ? 0xffffff : 0x808080);
            XDestroyImage(im);
            if(!ok) continue;
            if(size<120){
                size=120;
                XResizeWindow(d,w,size,size);
                XSync(d,False);
                break;
            }
            XEvent e = {0};
            e.xkey.type = KeyPress;
            e.xkey.window = w;
            e.xkey.keycode = XKeysymToKeycode(d,'q');
            XSendEvent(d,w,False,KeyPressMask,&e);
            XSync(d,False);
            return 0;
        }
        XFree(wins);
    }
    return 1;
}
C
cc -I/usr/X11R6/include "$tmp/probe.c" -L/usr/X11R6/lib -lX11 -o "$tmp/probe"
PLAN9_DISPLAY=x11 python3 - "${IMG:-zig-out/bin/img}" "$tmp/probe" <<'PY'
import os,subprocess,sys,tempfile,pathlib
data=b'%11s %11d %11d %11d %11d '%(b'k8',5,7,105,107)+bytes([64,128])*5000
with tempfile.TemporaryDirectory() as tmp:
    path=pathlib.Path(tmp)/'picture'
    path.write_bytes(data)
    for size,args in [(100,[path]),(80,['-W80x80']),(110,['-W','110x110','--',path])]:
        p=subprocess.Popen([sys.argv[1],*args],stdin=subprocess.PIPE)
        try:
            if size==80:
                p.stdin.write(data)
            p.stdin.close()
            subprocess.run([sys.argv[2],str(size)],check=True,timeout=8)
            assert p.wait(timeout=5)==0
        finally:
            if p.poll() is None: p.kill()
            p.wait()

    # Verify placement before sending the header, then check the pixels
    # and resizing as for the other cases.
    viewers=[sys.argv[1]]
    if os.environ.get("PLAN9"):
        viewers.append(pathlib.Path(os.environ["PLAN9"])/"bin/img")
    for viewer in viewers:
        for spec in ("110x110@31,47","31 47 141 157"):
            p=subprocess.Popen([viewer,"-W",spec],stdin=subprocess.PIPE)
            try:
                subprocess.run([sys.argv[2],"110","position"],check=True,timeout=8)
                p.stdin.write(data)
                p.stdin.close()
                subprocess.run([sys.argv[2],"110"],check=True,timeout=8)
                assert p.wait(timeout=5)==0
            finally:
                if p.poll() is None: p.kill()
                p.wait()

    # img and toico use libdraw's display reader. Its batch sizes and
    # diagnostics differ from the in-memory reader used by crop and iconv.
    if os.environ.get("PLAN9"):
        raw=b'%11s %11d %11d %11d %11d '%(b'k8',0,0,4,1)
        compressed=b'compressed\n'+raw
        for cmd in ("img","toico"):
            original=pathlib.Path(os.environ["PLAN9"])/"bin"/cmd
            ported=pathlib.Path(sys.argv[1])
            if cmd=="toico":
                ported=pathlib.Path(os.getenv("TOICO",ported.with_name("toico")))
            def run(exe,args,blob):
                p=subprocess.run([cmd,*args],executable=exe,input=blob,capture_output=True,timeout=8)
                return p.returncode,p.stdout,p.stderr
            def compare(args,blob):
                expected=run(original,args,blob)
                assert expected[0]==1 and expected[2], expected
                actual=run(ported,args,blob)
                assert actual==expected, (cmd,args,expected,actual)
            for blob in [b"",raw[:20],raw+b"x",raw.replace(b"k8",b"qq"),
                         b"         k8           5           0           4           1 ",
                         compressed,compressed+b"          2           1 ",
                         compressed+b"          1           0 ",
                         compressed+b"          1           2 x",
                         b"         k8           0           0        1000          70 "+bytes(65002)]:
                path.write_bytes(blob)
                compare([path],b"")
                compare([],blob)
            compare([tmp],b"")
            if cmd=="toico":
                compare([path.with_name("missing")],b"")
PY
