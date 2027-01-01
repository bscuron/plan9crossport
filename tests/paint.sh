#!/bin/sh
# Exercise a private X server. No physical display or user input is needed.
set -eu
tmp=$(mktemp -d)
server=
trap 'if test -n "$server"; then kill "$server" 2>/dev/null || :; wait "$server" || :; fi; rm -f "$tmp/probe" "$tmp/probe.c" "$tmp/auth"; rmdir "$tmp"' EXIT
export DISPLAY=:$((5000 + $$ % 3000)) XAUTHORITY="$tmp/auth"
touch "$XAUTHORITY"
xauth add "$DISPLAY" . "$(openssl rand -hex 16)"
Xvfb "$DISPLAY" -screen 0 800x600x24 -nolisten tcp -auth "$XAUTHORITY" &
server=$!
cat >"$tmp/probe.c" <<'C'
#include <X11/Xlib.h>
#include <X11/Xutil.h>
#include <string.h>
#include <unistd.h>
static void key(Display *d, Window w, KeySym sym) {
    XEvent e = {0};
    e.xkey.type = KeyPress;
    e.xkey.window = w;
    e.xkey.keycode = XKeysymToKeycode(d, sym);
    if(sym=='|' || sym=='<' || sym=='>'){
        int count;
        KeySym *mapping=XGetKeyboardMapping(d,e.xkey.keycode,1,&count);
        if(count>1 && mapping[0]!=sym && mapping[1]==sym) e.xkey.state=ShiftMask;
        XFree(mapping);
    }
    XSendEvent(d,w,False,KeyPressMask,&e);
}
static void menu(Display *d,Window w,int button,int row){
    XEvent e={0};
    e.xbutton.type=ButtonPress;
    e.xbutton.button=button;
    e.xbutton.window=w;
    e.xbutton.x=60;
    e.xbutton.y=20;
    XSendEvent(d,w,False,ButtonPressMask,&e);
    e.xbutton.type=ButtonRelease;
    e.xbutton.y+=18*row;
    XSendEvent(d,w,False,ButtonReleaseMask,&e);
}
static void click(Display *d, Window w, int x, int y) {
    XEvent e = {0};
    e.xbutton.type = ButtonPress;
    e.xbutton.window = w;
    e.xbutton.button = 1;
    e.xbutton.x = x;
    e.xbutton.y = y;
    XSendEvent(d,w,False,ButtonPressMask,&e);
    e.xbutton.type = ButtonRelease;
    XSendEvent(d,w,False,ButtonReleaseMask,&e);
}
static int plotcheck(Display *d,Window w){
    for(int frame=0;frame<2;frame++){
        int ready=0;
        for(int i=0;i<80;i++){
            XImage *im=XGetImage(d,w,50,50,1,1,AllPlanes,ZPixmap);
            ready=XGetPixel(im,0,0)==(frame ? 0x0000ff:0xff0000);
            XDestroyImage(im);
            if(ready) break;
            usleep(25000);
        }
        if(!ready) return 1;
        key(d,w,0xff0d);
        XSync(d,False);
    }
    return 0;
}
static int livejpg(Display *d,Window w,int second){
    for(int i=0;i<100;i++){
        /* jpg -W leaves the pair of 1-pixel fields at the upper left. */
        XImage *im=XGetImage(d,w,0,0,2,2,AllPlanes,ZPixmap);
        unsigned long value=second ? 0x707070:0x909090;
        int ok=XGetPixel(im,0,0)==value && XGetPixel(im,0,1)==value &&
            XGetPixel(im,1,0)==0xffffff;
        XDestroyImage(im);
        if(ok){
            if(second) key(d,w,'q');
            XSync(d,False);
            return 0;
        }
        usleep(25000);
    }
    return 1;
}
static int liveplot(Display *d, Window w, int idle){
    if(!idle){
        for(int stage=0;stage<2;stage++){
            if(stage){
                XResizeWindow(d,w,280,200);
                XSync(d,False);
            }
            int ok=0;
            for(int i=0;i<80;i++){
                XImage *im=XGetImage(d,w,stage ? 140:50,stage ? 100:50,1,1,AllPlanes,ZPixmap);
                ok=XGetPixel(im,0,0)==0xff0000;
                XDestroyImage(im);
                if(ok) break;
                usleep(25000);
            }
            if(!ok) return 1;
        }
    }
    key(d,w,'q');
    XSync(d,False);
    return 0;
}
static int liveproof(Display *d,Window w,int second){
    for(int i=0;i<100;i++){
        XImage *im=XGetImage(d,w,0,0,20,30,AllPlanes,ZPixmap);
        int ok=XGetPixel(im,5,second ? 20:10)==0 && XGetPixel(im,5,second ? 10:20)==0xffffff;
        XDestroyImage(im);
        if(ok){
            key(d,w,second ? 'q':0xff0d);
            XSync(d,False);
            return 0;
        }
        usleep(25000);
    }
    return 1;
}
static int proofcheck(Display *d,Window w){
    key(d,w,'p');
    key(d,w,'7');
    key(d,w,0xff0d);
    key(d,w,'/');
    key(d,w,'2');
    key(d,w,0xff0d);
    XSync(d,False);
    for(int i=0;i<100;i++){
        XImage *im=XGetImage(d,w,0,0,410,30,AllPlanes,ZPixmap);
        int ok=XGetPixel(im,5,10)==0 && XGetPixel(im,390,20)==0 && XGetPixel(im,390,10)==0xffffff;
        XDestroyImage(im);
        if(ok){
            menu(d,w,3,1);
            key(d,w,'q');
            XSync(d,False);
            return 0;
        }
        usleep(25000);
    }
    return 1;
}
static int pagecopy(Display *d,Window w,int x,int y){
    XEvent e={0};
    menu(d,w,2,1);
    e.xbutton.type=ButtonPress;
    e.xbutton.window=w;
    e.xbutton.button=2;
    e.xbutton.x=x-5;
    e.xbutton.y=y-5;
    XSendEvent(d,w,False,ButtonPressMask,&e);
    e.xbutton.type=ButtonRelease;
    e.xbutton.x=x+5;
    e.xbutton.y=y+5;
    XSendEvent(d,w,False,ButtonReleaseMask,&e);
    XSync(d,False);
    int zoomed=0;
    for(int i=0;i<80;i++){
        XImage *im=XGetImage(d,w,x+15,y,1,1,AllPlanes,ZPixmap);
        zoomed=XGetPixel(im,0,0)==0x68372b;
        XDestroyImage(im);
        if(zoomed) break;
        usleep(25000);
    }
    if(!zoomed) return 0;
    key(d,w,'x');
    XSync(d,False);
    for(int i=0;i<80;i++){
        Window root=DefaultRootWindow(d), parent, *wins;
        unsigned n;
        XQueryTree(d,root,&root,&parent,&wins,&n);
        for(unsigned j=0;j<n;j++){
            if(wins[j]==w) continue;
            char *name=0;
            XFetchName(d,wins[j],&name);
            if(name && !strcmp(name,"page")){
                key(d,wins[j],'q');
                XSync(d,False);
                return 1;
            }
        }
        if(wins) XFree(wins);
        usleep(25000);
    }
    return 0;
}
int main(int argc, char **argv){
    Display *d=XOpenDisplay(0);
    if(!d) return 1;
    Window root=DefaultRootWindow(d), parent, *wins;
    unsigned n;
    for(int i=0;i<100;i++){
        XQueryTree(d,root,&root,&parent,&wins,&n);
        if(n){
            Window w=wins[0];
            char *s=0;
            XFetchName(d,w,&s);
            if(s && argc==2 && !strcmp(s,"9term")){
                XResizeWindow(d,w,500,420);
                XSync(d,False);
                usleep(200000);
                key(d,w,'a');
                key(d,w,'c');
                key(d,w,0xff51);
                key(d,w,'b');
                XEvent e={0};
                e.xbutton.type=ButtonPress;
                e.xbutton.window=w;
                e.xbutton.button=1;
                e.xbutton.state=ControlMask;
                e.xbutton.x=100;
                e.xbutton.y=60;
                XSendEvent(d,w,False,ButtonPressMask,&e);
                // libdraw returns the item highlighted while B2 is held.
                // Drive the pointer into Paste before releasing Ctrl+B1.
                e.xmotion.type=MotionNotify;
                e.xmotion.state=ControlMask|Button1Mask;
                e.xmotion.y=82;
                XSendEvent(d,w,False,PointerMotionMask,&e);
                e.xbutton.type=ButtonRelease;
                e.xbutton.button=1;
                e.xbutton.state=Button1Mask;
                XSendEvent(d,w,False,ButtonReleaseMask,&e);
                XSync(d,False);
                usleep(200000);
                key(d,w,0xff53);
                e.xbutton.type=ButtonPress;
                e.xbutton.x=17;
                e.xbutton.y=6;
                e.xbutton.state=0;
                XSendEvent(d,w,False,ButtonPressMask,&e);
                e.xmotion.type=MotionNotify;
                e.xmotion.state=Button1Mask;
                e.xmotion.x=26;
                XSendEvent(d,w,False,PointerMotionMask,&e);
                for(unsigned b=2;b<=3;b++){
                    e.xbutton.type=ButtonPress;
                    e.xbutton.button=b;
                    e.xbutton.state=Button1Mask;
                    XSendEvent(d,w,False,ButtonPressMask,&e);
                    e.xbutton.type=ButtonRelease;
                    e.xbutton.state=Button1Mask|(b==2?Button2Mask:Button3Mask);
                    XSendEvent(d,w,False,ButtonReleaseMask,&e);
                    XSync(d,False);
                    usleep(100000);
                }
                e.xbutton.button=1;
                e.xbutton.state=Button1Mask;
                XSendEvent(d,w,False,ButtonReleaseMask,&e);
                key(d,w,0xff53);
                key(d,w,0xff53);
                key(d,w,0xff53);
                key(d,w,0xff0d);
                XSync(d,False);
                return 0;
            }
            if(s && argc==3 && !strcmp(s,"jpg")) return livejpg(d,w,!strcmp(argv[2],"second"));
            if(s && argc==3 && !strcmp(s,"plot")) return liveplot(d,w,!strcmp(argv[2],"idle"));
            if(s && argc==2 && !strcmp(s,"plot")) return plotcheck(d,w);
            if(s && argc==3 && !strcmp(s,"proof")) return liveproof(d,w,!strcmp(argv[2],"second"));
            if(s && argc==2 && !strcmp(s,"proof")) return proofcheck(d,w);
            if(s && argc==2 && !strcmp(s,"ico")){
                menu(d,w,3,0);
                menu(d,w,3,0);
                menu(d,w,3,1);
                menu(d,w,3,0);
                menu(d,w,3,2);
                XSync(d,False);
                return 0;
            }
            if(s && argc==2 && !strcmp(s,argv[1])){
                XWindowAttributes a;
                XGetWindowAttributes(d,w,&a);
                int centered=!strcmp(s,"page");
                XImage *im=XGetImage(d,w,centered ? a.width/2 : 0,centered ? a.height/2 : 0,1,1,AllPlanes,ZPixmap);
                unsigned long pixel=XGetPixel(im,0,0);
                XDestroyImage(im);
                if(pixel==(!strcmp(s,"gif") ? 0xff0000 : 0x68372b)){
                    if(!strcmp(s,"page")){
                        if(!pagecopy(d,w,a.width/2,a.height/2)) return 2;
                        menu(d,w,3,1);
                        menu(d,w,2,3);
                        key(d,w,'w');
                        key(d,w,'r');
                        key(d,w,'2');
                        key(d,w,0xff0d);
                        key(d,w,'d');
                    }
                    key(d,w,'n');
                    key(d,w,'p');
                    key(d,w,'q');
                    XSync(d,False);
                    return 0;
                }
            }
            if(s && !strcmp(s,"paint")){
                XResizeWindow(d,w,740,560);
                XSync(d,False);
                key(d,w,'f');
                click(d,w,450,300);
                key(d,w,'u');
                click(d,w,81,550);
                key(d,w,'0');
                click(d,w,450,300);
                const char *commands[]={">cat > filtered","c","<cat filtered","|cat"};
                for(int i=0;i<4;i++){
                    for(const char *p=commands[i];*p;p++) key(d,w,*p);
                    if(i!=1) key(d,w,0xff0d);
                }
                key(d,w,'w');
                key(d,w,0xff0d);
                key(d,w,'q');
                key(d,w,0xff0d);
                XSync(d,False);
                return 0;
            }
            if(s) XFree(s);
        }
        if(wins) XFree(wins);
        usleep(20000);
    }
    return 2;
}
C
cc -I/usr/X11R6/include "$tmp/probe.c" -L/usr/X11R6/lib -lX11 -o "$tmp/probe"
kill -0 "$server"
PLAN9_DISPLAY=x11 python3 - "${NINE:-zig-out/bin/9}" "$tmp/probe" <<'PY'
import subprocess,sys,tempfile,time,os
with tempfile.TemporaryDirectory() as tmp:
    path=tmp+'/canvas'
    def pic(center):
        data='P3\n3 1\n255\n255 255 255 '+center+' 255 255 255\n'
        return subprocess.check_output([sys.argv[1],"ppm","-3"],input=data.encode())
    with open(path,'wb') as f:
        f.write(pic('255 255 255'))
    p=subprocess.Popen([os.path.abspath(sys.argv[1]),"paint",path],cwd=tmp)
    try:
        subprocess.run([sys.argv[2]],check=True,timeout=5)
        assert p.wait(timeout=10)==0
    finally:
        if p.poll() is None: p.kill()
        p.wait()
    assert open(path,'rb').read()==pic('104 55 43')
    assert open(tmp+'/filtered','rb').read()==open(path,'rb').read()
    ppm=tmp+'/test.ppm'
    with open(ppm,'wb') as f:
        f.write(b'P3\n1 1\n255\n104 55 43\n')
    gif=tmp+'/test.gif'
    with open(gif,'wb') as f:
        f.write(b'GIF89a\x01\x00\x01\x00\x80\x00\x00\xff\xff\xff\xff\x00\x00')
        for pixel in [0x44,0x4c]:
            f.write(b'\x21\xf9\x04\x00\x0a\x00\x00\x00')
            f.write(b'\x2c\x00\x00\x00\x00\x01\x00\x01\x00\x00\x02\x02')
            f.write(bytes([pixel,1,0]))
        f.write(b'\x3b')
    import os
    icon=tmp+'/test.ico'
    image=subprocess.check_output([sys.argv[1],"ppm","-3"],input=b'P6\n64 64\n255\n'+bytes([104,55,43])*4096)
    with open(icon,'wb') as f:
        subprocess.run([sys.argv[1],"toico"],input=image,stdout=f,check=True)
    proof=tmp+'/test.tr'
    with open(proof,'wb') as f:
        f.write(b'x res 720 1 1\np1\nH0\nV240\nDl 480 0\np7\nH0\nV480\nDl 480 0\np9\n')
    plot=tmp+'/test.plot'
    instructions=b'co red\ndi .5 .5 .4\npause\nco blue\ndi .5 .5 .4\n'
    with open(plot,'wb') as f:
        f.write(instructions)
    import socket
    run=[sys.argv[1],"plot","-W","100x100"]
    env=dict(os.environ,NAMESPACE=tmp,PLAN9_DISPLAY="")
    expected=subprocess.check_output(run+[plot],env=env,stdin=subprocess.DEVNULL)
    assert expected.count(b'compressed\n')==2
    p=subprocess.Popen(run+["-s"],env=env,stdin=subprocess.DEVNULL,stdout=subprocess.PIPE)
    try:
        for _ in range(100):
            if os.path.exists(tmp+'/plot'): break
            time.sleep(.02)
        with socket.socket(socket.AF_UNIX) as s:
            s.connect(tmp+'/plot')
            # A live producer can wait for the first pause frame without
            # finishing the program or closing its namespace connection.
            import select
            s.sendall(instructions.split(b'co blue')[0])
            assert select.select([p.stdout],[],[],4)[0], "plot buffered the first frame until EOF"
            first=os.read(p.stdout.fileno(),4096)
            assert first.startswith(b'compressed\n')
            s.sendall(b'co blue'+instructions.split(b'co blue')[1])
        data,_=p.communicate(timeout=4)
        assert p.returncode==0 and first+data==expected and not os.path.exists(tmp+'/plot')
    finally:
        if p.poll() is None: p.kill()
        p.wait()
    # A page header finishes the previous sheet while proof's input
    # remains open. Split one drawing command across the two pipe writes.
    program=open(proof,"rb").read()
    command=[sys.argv[1],"proof","-m.3"]
    expected=subprocess.check_output(command+[proof],env=env)
    with open(tmp+"/alternate.map","w") as f: f.write("# override\n")
    p=subprocess.Popen(command+["-F",tmp,"-M","alternate.map","-t"],env=env,stdin=subprocess.PIPE,stdout=subprocess.PIPE)
    try:
        split=program.index(b"V480")+2
        p.stdin.write(program[:split])
        p.stdin.flush()
        assert select.select([p.stdout],[],[],4)[0], "proof did not emit the first sheet"
        first=os.read(p.stdout.fileno(),4096)
        assert first.startswith(b"compressed\n")
        rest,_=p.communicate(program[split:],timeout=4)
        assert p.returncode==0 and first+rest==expected
    finally:
        if p.poll() is None: p.kill()
        p.wait()
    # Request the next page before its header arrives, then quit from
    # the second page with the writer still open on a partial command.
    p=subprocess.Popen(command,env=dict(env,PLAN9_DISPLAY="x11"),stdin=subprocess.PIPE)
    try:
        first,second=program.split(b"p7\n")
        p.stdin.write(first)
        p.stdin.flush()
        subprocess.run([sys.argv[2],"proof","first"],check=True,timeout=5)
        time.sleep(.1)
        p.stdin.write(b"p7\n"+second.split(b"p9")[0]+b"H")
        p.stdin.flush()
        subprocess.run([sys.argv[2],"proof","second"],check=True,timeout=5)
        assert p.wait(timeout=4)==0
    finally:
        p.stdin.close()
        if p.poll() is None: p.kill()
        p.wait()
    # Two single-pixel JPEG field pairs. APP1 contains a false EOI, while
    # the actual scan samples differ in the sign of their DC coefficient.
    counts=b"\x01"+bytes(15)
    head=(b"\xff\xd8\xff\xe1\x00\x05\xff\xd9!\xff\xdb\x00\x43\x00"+b"\x01"*64+
        b"\xff\xc0\x00\x0b\x08\x00\x01\x00\x01\x01\x01\x11\x00"+
        b"\xff\xc4\x00\x26\x00"+counts+b"\x08\x10"+counts+b"\x00"+
        b"\xff\xda\x00\x08\x01\x01\x00\x00\x3f\x00")
    bright=(head+b"\x40\x3f\xff\xd9")*2
    dark=(head+b"\x3f\xbf\xff\xd9")*2
    p=subprocess.Popen([sys.argv[1],"jpg","-F9k"],stdin=subprocess.PIPE,stdout=subprocess.PIPE)
    try:
        p.stdin.write(bright)
        p.stdin.flush()
        assert select.select([p.stdout],[],[],4)[0], "jpg -F buffered fields until EOF"
        first=os.read(p.stdout.fileno(),4096)
        assert len(first)==62 and first[60:]==bytes([144,144])
        rest,_=p.communicate(dark,timeout=4)
        assert p.returncode==0 and rest==first[:60]+bytes([112,112])
    finally:
        if p.poll() is None: p.kill()
        p.wait()
    p=subprocess.Popen([sys.argv[1],"jpg","-F","-W","100x100"],stdin=subprocess.PIPE)
    try:
        for payload,step in [(bright,"first"),(dark+head,"second")]:
            p.stdin.write(payload)
            p.stdin.flush()
            subprocess.run([sys.argv[2],"jpg",step],check=True,timeout=5)
        assert p.wait(timeout=4)==0
    finally:
        p.stdin.close()
        if p.poll() is None: p.kill()
        p.wait()
    # Keep input open during resize and quit. In double-buffered mode the
    # red front frame must survive resize while blue is drawn offscreen.
    for mode in ["pipe","buffered","socket","idle"]:
        server=mode in ("socket","idle")
        args=["-s"] if server else (["-d"] if mode=="buffered" else [])
        p=subprocess.Popen(run+args,env=dict(env,PLAN9_DISPLAY="x11"),stdin=subprocess.PIPE)
        conn=None
        try:
            payload=b"co red\ndi .5 .5 .4\n"
            if mode=="buffered": payload+=b"erase\nco blue\ndi .5 .5 .4\n"
            payload+=b"m .2"
            if server:
                for _ in range(100):
                    if os.path.exists(tmp+'/plot'): break
                    time.sleep(.02)
                if mode=="socket":
                    conn=socket.socket(socket.AF_UNIX)
                    conn.connect(tmp+'/plot')
                    conn.sendall(payload)
            else:
                p.stdin.write(payload)
                p.stdin.flush()
            subprocess.run([sys.argv[2],"plot",mode],check=True,timeout=6)
            assert p.wait(timeout=4)==0 and not os.path.exists(tmp+'/plot')
        finally:
            if conn is not None: conn.close()
            p.stdin.close()
            if p.poll() is None: p.kill()
            p.wait()
    for args in [["plot","-W","100x100",plot],["proof","-m.3",proof],["ico","-W","200x150",icon],["page",path,path],["ppm","-W","200x100",ppm,ppm],["gif","-W","200x100",gif]]:
        p=subprocess.Popen([os.path.abspath(sys.argv[1])]+args,cwd=tmp,env=dict(os.environ,PLAN9_DISPLAY="x11"))
        try:
            subprocess.run([sys.argv[2],args[0]],check=True,timeout=5)
            assert p.wait(timeout=10)==0
        finally:
            if p.poll() is None: p.kill()
            p.wait()
    for ext,flags in [('img',[]),('mask',['-m'])]:
        assert open(tmp+'/64x64.'+ext,'rb').read()==subprocess.check_output([sys.argv[1],"ico"]+flags+[icon],env=dict(os.environ,PLAN9_DISPLAY=""))
    rotated=open(tmp+'/canvas.2.bit','rb').read()
    assert rotated.startswith(b'compressed\n') and list(map(int,rotated[23:71].split()))==[0,0,1,3]
    result=tmp+'/term'
    cmd='test -t 0 && test -t 1 && test -t 2 && stty size >"$1.before" && read word && stty size >"$1.after" && echo "$TERM $termprog $word" > "$1" && echo snapshot && "$2" wintext > "$1.view"'

    p=subprocess.Popen([sys.argv[1],"9term","-W","320x240","/bin/sh","-c",cmd,"sh",result,os.path.abspath(sys.argv[1])],env=dict(os.environ,NAMESPACE=tmp))
    try:
        for _ in range(100):
            if os.path.exists(result+'.before'): break
            time.sleep(.02)
        clip=subprocess.Popen(["xclip","-quiet","-selection","clipboard","-in","-loops","1"],stdin=subprocess.PIPE)
        try:
            clip.stdin.write("λ".encode())
            clip.stdin.close()
            time.sleep(.2)
            subprocess.run([sys.argv[2],"9term"],check=True,timeout=5)
            assert clip.wait(timeout=5)==0
        finally:
            if clip.poll() is None: clip.kill()
            clip.wait()
        assert p.wait(timeout=10)==0
    finally:
        if p.poll() is None: p.kill()
        p.wait()
    received=open(result).read()
    assert received=='dumb 9term abλc\n',repr(received)
    before=list(map(int,open(result+'.before').read().split()))
    after=list(map(int,open(result+'.after').read().split()))
    assert len(after)==2 and all(x>y for x,y in zip(after,before)),(after,before)
    assert 'snapshot' in open(result+'.view').read()
    assert not any(s.startswith('9term-text.') for s in os.listdir(tmp))
PY
