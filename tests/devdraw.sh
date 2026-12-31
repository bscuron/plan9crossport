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
    freeimage(src);
    freeimage(im);
    closedisplay(display);
    exits(nil);
}
C
cc -I"$PLAN9/include" "$tmp/client.c" -L"$PLAN9/lib" -ldraw -lmux -lthread -l9 -lm -lpthread -o "$tmp/client"
test "$(DEVDRAW="$bin/devdraw" "$tmp/client")" = ffffffffff0000ffff0000ffffffffffff0000ffff0000ff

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
