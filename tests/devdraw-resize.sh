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
void sample(Image *base, char *what) {
    uchar p[256];
    int x;
    if(unloadimage(base,base->r,p,sizeof p)!=sizeof p)
        sysfatal("unload: %r");
    print("%s",what);
    for(x=0;x<8;x++)
        print(" %.2ux",p[4*(3*8+x)]);
    print("\n");
}
void refreshwindows(void) {
    int ref;
    Image *base,*lower,*upper,*patch;
    Screen *s;
    for(ref=Refbackup;ref<=Refmesg;ref++){
        print("refresh %d\n",ref);
        base=allocimage(display,Rect(0,0,8,8),XRGB32,0,DBlack);
        s=allocscreen(base,display->black,0);
        lower=allocwindow(s,Rect(1,1,7,7),ref,DWhite);
        upper=allocwindow(s,Rect(2,2,5,5),Refbackup,DBlack);
        if(!lower || !upper)sysfatal("windows: %r");
        draw(upper,upper->r,display->white,nil,ZP);
        draw(lower,lower->r,display->black,nil,ZP);
        bottomwindow(upper);
        sample(base,"lower exposed");
        topwindow(upper);
        draw(upper,upper->r,display->black,nil,ZP);
        draw(lower,lower->r,display->white,nil,ZP);
        topwindow(lower);
        sample(base,"lower raised");
        topwindow(upper);
        if(originwindow(upper,Pt(-2,-2),Pt(4,2))<0)
            sysfatal("origin: %r");
        sample(base,"upper moved");
        draw(lower,lower->r,display->white,nil,ZP);
        freeimage(upper);
        sample(base,"upper freed");
        draw(lower,lower->r,display->black,nil,ZP);
        patch=allocwindow(s,Rect(3,2,6,5),ref,DNofill);
        if(!patch)sysfatal("patch: %r");
        sample(base,"unfilled");
        freeimage(patch);
        freeimage(lower);
        freescreen(s);
        freeimage(base);
    }
}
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
  refreshwindows();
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
