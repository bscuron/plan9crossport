#!/bin/sh
# Drive both servers with the pinned libdraw client on a private X display.
set -eu
bin=$(cd "$(dirname "${NINE:-zig-out/bin/9}")" && pwd)
tmp=$(mktemp -d)
server=
cleanup() {
    if [ -n "$server" ]; then
        kill "$server" 2>/dev/null || :
        wait "$server" || :
    fi
    rm -rf "$tmp"
}
trap cleanup EXIT
cat >"$tmp/client.c" <<'C'
#include <u.h>
#include <libc.h>
#include <draw.h>
#include <mouse.h>
void main(int argc, char **argv) {
  Mouse m;
  Rectangle r;
  int i, resized;
  ARGBEGIN{}ARGEND
  winsize = "180x150";
  if(initdraw(nil,nil,"resize-check") < 0)sysfatal("init %r");
  print("starting %dx%d\n",Dx(screen->r),Dy(screen->r));
  if(getwindow(display,Refbackup)<0)sysfatal("refresh %r");
  for(i=0;i<3;i++){
    r = Rect(5,7,205+i*35,167+i*27);
    if(_displayresize(display,r)<0)sysfatal("resize request %r");
    do {
      if(_displayrdmouse(display,&m,&resized)<0)sysfatal("read %r");
    }while(!resized);
    if(getwindow(display,Refbackup)<0)sysfatal("getwindow %r");
    print("resized %dx%d\n",Dx(screen->r),Dy(screen->r));
    draw(screen,screen->r,display->black,nil,ZP);
    if(flushimage(display,1)<0)sysfatal("flush %r");
  }
  closedisplay(display);
  exits(nil);
}
C
cc -I"$PLAN9/include" "$tmp/client.c" -L"$PLAN9/lib" -lmemlayer -lmemdraw -ldraw -lmux -lthread -l9 -lm -lpthread -o "$tmp/client"
export DISPLAY=:$((5000+$$%3000)) XAUTHORITY="$tmp/auth"
touch "$XAUTHORITY"
xauth add "$DISPLAY" . "$(openssl rand -hex 16)"
Xvfb "$DISPLAY" -screen 0 800x600x24 -nolisten tcp -auth "$XAUTHORITY" &
server=$!
sleep 1
kill -0 "$server"
PLAN9_DISPLAY=x11 DEVDRAW="$PLAN9/bin/devdraw" timeout 10s "$tmp/client" >"$tmp/ref"
PLAN9_DISPLAY=x11 DEVDRAW="$bin/devdraw" timeout 10s "$tmp/client" >"$tmp/port"
diff -u "$tmp/ref" "$tmp/port"
