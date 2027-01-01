#!/bin/sh
# Authenticated, private displays only. Do not modify the user's desktop.
set -eu
nine=${NINE:-zig-out/bin/9}
tmp=$(mktemp -d)
server=
first=
second=
watch=
manager=
cleanup() {
    for pid in "$watch" "$manager" "$second" "$first" "$server"; do
        if test -n "$pid"; then kill "$pid" 2>/dev/null || :; wait "$pid" || :; fi
    done
    rm -f "$tmp/probe" "$tmp/probe.c" "$tmp/auth" "$tmp/actual" "$tmp/expected"
    rmdir "$tmp"
}
trap cleanup EXIT
export DISPLAY=:$((9800 + $$ % 1500)) XAUTHORITY="$tmp/auth"
touch "$XAUTHORITY"
xauth add "$DISPLAY" . "$(openssl rand -hex 16)"
Xvfb "$DISPLAY" -screen 0 800x600x24 -screen 1 640x480x24 -nolisten tcp -auth "$XAUTHORITY" &
server=$!
sleep 1
kill -0 "$server"
xmessage -name alpha -geometry 220x110+10+10 first &
first=$!
xmessage -display "$DISPLAY.1" -name bravo -geometry 110x100+30+30 second &
second=$!
sleep 1
listing() {
    "$nine" xshove -s "$1" >"$tmp/actual"
    if test -n "${PLAN9:-}"; then
        "$PLAN9/bin/xshove" -s "$1" >"$tmp/expected"
        diff -u "$tmp/expected" "$tmp/actual"
    fi
    grep -q "$2" "$tmp/actual"
}
listing 0 'alpha .*Xmessage'
listing 1 'bravo .*Xmessage'
"$nine" xshove alpha 140x130@33,15
listing 0 '34,16,174,146'
"$nine" xshove -s1 Xmessage +1,2,21,32
listing 1 '33,34,163,164'
id=$(cut -d' ' -f1 "$tmp/actual")
"$nine" xshove -s 1 "$id" -5x3
listing 1 '34,35,159,162'
"$nine" rio -font fixed -term "xmessage -timeout 6 -name spawned -geometry 200x130+400+160 hello" -virtuals 3 &
manager=$!
sleep 1
kill -0 "$manager"
if timeout 3 "$nine" rio 2>"$tmp/actual"; then exit 1; fi
grep -q 'already a window manager running' "$tmp/actual"
xprop -root _NET_NUMBER_OF_DESKTOPS | grep -q '= 3'
"$nine" xshove alpha 200x110@100,60
sleep 1
listing 0 '100,60,300,170'
cat >"$tmp/probe.c" <<'C'
#include <X11/Xlib.h>
#include <X11/Xutil.h>
#include <X11/Xatom.h>
#include <X11/extensions/XTest.h>
#include <string.h>
#include <unistd.h>
#include <stdlib.h>
static void drag(Display *d,int b,int x,int y,int x1,int y1){
    XTestFakeMotionEvent(d,0,x,y,0);
    XTestFakeButtonEvent(d,b,True,10);
    XTestFakeMotionEvent(d,0,x1,y1,50);
    XSync(d,False);
    usleep(100000);
    {
        // Move grabs two pixels inside the left edge. Resize sets the right
        // edge to the final pointer coordinate, irrespective of grab offset.
        int edge=b==3 ? x1-2 : x1-4;
        XImage *im=XGetImage(d,DefaultRootWindow(d),edge-1,144,6,1,AllPlanes,ZPixmap);
        if(!im) exit(12);
        for(int i=0;i<6;i++)
            if((XGetPixel(im,i,0)==0xdd0000)!=(i>=1 && i<=4)) exit(13);
        XDestroyImage(im);
    }
    XTestFakeButtonEvent(d,b,False,50);
    XSync(d,False);
    usleep(100000);
}
static void button(Display *d, Window root,Window child,int type,int x,int y){
    XEvent e={0};
    e.xbutton.type=type;
    e.xbutton.window=root;
    e.xbutton.subwindow=child;
    e.xbutton.button=3;
    e.xbutton.x_root=x;
    e.xbutton.y_root=y;
    XSendEvent(d,root,False,type==ButtonPress ? ButtonPressMask : ButtonReleaseMask,&e);
    XSync(d,False);
    usleep(50000);
}
static void selectitem(Display *d,Window root,int row){
    static int last;
    button(d,root,0,ButtonPress,510,120);
    button(d,root,0,ButtonRelease,510,120+14*(row-last));
    last=row==5 ? 4 : row; /* restoring the only hidden item shrinks the menu */
}
/* Manager and client use separate X connections. XSync on the sender
 * cannot guarantee the other connection has serviced the event. */
static int waitmap(Display *d, Window w, int state) {
    for(int i=0;i<100;i++){
        XWindowAttributes a;
        if(!XGetWindowAttributes(d,w,&a)) return 0;
        if(a.map_state==state) return 1;
        usleep(20000);
    }
    return 0;
}
int main(int argc,char **argv) {
    Display *d=XOpenDisplay(0);
    if(!d) return 1;
    Window root=DefaultRootWindow(d),parent,*wins,watch=0,target=0;
    if(XGetSelectionOwner(d,XInternAtom(d,"_9WM_RUNNING",False))==None) return 15;
    if(argc>1 && !strcmp(argv[1],"-grey")){
        XImage *tile=XGetImage(d,root,0,0,8,8,AllPlanes,ZPixmap);
        if(!tile) return 2;
        for(int y=0;y<8;y++) for(int x=0;x<8;x++)
            if(XGetPixel(tile,x,y)!=((x%4==2*(y%2))?0:0xffffff)) return 3;
        XDestroyImage(tile);
        return 0;
    }
    if(argc>1 && !strcmp(argv[1],"-new")){
        selectitem(d,root,0);
        XSync(d,False);
        return 0;
    }
    unsigned n;
    XQueryTree(d,root,&root,&parent,&wins,&n);
    for(int i=0;i<n;i++){
        char *name=0;
        XFetchName(d,wins[i],&name);
        if(argc>1 && name && !strcmp(name,argv[1])){
            selectitem(d,root,3);
            button(d,root,wins[i],ButtonPress,450,196);
            button(d,root,wins[i],ButtonRelease,450,196);
            XSync(d,False);
            return 0;
        }
        if(name && !strcmp(name,"winwatch")) watch=wins[i];
        if(name && !strcmp(name,"alpha")) target=wins[i];
        if(name) XFree(name);
    }
    if(!watch || !target || wins[n-1]==target) return 2;
    XFree(wins);
    XEvent e={0};
    e.xbutton.type=ButtonPress;
    e.xbutton.button=3;
    e.xbutton.x=9;
    e.xbutton.y=10;
    e.xbutton.window=watch;
    XSendEvent(d,watch,False,ButtonPressMask,&e);
    e.xbutton.type=ButtonRelease;
    XSendEvent(d,watch,False,ButtonReleaseMask,&e);
    XSync(d,False);
    for(int i=0;i<100;i++){
        XQueryTree(d,root,&root,&parent,&wins,&n);
        Window focus;
        int revert;
        XGetInputFocus(d,&focus,&revert);
        Window top=wins[n-1];
        XFree(wins);
        if(top==target && focus==target){
            Atom hold=XInternAtom(d,"_9WM_HOLD_MODE",False);
            for(long value=1;value>=0;value--){
                XChangeProperty(d,target,hold,XA_INTEGER,32,PropModeReplace,(unsigned char*)&value,1);
                XSync(d,False);
                usleep(100000);
                XImage *pixel=XGetImage(d,root,98,95,1,1,AllPlanes,ZPixmap);
                if(!pixel || XGetPixel(pixel,0,0)!=(value ? 0x000099 : 0x55aaaa)) return 16;
                XDestroyImage(pixel);
            }
            e.xbutton.type=ButtonPress;
            e.xbutton.button=5;
            e.xbutton.window=root;
            XSendEvent(d,root,False,ButtonPressMask,&e);
            XSync(d,False);
            usleep(100000);
            XWindowAttributes a;
            if(!waitmap(d,target,IsUnmapped)) return 4;
            Atom current=XInternAtom(d,"_NET_CURRENT_DESKTOP",False),actual;
            int format;
            unsigned long count,remaining;
            unsigned char *value=0;
            if(XGetWindowProperty(d,RootWindow(d,1),current,0,1,False,XA_CARDINAL,
                &actual,&format,&count,&remaining,&value)!=Success ||
                format!=32 || count!=1 || *(unsigned long*)value!=1) return 17;
            XFree(value);
            e.xbutton.button=4;
            XSendEvent(d,root,False,ButtonPressMask,&e);
            XSync(d,False);
            usleep(100000);
            if(!waitmap(d,target,IsViewable)) return 5;
            selectitem(d,root,4);
            button(d,root,target,ButtonPress,150,80);
            button(d,root,target,ButtonRelease,150,80);
            if(!waitmap(d,target,IsUnmapped)) return 6;
            /* Hidden windows can be moved between virtual desktops. */
            e.xbutton.button=5;
            XSendEvent(d,root,False,ButtonPressMask,&e);
            XSync(d,False);
            usleep(100000);
            selectitem(d,root,5);
            if(!waitmap(d,target,IsViewable)) return 18;
            selectitem(d,root,4);
            button(d,root,target,ButtonPress,150,80);
            button(d,root,target,ButtonRelease,150,80);
            e.xbutton.button=4;
            XSendEvent(d,root,False,ButtonPressMask,&e);
            XSync(d,False);
            usleep(100000);
            if(!waitmap(d,target,IsUnmapped)) return 19;
            selectitem(d,root,5);
            if(!waitmap(d,target,IsViewable)) return 7;
            selectitem(d,root,2);
            button(d,root,target,ButtonPress,150,80);
            button(d,root,target,ButtonRelease,200,92);
            XGetWindowAttributes(d,target,&a);
            if(a.x+a.border_width!=150 || a.y+a.border_width!=72) return 8;
            drag(d,1,351,183,368,208);
            XGetWindowAttributes(d,target,&a);
            if(a.width!=214 || a.height!=132) return 10;
            drag(d,3,148,134,153,144);
            XGetWindowAttributes(d,target,&a);
            if(a.x+a.border_width!=155 || a.y+a.border_width!=82) return 11;
            const char *cycles=getenv("RIO_DRAG_CYCLES");
            int n=cycles ? atoi(cycles) : 1;
            for(int j=0;j<n;j++){
                drag(d,3,153,144,148,134);
                drag(d,3,148,134,153,144);
                drag(d,2,371,144,390,144);
                drag(d,1,388,144,373,144);
            }
            XGetWindowAttributes(d,target,&a);
            if(a.x!=151 || a.y!=78 || a.width!=214 || a.height!=132) return 14;
            selectitem(d,root,1);
            button(d,root,target,ButtonPress,180,90);
            button(d,root,target,ButtonRelease,180,90);
            button(d,root,0,ButtonPress,96,56);
            button(d,root,0,ButtonRelease,304,174);
            XGetWindowAttributes(d,target,&a);
            if(a.x+a.border_width!=100 || a.y+a.border_width!=60) return 9;
            selectitem(d,root,0);
            e.xkey.type=KeyPress;
            e.xkey.keycode=XKeysymToKeycode(d,'q');
            XSendEvent(d,watch,False,KeyPressMask,&e);
            XSync(d,False);
            return 0;
        }
        usleep(20000);
    }
    return 3;
}
C
cc -I/usr/X11R6/include "$tmp/probe.c" -L/usr/X11R6/lib -lX11 -lXtst -o "$tmp/probe"
"$nine" winwatch -sn -W 170x90@60,40 -e '^winwatch$' &
watch=$!
sleep 1
kill -0 "$watch"
listing 0 'winwatch .*winwatch'
"$tmp/probe"
wait "$watch"
watch=
sleep 1
listing 0 "400,160,600,290 .*spawned"
"$tmp/probe" spawned
sleep 1
if "$nine" xshove | grep -q spawned; then exit 1; fi
DISPLAY="$DISPLAY.1" "$tmp/probe" -new
sleep 1
listing 1 '400,160,600,290 .*spawned'
if "$nine" xshove -s0 | grep -q spawned; then exit 1; fi
DISPLAY="$DISPLAY.1" "$tmp/probe" spawned
sleep 1
if "$nine" xshove -s1 | grep -q spawned; then exit 1; fi
DISPLAY="$DISPLAY.1" "$nine" rio restart
sleep 1
kill -0 "$manager"
listing 0 '100,60,300,170'
"$nine" rio exit
wait "$manager"
manager=
# xmessage has its own one-pixel border again after rio exits.
listing 0 '101,61,301,171'

"$nine" rio -grey &
manager=$!
sleep 1
kill -0 "$manager"
"$tmp/probe" -grey
DISPLAY="$DISPLAY.1" "$tmp/probe" -grey
DISPLAY="$DISPLAY.1" "$nine" rio exit
wait "$manager"
manager=
