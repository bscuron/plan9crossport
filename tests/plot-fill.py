"""Compare plot fill pixels with libplot drawing through C memline."""
import os
from pathlib import Path
import subprocess
import tempfile

plan9 = Path(os.environ.get("PLAN9", "../plan9port")).resolve()
nine = Path(os.environ.get("NINE", "zig-out/bin/9")).absolute()
env = dict(os.environ, PLAN9=str(plan9), PLAN9_DISPLAY="offscreen")

# Replace only the display hook. The original fill.c computes each
# scanline and libmemdraw rasterizes it into a grey image.
reference = r"""
#define line testline
#define screen testscreen
#include "fill.c"
#include <memdraw.h>

static struct penvir state;
struct penvir *e1 = &state;
static Image target;
Image *screen = &target;
static Memimage *pixels;

Image *getcolor(int c){ USED(c); return nil; }
void line(Image *im, Point a, Point b, int e0, int end, int r, Image *src, Point sp)
{
    USED(im); USED(src);
    memline(pixels, a, b, e0, end, r, memblack, sp, SoverD);
}

void main(void)
{
    double xy[2048], *p = xy, *parts[64];
    int n, i, counts[65];
    uchar out[32*32];
    memimageinit();
    screen->r = Rect(0, 0, 32, 32);
    pixels = allocmemimage(screen->r, GREY8);
    memfillcolor(pixels, DWhite);
    e1->left = 4; e1->bottom = 27;
    e1->scalex = 1; e1->scaley = -1;
    for(n=0; n<64 && scanf("%d", &counts[n]) == 1; n++) {
        if(counts[n] <= 0 || counts[n] > (xy + nelem(xy)-p)/2) sysfatal("bad contour");
        parts[n] = p;
        for(i=0; i<2*counts[n]; i++)
            if(scanf("%lf", p++) != 1) sysfatal("bad vertex");
    }
    counts[n] = 0;
    fill(counts, parts);
    if(unloadmemimage(pixels, screen->r, out, sizeof out) != sizeof out) sysfatal("unload");
    write(1,out,sizeof out);
    exits(nil);
}
"""

triangle = [(1, 3), (19, 0), (7, 21)]
outer = [(0, 0), (23, 0), (23, 23), (0, 23)]
cases = [
    [outer],
    [triangle],
    [triangle[::-1]],
    [outer, triangle],
    [outer, outer],
    [[(0, 0), (23, 23), (0, 23), (23, 0)]],
    [[(-15, -8), (12, 38), (37, -7)]],
    [[(-7, 10), (5, 9), (31, 21), (22, 4), (17, -8)]],
    [[(2.5, 1.5), (12.5, 6.75), (5.2, 17.7)]],
]

with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    (root / "check.c").write_text(reference)
    subprocess.run([plan9 / "bin/9c", f"-I{plan9}/src/cmd/plot/libplot", "check.c"],
                   cwd=root, env=env, check=True)
    subprocess.run([plan9 / "bin/9l", "-o", "check", "check.o", "-lmemdraw", "-ldraw"],
                   cwd=root, env=env, check=True)
    toppm = os.environ.get("TOPPM", nine.with_name("toppm"))
    for contours in cases:
        points = [" ".join(f"{x} {y}" for x, y in part) for part in contours]
        rows = [f"{len(part)} {s}" for part, s in zip(contours, points)]
        expected = subprocess.check_output([root / "check"], input="\n".join(rows).encode())
        source = "range 0 0 23 23\nfill {{" + "}{".join(points) + "}}\n"
        for command in ([nine, "plot"], [nine.with_name("plot")]):
            image = subprocess.check_output([*command, "-W32x32"], env=env, input=source.encode())
            ppm = subprocess.check_output([toppm], input=image)
            tokens = ppm.split()
            assert tokens[:4] == [b"P3", b"32", b"32", b"255"]
            rgb = bytes(map(int, tokens[4:]))
            assert len(rgb) == 3 * len(expected)
            for i, shade in enumerate(expected):
                pixel = rgb[3*i:3*i+3]
                assert pixel == bytes([shade])*3, (command, source, i%32, i//32, shade, pixel)
