#!/bin/sh
# Exercise a private X server. No physical display or user input is needed.
set -eu
tmp=$(mktemp -d)
server=
trap 'if test -n "$server"; then kill "$server" 2>/dev/null || :; wait "$server" || :; fi; rm -f "$tmp/probe" "$tmp/probe.c" "$tmp/auth"; rmdir "$tmp"' EXIT
export DISPLAY=:$((100 + $$ % 4000)) XAUTHORITY="$tmp/auth"
touch "$XAUTHORITY"
xauth add "$DISPLAY" . "$(openssl rand -hex 16)"
Xvfb "$DISPLAY" -screen 0 640x480x24 -noreset -nolisten tcp -auth "$XAUTHORITY" &
server=$!
cat >"$tmp/probe.c" <<'C'
#include <X11/Xlib.h>
#include <X11/Xutil.h>
#include <X11/extensions/Xfixes.h>
#include <string.h>
#include <stdlib.h>
#include <unistd.h>
#include <stdio.h>
int main(int argc, char **argv){ int acme=argc>1; int faces=argc>1 && !strcmp(argv[1],"faces"); int step=0;
    if(getenv("TERM_PROBE_ARGS")){
        FILE *f=fopen(getenv("TERM_PROBE_ARGS"),"w");
        if(!f || !isatty(0)) return 23;
        for(int i=0;i<argc;i++) fprintf(f,"%s\n",argv[i]);
        return fclose(f)!=0;
    }
    Display *d=XOpenDisplay(0);
    if(!d) return 1;
    if(argc==2 && !strcmp(argv[1],"ready")) { XCloseDisplay(d); return 0; }
    Window root=DefaultRootWindow(d), parent, *wins;
    unsigned n;
    for(int i=0;i<100;i++){
        XQueryTree(d,root,&root,&parent,&wins,&n);
        // Replacing a selection may also create a hidden clipboard owner.
        for(unsigned j=0;j<n;j++){
            Window w=wins[j];
            XWindowAttributes attr;
            if(!XGetWindowAttributes(d,w,&attr) || attr.map_state!=IsViewable) continue;
            char *s=0;
            XFetchName(d,w,&s);
            if(argc>1 && !strcmp(argv[1],"cursor") && s && !strcmp(s,"Zig test")){
                XWarpPointer(d,None,w,0,0,0,0,18,19);
                XSync(d,False);
                XFixesCursorImage *c=XFixesGetCursorImage(d);
                if(!c || c->width!=32 || c->height!=32 || c->xhot!=6 || c->yhot!=4) return 4;
                if((unsigned)c->pixels[0]!=0xff000000 || (unsigned)c->pixels[2]!=0xffffffff || c->pixels[4]) return 5;
                XFree(c);
                return 0;
            }
            if(argc==2 && !strcmp(argv[1],"acmebox") && s && !strcmp(s,"acme")){
                XEvent e={0};
                e.xbutton.window=w; e.xbutton.x=5; e.xbutton.y=22;
                e.xbutton.type=ButtonPress; e.xbutton.button=2;
                XWarpPointer(d,None,w,0,0,0,0,5,22);
                XSendEvent(d,w,False,ButtonPressMask,&e);
                XSync(d,False);
                for(int held=1;held>=0;held--){
                    int matched=0;
                    for(int j=0;j<100&&!matched;j++){
                        XFixesCursorImage *c=XFixesGetCursorImage(d);
                        if(c){
                            int box=c->width==32 && c->height==32 && c->xhot==7 && c->yhot==7 &&
                                (unsigned)c->pixels[0]==0xffffffff && (unsigned)c->pixels[99]==0xff000000 && !c->pixels[7*32+7] && !c->pixels[16];
                            matched=box==held;
                            XFree(c);
                        }
                        if(!matched) usleep(20000);
                    }
                    if(!matched) return held?21:22;
                    if(held){
                        e.xbutton.type=ButtonRelease; e.xbutton.state=Button2Mask;
                        XSendEvent(d,w,False,ButtonReleaseMask,&e);
                        XSync(d,False);
                    }
                }
                return 0;
            }
            if(faces && s && !strncmp(s,"faces",5)){
                XEvent e={0};
                e.xkey.window=w;
                if(step==0 || (step==1 && strstr(s,"young")) || (step==2 && strstr(s,"old"))){
                    if(step==1){
                        e.xkey.type=KeyPress;
                        e.xkey.keycode=XKeysymToKeycode(d,'j');
                        XSendEvent(d,w,False,KeyPressMask,&e);
                    }
                    e.xbutton.x=5; e.xbutton.y=5;
                    e.xbutton.button=step==2?1:3;
                    e.xbutton.type=ButtonPress;
                    XSendEvent(d,w,False,ButtonPressMask,&e);
                    e.xbutton.type=ButtonRelease;
                    XSendEvent(d,w,False,ButtonReleaseMask,&e);
                    XSync(d,False);
                    step++;
                }else if(step==3 && !strcmp(s,"faces")){
                    XImage *im=XGetImage(d,w,0,0,54,84,AllPlanes,ZPixmap);
                    for(int y=0;y<84;y++) for(int x=0;x<54;x++)
                        if(XGetPixel(im,x,y)!=0xffffff) return 3;
                    XDestroyImage(im);
                    e.xkey.type=KeyPress;
                    e.xkey.keycode=XKeysymToKeycode(d,'q');
                    XSendEvent(d,w,False,KeyPressMask,&e);
                    XSync(d,False);
                    return 0;
                }
            }
            if(argc>1 && !strcmp(argv[1],"samwrite") && s && !strcmp(s,"sam")){
                XEvent e={0};
                e.xkey.type=KeyPress;
                e.xkey.window=w;
                for(const char *p="xs\033q\n";*p;p++){
                    e.xkey.state=*p=='s'?ControlMask:0;
                    e.xkey.keycode=XKeysymToKeycode(d,*p=='\n'?0xff0d:*p=='\033'?0xff1b:*p);
                    XSendEvent(d,w,False,KeyPressMask,&e);
                }
                XSync(d,False);
                return 0;
            }
            if(argc>1 && !strcmp(argv[1],"sam") && s && !strcmp(s,"sam")){
                XResizeWindow(d,w,530,420);
                XSync(d,False);
                XEvent e={0};
                e.xkey.type=KeyPress;
                e.xkey.window=w;
                /* Insert the middle character with Left in sam's command pane. */
                for(const char *p=",c\nac\001b\n.\nw\nq\n";*p;p++){
                    e.xkey.keycode=XKeysymToKeycode(d,*p=='\n'?0xff0d:*p==1?0xff51:*p);
                    XSendEvent(d,w,False,KeyPressMask,&e);
                }
                XSync(d,False);
                return 0;
            }
            if(argc>1 && (!strcmp(argv[1],"run") || !strcmp(argv[1],"filter") || !strcmp(argv[1],"addressed") || !strcmp(argv[1],"openlist") || !strcmp(argv[1],"closelist")) && s && !strcmp(s,"acme")){
                XEvent e={0};
                e.xkey.type=KeyPress;
                e.xkey.window=w;
                e.xkey.state=ControlMask;
                int openlist=!strcmp(argv[1],"openlist"), closelist=!strcmp(argv[1],"closelist");
                int edit=openlist || closelist || !strcmp(argv[1],"addressed");
                e.xkey.keycode=XKeysymToKeycode(d,edit?'g':'r');
                XSendEvent(d,w,False,KeyPressMask,&e);
                e.xkey.state=0;
                const char *script=openlist?"B <echo collected\n":closelist?"D <echo collected\n":edit?"1|wc -c\n":!strcmp(argv[1],"filter")?"|wc -c\n":"echo ready\n";
                for(const char *p=script;*p;p++){
                    e.xkey.state=(*p=='|' || *p=='<' || *p=='B' || *p=='D')?ShiftMask:0;
                    e.xkey.keycode=XKeysymToKeycode(d,*p=='\n'?0xff0d:*p=='<'?',':*p);
                    XSendEvent(d,w,False,KeyPressMask,&e);
                }
                XSync(d,False);
                return 0;
            }
            if(!faces && s && !strcmp(s,acme?"acme":"Zig test")){
                XImage *im=XGetImage(d,w,0,0,10,10,AllPlanes,ZPixmap);
                if(acme || (XGetPixel(im,5,5)==0xff0000 && XGetPixel(im,1,1)==0x0000ff)){
                    XEvent e={0};
                    e.xkey.type=KeyPress;
                    e.xkey.window=w;
                    if(acme && !strcmp(argv[1],"compose")){
                        // Compose a lower-case a via Alt and X0061.
                        e.xkey.keycode=XKeysymToKeycode(d,0xffe9);
                        XSendEvent(d,w,False,KeyPressMask,&e);
                        e.xkey.type=KeyRelease;
                        XSendEvent(d,w,False,KeyReleaseMask,&e);
                        e.xkey.type=KeyPress;
                        for(const char *p="x0061"; *p; p++){
                            e.xkey.state=*p=='x'?ShiftMask:0;
                            e.xkey.keycode=XKeysymToKeycode(d,*p);
                            XSendEvent(d,w,False,KeyPressMask,&e);
                        }
                        XSync(d,False);
                        return 0;
                    }
                    e.xkey.keycode=XKeysymToKeycode(d,'a');
                    if(argc<4) XSendEvent(d,w,False,KeyPressMask,&e);
                    if(acme && !strcmp(argv[1],"type")){ XSync(d,False); return 0; }
                    e.xbutton.type=ButtonPress;
                    e.xbutton.x=acme?atoi(argv[2]):4;
                    e.xbutton.y=argc>=4?atoi(argv[3]):acme?39:7;
                    int tag=argc>1 && !strcmp(argv[1],"tag");
                    int reverse=argc>1 && !strcmp(argv[1],"reverse");
                    e.xbutton.button=reverse || (acme && !strcmp(argv[1],"plumb"))?3:(acme && !tag && strcmp(argv[1],"focus"))?2:1;
                    if(reverse) e.xbutton.state=ShiftMask;
                    XSendEvent(d,w,False,ButtonPressMask,&e);
                    if(acme && !strcmp(argv[1],"sweep")){
                        XEvent drag=e;
                        drag.xmotion.type=MotionNotify;
                        drag.xmotion.x=350;
                        drag.xmotion.state=Button2Mask;
                        XSendEvent(d,w,False,PointerMotionMask,&drag);
                        e.xbutton.x=350;
                    }
                    if(acme){ e.xbutton.type=ButtonRelease; XSendEvent(d,w,False,ButtonReleaseMask,&e); }
                    if(reverse){
                        // Fixed/15 is 9 pixels wide. The third abc starts at
                        // column eight. Look places the mouse 4 pixels in.
                        XSync(d,False);
                        int rx,ry,x,y;
                        unsigned mask;
                        Window child,rt;
                        for(int wait=0;wait<100;wait++){
                            if(XQueryPointer(d,w,&rt,&child,&rx,&ry,&x,&y,&mask) && x==92 && y==61) break;
                            usleep(20000);
                        }
                        if(x!=92 || y!=61){
                            fprintf(stderr,"reverse search pointer at %d,%d instead of 92,61\n",x,y);
                            return 42;
                        }
                    }
                    if(tag || reverse){
                        e.xkey.type=KeyPress;
                        e.xkey.state=0;
                        e.xkey.keycode=XKeysymToKeycode(d,'z');
                        XSendEvent(d,w,False,KeyPressMask,&e);
                        if(tag){
                            // With -b, return focus to the body by clicking it.
                            e.xbutton.type=ButtonPress;
                            e.xbutton.x=60;
                            e.xbutton.y=140;
                            e.xbutton.button=1;
                            XSendEvent(d,w,False,ButtonPressMask,&e);
                            e.xbutton.type=ButtonRelease;
                            XSendEvent(d,w,False,ButtonReleaseMask,&e);
                        }
                    }
                    XSync(d,False);
                    return 0;
                }
                XDestroyImage(im);
            }
            if(s) XFree(s);
        }
        if(wins) XFree(wins);
        usleep(20000);
    }
    return 2;
}
C
cc -I/usr/X11R6/include "$tmp/probe.c" -L/usr/X11R6/lib -lX11 -lXfixes -o "$tmp/probe"
for attempt in 1 2 3 4 5; do
    kill -0 "$server"
    if "$tmp/probe" ready; then break; fi
    if test "$attempt" = 5; then exit 1; fi
    sleep 1
done
PLAN9_DISPLAY=x11 python3 - "${NINE:-zig-out/bin/9}" "$tmp/probe" <<'PY'
import subprocess,struct,sys,signal,os,tempfile,time
with tempfile.TemporaryDirectory() as root:
    target = os.path.join(root, "args")
    probe = os.path.abspath(sys.argv[2])
    env = dict(os.environ, SHELL=probe, TERM_PROBE_ARGS=target,
               PATH=os.path.dirname(probe) + os.pathsep + os.environ["PATH"])
    for args, expected in [([], ["-" + probe, "-i", "-l"]),
                           (["probe", "two words"], ["-probe", "two words"])]:
        subprocess.run([sys.argv[1], "9term", "-l", *args], env=env, check=True, timeout=8)
        with open(target) as f:
            actual = f.read().splitlines()
        assert actual == expected, (actual, expected)
        os.unlink(target)
signal.alarm(20)
p=subprocess.Popen([sys.argv[1],"devdraw"],stdin=subprocess.PIPE,stdout=subprocess.PIPE)
def size(s):
    return struct.pack(">I",len(s))+s
def send(tag,op,data=b''):
    p.stdin.write(struct.pack(">IBB",len(data)+6,tag,op)+data)
    p.stdin.flush()
def reply():
    n,=struct.unpack(">I",p.stdout.read(4))
    return p.stdout.read(n-4)
try:
    send(1,14,size(b"80x64")+size(b"Zig test"))
    assert reply()==bytes([1,15])
    shape=struct.pack(">ii",-3,-2)+bytes([0x40])+bytes(31)+bytes([0x80])+bytes(32)
    send(5,6,shape)
    assert reply()==bytes([5,7])
    subprocess.run([sys.argv[2],"cursor"],check=True)
    send(6,28,bytes(336)+b"\1")
    assert reply()==bytes([6,29])
    send(2,32)
    def window(i,rect,color):
        return b'b'+struct.pack("<IIBIB9I",i,1,0,0x68081828,0,*rect,*rect,color)
    pixels=b'A'+struct.pack("<IIIB",1,0,0,0)
    pixels+=window(1,(0,0,10,10),0x0000ffff)
    pixels+=window(2,(3,3,9,9),0xffffffff)
    pixels+=b'y'+struct.pack("<5I",2,3,3,9,9)+bytes([0,0,255,0])*36+b'v'
    send(4,22,size(pixels))
    assert reply()==bytes([4,23])+struct.pack(">I",len(pixels))
    subprocess.run([sys.argv[2]],check=True)
    assert reply()==bytes([2,33,0,0,0,97])
    send(3,2)
    # Moving the pointer for XFixes produces a motion event before the click.
    mouse=reply()
    if mouse[:14]==bytes([3,3])+struct.pack(">3I",18,19,0):
        send(3,2)
        mouse=reply()
    assert mouse[:14]==bytes([3,3])+struct.pack(">3I",4,7,1)
    p.stdin.close()
    assert p.wait()==0
finally:
    if p.poll() is None: p.kill()
    p.wait()
with tempfile.TemporaryDirectory() as root:
    os.environ["NAMESPACE"]=root
    os.environ["tabstop"]="5"
    scratch=root+"/sample"
    open(scratch,"w").close()
    # Use click focus so that 9P show and mouse movement cannot redirect typing.
    p=subprocess.Popen([sys.argv[1],"acme","-c1","-abrW","800x600","-f","/mnt/font/Fixed/15/font","-F","/mnt/font/Fixed/30a/font",scratch],env=dict(os.environ, PLAN9PORT_EXTENSIONS="1"))
    try:
        for _ in range(100):
            if os.path.exists(root+"/acme"): break
            time.sleep(.02)
        def ctl():
            return subprocess.check_output([sys.argv[1],"9p","read","acme/1/ctl"]).split()[6:8]
        assert ctl()==[b"/mnt/font/Fixed/15/font",b"45"]
        subprocess.run([sys.argv[2],"acmebox"],check=True)
        tag=subprocess.check_output([sys.argv[1],"9p","read","acme/1/tag"]).decode()
        # Type into both command bars before editing the file tag. No
        # keystrokes from either bar should leak into the file or its tag.
        for y in ("7","23","39"):
            subprocess.run([sys.argv[2],"tag","760",y],check=True)
        for _ in range(100):
            edited=subprocess.check_output([sys.argv[1],"9p","read","acme/1/tag"]).decode()
            if edited==tag+"z": break
            time.sleep(.02)
        assert edited==tag+"z",edited
        assert subprocess.check_output([sys.argv[1],"9p","read","acme/1/body"])==b""
        subprocess.run([sys.argv[1],"9p","write","acme/1/tag"],input=b" Font ",check=True)
        subprocess.run([sys.argv[2],"compose"],check=True)
        for _ in range(100):
            tag=subprocess.check_output([sys.argv[1],"9p","read","acme/1/tag"]).decode()
            if " Undo Put |" in tag: break
            time.sleep(.02)
        assert " Del Snarf Undo Put |" in tag,tag
        subprocess.run([sys.argv[2],"acme",str(16+9*tag.index("Font")+2),"39"],check=True)
        for _ in range(100):
            body=subprocess.check_output([sys.argv[1],"9p","read","acme/1/body"])
            if body==b"a" and ctl()==[b"/mnt/font/Fixed/30a/font",b"90"]: break
            time.sleep(.02)
        assert body==b"a",body
        assert ctl()==[b"/mnt/font/Fixed/30a/font",b"90"]
        # Opening event hides Undo and Put and changes tag coordinates.
        # Keep the reader open until the command has been handled.
        reader=subprocess.Popen([sys.argv[1],"9p","read","acme/1/event"],stdout=subprocess.PIPE)
        try:
            import select
            assert select.select([reader.stdout],[],[],4)[0]
            changes=os.read(reader.stdout.fileno(),512)
            assert changes.startswith(b"Ed") and b"\nEi" in changes,changes
            tag=subprocess.check_output([sys.argv[1],"9p","read","acme/1/tag"]).decode()
            assert "Undo Put |" not in tag
            pos=tag.index("Font")
            subprocess.run([sys.argv[1],"9p","write","acme/1/event"],
                           input=f"Mx{pos} {pos+4}\n".encode(),check=True)
            for _ in range(100):
                if ctl()==[b"/mnt/font/Fixed/15/font",b"45"]: break
                time.sleep(.02)
            assert ctl()==[b"/mnt/font/Fixed/15/font",b"45"]
        finally:
            reader.kill()
            reader.wait()
        # Shift-button 3 on the first word wraps to the last occurrence.
        subprocess.run([sys.argv[1],"9p","write","acme/1/body"],
                       input=b"bc abc abc",check=True)
        subprocess.run([sys.argv[2],"reverse","18","50"],check=True)
        for _ in range(100):
            body=subprocess.check_output([sys.argv[1],"9p","read","acme/1/body"])
            if body==b"abc abc z": break
            time.sleep(.02)
        assert body==b"abc abc z",body
        subprocess.run([sys.argv[1],"9p","write","acme/1/ctl"],
                       input=b"font /mnt/font/Fixed/24/font\n",check=True)
        custom,tab=ctl()
        assert custom==b"/mnt/font/Fixed/24/font" and int(tab)>45,(custom,tab)
        # Creation focuses the new window. Select the first file again
        # to verify a later show does not redirect typing.
        target=subprocess.check_output([sys.argv[1],"9p","read","acme/new/ctl"]).split()[0].decode()
        path="acme/"+target+"/"
        subprocess.run([sys.argv[2],"focus","370","55"],check=True)
        time.sleep(.2)
        lines=b"test\n"*200
        for leaf,data in (("body",lines),("addr",b"200"),("ctl",b"dot=addr\nshow\n")):
            subprocess.run([sys.argv[1],"9p","write",path+leaf],input=data,check=True)
        subprocess.run([sys.argv[2],"type"],check=True)
        for _ in range(100):
            first=subprocess.check_output([sys.argv[1],"9p","read","acme/1/body"])
            if first==b"abc abc za": break
            time.sleep(.02)
        assert first==b"abc abc za",first
        assert subprocess.check_output([sys.argv[1],"9p","read",path+"body"])==lines
        subprocess.run([sys.argv[2],"focus","20","450"],check=True)
        time.sleep(.2)
        for leaf,data in (("addr",b"200"),("ctl",b"dot=addr\nshow\n")):
            subprocess.run([sys.argv[1],"9p","write",path+leaf],input=data,check=True)
        subprocess.run([sys.argv[2],"type"],check=True)
        for _ in range(100):
            body=subprocess.check_output([sys.argv[1],"9p","read",path+"body"])
            if body==lines[:-5]+b"a": break
            time.sleep(.02)
        assert body==lines[:-5]+b"a",body[-40:]
        # Exercise the explicit Run prompt via keyboard. Inspect the
        # result from the private 9P service, as an Acme client would.
        subprocess.run([sys.argv[2],"run"],check=True)
        for _ in range(200):
            index=subprocess.check_output([sys.argv[1],"9p","read","acme/index"])
            result=next((r.split()[0].decode() for r in index.splitlines() if b"+Errors" in r),None)
            if result: break
            time.sleep(.02)
        assert result,index
        output=subprocess.check_output([sys.argv[1],"9p","read","acme/"+result+"/body"])
        assert output==b"ready\n",output
        # Creating +Errors takes click-to-type focus. Return to the client.
        subprocess.run([sys.argv[2],"focus","20","120"],check=True)
        time.sleep(.2)
        # Drive a real selection pipe through the command entry field.
        # Supply enough input to fill the child process's pipe buffer.
        data=b"abc\n"*50000
        for leaf,part in (("addr",b","),("data",data),("addr",b","),("ctl",b"dot=addr\nshow\n")):
            subprocess.run([sys.argv[1],"9p","write",path+leaf],input=part,check=True)
        subprocess.run([sys.argv[2],"filter"],check=True)
        for _ in range(150):
            output=subprocess.check_output([sys.argv[1],"9p","read",path+"body"])
            if output.strip()==b"200000": break
            time.sleep(.03)
        assert output.strip()==b"200000",output[:40]
        # Confirm a top-level Edit filter and replace only the first line.
        for leaf,part in (("addr",b","),("data","λ\ntail".encode()),("addr",b"$"),("ctl",b"dot=addr\nshow\n")):
            subprocess.run([sys.argv[1],"9p","write",path+leaf],input=part,check=True)
        subprocess.run([sys.argv[2],"addressed"],check=True)
        for _ in range(150):
            output=subprocess.check_output([sys.argv[1],"9p","read",path+"body"])
            if output.strip()==b"3\ntail": break
            time.sleep(.03)
        assert output.strip()==b"3\ntail",output[:40]
        # A middle-button Zerox creates a separate 9P window over the
        # same text. Closing one dirty view must leave the other intact.
        def windows():
            # index includes one row per document. The service directory
            # lists every open view, including additional Zerox windows.
            names=subprocess.check_output([sys.argv[1],"9p","ls","acme/"]).decode().splitlines()
            return {s.rstrip("/") for s in names if s.rstrip("/").isdigit()}
        before=windows()
        subprocess.run([sys.argv[1],"9p","write",path+"ctl"],input=b"show\n",check=True)
        x=16+9*len("New Cut Paste Snarf Sort ")+2
        subprocess.run([sys.argv[2],"acme",str(x),"23"],check=True)
        for _ in range(100):
            added=windows()-before
            if added: break
            time.sleep(.02)
        assert len(added)==1,added
        peer="acme/"+added.pop()+"/"
        assert subprocess.check_output([sys.argv[1],"9p","read",peer+"body"])==output
        subprocess.run([sys.argv[1],"9p","write",peer+"body"],input=b"shared",check=True)
        subprocess.run([sys.argv[1],"9p","write",peer+"ctl"],input=b"del\n",check=True)
        assert subprocess.check_output([sys.argv[1],"9p","read",path+"body"])==output+b"shared"
        # Exercise the Edit prompt, process capture and root file list together.
        with open(root+"/collected","wb") as f: f.write(b"opened")
        subprocess.run([sys.argv[1],"9p","write","acme/1/ctl"],input=b"show\n",check=True)
        before=windows()
        subprocess.run([sys.argv[2],"focus","20","72"],check=True)
        subprocess.run([sys.argv[2],"openlist"],check=True)
        for _ in range(150):
            added=windows()-before
            if added: break
            time.sleep(.02)
        assert len(added)==1,subprocess.check_output([sys.argv[1],"9p","read","acme/index"])
        opened="acme/"+added.pop()+"/body"
        assert subprocess.check_output([sys.argv[1],"9p","read",opened])==b"opened"
        subprocess.run([sys.argv[2],"closelist"],check=True)
        for _ in range(150):
            if windows()==before: break
            time.sleep(.02)
        assert windows()==before,windows()
        with open(root+"/collected","rb") as f: assert f.read()==b"opened"
    finally:
        p.terminate()
        p.wait()
    path=root+"/mbox"
    with open(path, "w") as f:
        for name in ("old","young"):
            f.write(f"From {name} Tue Jan  2 10:00:00 2024\nFrom: {name}@example.org\nSubject: note\n\nTest\n")
    p=subprocess.Popen([sys.argv[1],"faces","-h","-m",path,"-W","54x84"])
    try:
        subprocess.run([sys.argv[2],"faces"],check=True)
        assert p.wait(timeout=3)==0
    finally:
        if p.poll() is None: p.kill()
        p.wait()

with tempfile.TemporaryDirectory() as root:
    os.environ["NAMESPACE"]=root
    path=root+"/sample"
    with open(path,"w") as f: f.write("before")
    p=subprocess.Popen([sys.argv[1],"sam",path])
    try:
        subprocess.run([sys.argv[2],"sam"],check=True)
        assert p.wait(timeout=5)==0
        with open(path) as f: assert f.read()=="abc\n"
    finally:
        if p.poll() is None: p.kill()
        p.wait()
    other=root+"/Unicode λ"
    with open(other,"w") as f: f.write("first\nsecond\nthird\n")
    p=subprocess.Popen([sys.argv[1],"sam",path])
    waiter=None
    try:
        for _ in range(100):
            if os.path.exists(root+"/sam.open"): break
            time.sleep(.02)
        assert os.path.exists(root+"/sam.open")
        subprocess.run([sys.argv[1],"B","+1",path],check=True)
        waiter=subprocess.Popen([sys.argv[1],"E","+2",other],stdout=subprocess.PIPE)
        assert waiter.stdout.readline().startswith(b"editing ")
        time.sleep(.2)
        subprocess.run([sys.argv[2],"samwrite"],check=True)
        assert p.wait(timeout=5)==0
        assert waiter.wait(timeout=3)==0
        assert not os.path.exists(root+"/sam.open")
        with open(path) as f: assert f.read()=="abc\n"
        with open(other) as f: assert f.read()=="first\nxthird\n"
    finally:
        for child in (p,waiter):
            if child is None: continue
            if child.poll() is None: child.kill()
            child.wait()
with tempfile.TemporaryDirectory() as root:
    os.environ["NAMESPACE"]=root
    sample=root+"/sample"
    with open(sample,"w") as f: f.write("echo middle\n")
    p=subprocess.Popen([sys.argv[1],"acme","-c1","-W","800x600","-f","/mnt/font/Fixed/15/font",sample])
    def read_acme(leaf):
        return subprocess.check_output([sys.argv[1],"9p","read","acme/"+leaf])
    try:
        for _ in range(100):
            if os.path.exists(root+"/acme"): break
            time.sleep(.02)
        assert read_acme("1/body")==b"echo middle\n"
        # A 9P reply carrying the same selection cannot run the command.
        subprocess.run([sys.argv[1],"9p","write","acme/1/event"],input=b"MX0 11\n",check=True)
        time.sleep(.25)
        assert b"+Errors" not in read_acme("index")
        subprocess.run([sys.argv[2],"sweep","17","51"],check=True)
        for _ in range(200):
            index=read_acme("index")
            result=next((r.split()[0].decode() for r in index.splitlines() if b"+Errors" in r),None)
            if result: break
            time.sleep(.02)
        assert result,index
        assert read_acme(result+"/body")==b"middle\n"
    finally:
        if p.poll() is None: p.kill()
        p.wait()
with tempfile.TemporaryDirectory() as root:
    # Only route clicks to Acme itself. No command or external resource
    # is involved, even when the workstation has its own plumbing rules.
    os.environ["NAMESPACE"]=root
    with open(root+"/sample","w") as f: f.write("αb!c, xx\nsecond\n")
    with open(root+"/bee","w") as f: f.write("bee\n")
    rules=root+"/rules"
    with open(rules,"w") as f:
        f.write("src is acme\nattr add action=showdata filename=clicked\nplumb to edit\n\ntype is text\nplumb to edit\n")
    def waitfor(condition):
        for _ in range(200):
            if condition(): return
            time.sleep(.025)
        raise AssertionError("Acme plumbing timed out")
    nine=sys.argv[1]
    plumber=subprocess.Popen([nine,"plumber","-f","-p",rules])
    p=None
    try:
        waitfor(lambda: os.path.exists(root+"/plumb"))
        p=subprocess.Popen([nine,"acme","-c1","-W","800x600","-f","/mnt/font/Fixed/15/font",root+"/sample"])
        waitfor(lambda: os.path.exists(root+"/acme"))
        def addressed():
            return subprocess.run([nine,"plumb","-d","edit","-a","addr=2",root+"/sample"],stderr=subprocess.PIPE,timeout=4).returncode==0
        waitfor(addressed)
        waitfor(lambda: read_acme("1/rdsel")==b"second\n")
        subprocess.run([sys.argv[2],"plumb","30","54"],check=True)
        waitfor(lambda: (root+"/clicked ").encode() in read_acme("index"))
        assert read_acme("2/body")=="αb!c,".encode()
        subprocess.run([nine,"B",root+"/bee"],check=True,timeout=4)
        waitfor(lambda: (root+"/bee ").encode() in read_acme("index"))
        assert read_acme("3/body")==b"bee\n"
        subprocess.run([nine,"plumb","-d","edit","-w",root,"-i"],input=b"large"*2000,check=True,timeout=4)
        waitfor(lambda: (root+"/Untitled-1 ").encode() in read_acme("index"))
        assert read_acme("4/body")==b"large"*2000
        subprocess.run([sys.argv[2],"acme","241","7"],check=True)
        assert p.wait(timeout=5)==0
    finally:
        for child in (p,plumber):
            if child is None: continue
            if child.poll() is None: child.kill()
            child.wait()
PY
sh "$(dirname "$0")/netfiles-acme.sh" "$(dirname "${NINE:-zig-out/bin/9}")" "$tmp/probe"
