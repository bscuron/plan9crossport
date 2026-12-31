#!/bin/sh
# Exercise the server with the reference libdraw client, without a display.
set -eu
bin=$(cd "$(dirname "${NINE:-zig-out/bin/9}")" && pwd)
tmp=$(mktemp -d)
trap 'rm -f "$tmp/client.c" "$tmp/client"; rmdir "$tmp"' EXIT
cat >"$tmp/client.c" <<'C'
#include <u.h>
#include <libc.h>
#include <draw.h>
#include <memdraw.h>
void main(int argc, char **argv){
    Image *im, *src;
    Rectangle r;
    uchar buf[24];
    int i;
    ARGBEGIN{}ARGEND
    if(initdraw(nil, nil, "Test") < 0)
        sysfatal("init: %r");
    r = Rect(0,0,3,2);
    im = allocimage(display, r, RGBA32, 0, DWhite);
    src = allocimage(display, Rect(0,0,1,1), RGBA32, 1, DRed);
    draw(im, Rect(1,0,3,2), src, nil, ZP);
    if(unloadimage(im, r, buf, sizeof buf) != sizeof buf)
        sysfatal("unload: %r");
    for(i=0; i<sizeof buf; i++)
        print("%.2ux",buf[i]);
    {
        uchar glyphs[320*64];
        Image *text = allocimage(display, Rect(0,0,320,64), GREY8, 0, DWhite);
        string(text, ZP, display->black, ZP, font, "hello world");
        if(unloadimage(text, text->r, glyphs, sizeof glyphs) != sizeof glyphs)
            sysfatal("text: %r");
        if(memchr(glyphs, 0, sizeof glyphs) == nil)
            sysfatal("missing glyphs");
        freeimage(text);
    }
    {
        uchar expected[41*33], actual[41*33];
        Image *canvas;
        Memimage *reference;
        int t, a, b;
        Point c = Pt(20,16);
        r = Rect(0,0,41,33);
        memimageinit();
        canvas = allocimage(display, r, GREY8, 0, DBlack);
        reference = allocmemimage(r, GREY8);
        for(t=-1; t<=3; t++)
        for(a=0; a<=22; a+=4)
        for(b=0; b<=18; b+=4){
            draw(canvas,r,display->black,nil,ZP);
            memfillcolor(reference,DBlack);
            if(t<0)
                fillellipse(canvas,c,a,b,display->white,ZP);
            else
                ellipse(canvas,c,a,b,t,display->white,ZP);
            memellipse(reference,c,a,b,t,memwhite,ZP,SoverD);
            if(unloadmemimage(reference,r,expected,sizeof expected)!=sizeof expected ||
               unloadimage(canvas,r,actual,sizeof actual)!=sizeof actual ||
               memcmp(actual,expected,sizeof expected))
                sysfatal("ellipse mismatch %d %d %d",a,b,t);
        }
        for(t=-1; t<=1; t++)
        for(a=-45; a<=315; a+=45)
        for(b=-245; b<=360; b+=55){
            draw(canvas,r,display->black,nil,ZP);
            memfillcolor(reference,DBlack);
            if(t<0)
                fillarc(canvas,c,19,13,display->white,ZP,a,b);
            else
                arc(canvas,c,19,13,t,display->white,ZP,a,b);
            memarc(reference,c,19,13,t,memwhite,ZP,a,b,SoverD);
            if(unloadmemimage(reference,r,expected,sizeof expected)!=sizeof expected ||
               unloadimage(canvas,r,actual,sizeof actual)!=sizeof actual ||
               memcmp(actual,expected,sizeof expected))
            {
                for(i=0;i<sizeof expected;i++) if(expected[i]!=actual[i])
                    fprint(2,"(%d,%d): want %d got %d\n",i%41,i/41,expected[i],actual[i]);
                sysfatal("arc mismatch %d %d %d",a,b,t);
            }
        }
        for(t=-1; t<=1; t+=2){
            Point v[] = {{-90,17},{37,3},{3,32},{9,-120},{40,29}};
            draw(canvas,r,display->black,nil,ZP);
            memfillcolor(reference,DBlack);
            fillpoly(canvas,v,5,t,display->white,ZP);
            memfillpoly(reference,v,5,t,memwhite,ZP,SoverD);
            if(unloadmemimage(reference,r,expected,sizeof expected)!=sizeof expected ||
               unloadimage(canvas,r,actual,sizeof actual)!=sizeof actual ||
               memcmp(actual,expected,sizeof expected))
                sysfatal("polygon mismatch %d",t);
        }
        for(t=0;t<4;t++)
        for(a=0;a<=2;a++)
        for(b=0;b<8;b++){
            Point v[]={{2,5},{34,5},{2,30},{38,18},{16,2},{9,21},{2,5},{20,14},{20,28}};
            draw(canvas,r,display->black,nil,ZP);
            memfillcolor(reference,DBlack);
            line(canvas,v[b],v[b+1],a,a,t,display->white,ZP);
            memline(reference,v[b],v[b+1],a,a,t,memwhite,ZP,SoverD);
            if(unloadmemimage(reference,r,expected,sizeof expected)!=sizeof expected ||
               unloadimage(canvas,r,actual,sizeof actual)!=sizeof actual ||
               memcmp(actual,expected,sizeof expected))
                sysfatal("line mismatch %d %d %d",a,b,t);
        }
        {
            Point v[]={{2,5},{34,5},{2,30},{38,18},{16,2}};
            draw(canvas,r,display->black,nil,ZP);
            memfillcolor(reference,DBlack);
            poly(canvas,v,5,Endsquare,Enddisc,2,display->white,ZP);
            mempoly(reference,v,5,Endsquare,Enddisc,2,memwhite,ZP,SoverD);
            if(unloadmemimage(reference,r,expected,sizeof expected)!=sizeof expected ||
               unloadimage(canvas,r,actual,sizeof actual)!=sizeof actual ||
               memcmp(actual,expected,sizeof expected))
                sysfatal("polyline mismatch");
        }
        freeimage(canvas);
        freememimage(reference);
    }
    {
        uchar values[256];
        Image *base=allocimage(display,Rect(0,0,8,8),screen->chan,0,DBlack);
        Screen *s=allocscreen(base,display->black,0);
        Image *lower=allocwindow(s,Rect(1,1,6,6),Refbackup,DWhite);
        Image *upper=allocwindow(s,Rect(2,2,7,7),Refbackup,DBlack);
        if(!lower || !upper)sysfatal("windows: %r");
        if(unloadimage(base,base->r,values,256)!=256 || values[108] || values[36]!=255)
            sysfatal("stack");
        bottomwindow(upper);
        if(unloadimage(base,base->r,values,256)!=256 || values[108]!=255)
            sysfatal("bottom");
        topwindow(upper);
        if(unloadimage(base,base->r,values,256)!=256 || values[108])
            sysfatal("top");
        if(originwindow(upper,Pt(-2,-2),Pt(5,4))<0)
            sysfatal("origin: %r");
        if(unloadimage(base,base->r,values,256)!=256 || values[108]!=255 || values[148])
            sysfatal("move");
        freeimage(upper);
        if(unloadimage(base,base->r,values,256)!=256 || values[148]!=255)
            sysfatal("expose");
        freeimage(lower);
        freescreen(s);
        freeimage(base);
    }
    freeimage(src);
    freeimage(im);
    closedisplay(display);
    exits(nil);
}
C
cc -I"$PLAN9/include" "$tmp/client.c" -L"$PLAN9/lib" -lmemlayer -lmemdraw -ldraw -lmux -lthread -l9 -lm -lpthread -o "$tmp/client"
pixels=$(DEVDRAW="$bin/devdraw" "$tmp/client")
test "$pixels" = ffffffffff0000ffff0000ffffffffffff0000ffff0000ff

# The pinned mnihongo filter renders using pelm/unicode.9x24.font.
test "$(printf 'x font 3 Jp\nf3\nH120V230c漢\ncZ\n' | "$bin/mnihongo")" = 'x font 3 Jp
f3
H120V230x X PS save 120 230 m
x X PS currentpoint translate 10 10 scale ptsize dup scale
x X PS 24 24 true [24 0 0 -24 0 22]
x X PS {<201c701818600c18660dffff001860001860804018607ffc326318326318046318047ff80c631808030018fffc180300300300f3ffff700680300c40300c7030183f38601e1b8006>}
x X PS imagemask restore

x X PS save 120 230 m
x X PS currentpoint translate 10 10 scale ptsize dup scale
x X PS 16 24 true [16 0 0 -16 0 22]
x X PS {<00000000000000000000000000000000000000007f000300030006000c00180030006000600060007f00000000000000>}
x X PS imagemask restore'
