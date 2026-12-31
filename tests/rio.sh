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
"$nine" rio -virtuals 3 &
manager=$!
sleep 1
kill -0 "$manager"
if timeout 3 "$nine" rio 2>"$tmp/actual"; then exit 1; fi
grep -q ManagerAlreadyRunning "$tmp/actual"
xprop -root _NET_NUMBER_OF_DESKTOPS | grep -q '= 3'
"$nine" xshove alpha 200x110@100,60
sleep 1
listing 0 '100,60,300,170'
cat >"$tmp/probe.c" <<'C'
#include <X11/Xlib.h>
#include <string.h>
#include <unistd.h>
int main(void) {
    Display *d=XOpenDisplay(0);
    if(!d) return 1;
    Window root=DefaultRootWindow(d),parent,*wins,watch=0,target=0;
    unsigned n;
    XQueryTree(d,root,&root,&parent,&wins,&n);
    for(int i=0;i<n;i++){
        char *name=0;
        XFetchName(d,wins[i],&name);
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
            e.xbutton.type=ButtonPress;
            e.xbutton.button=5;
            e.xbutton.window=root;
            XSendEvent(d,root,False,ButtonPressMask,&e);
            XSync(d,False);
            usleep(100000);
            XWindowAttributes a;
            XGetWindowAttributes(d,target,&a);
            if(a.map_state!=IsUnmapped) return 4;
            e.xbutton.button=4;
            XSendEvent(d,root,False,ButtonPressMask,&e);
            XSync(d,False);
            usleep(100000);
            XGetWindowAttributes(d,target,&a);
            if(a.map_state!=IsViewable) return 5;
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
cc -I/usr/X11R6/include "$tmp/probe.c" -L/usr/X11R6/lib -lX11 -o "$tmp/probe"
"$nine" winwatch -sn -W 170x90@60,40 -e '^winwatch$' &
watch=$!
sleep 1
kill -0 "$watch"
listing 0 'winwatch .*Plan9'
"$tmp/probe"
wait "$watch"
watch=
"$nine" rio restart
sleep 1
kill -0 "$manager"
listing 0 '100,60,300,170'
"$nine" rio exit
wait "$manager"
manager=
listing 0 '100,60,300,170'
