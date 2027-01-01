#!/bin/sh
# Compare the direct dump and 9P paths in a private namespace.
set -eu
nine=${NINE:-zig-out/bin/9}
tmp=$(mktemp -d)
pid=
trap 'if test -n "$pid"; then kill "$pid" 2>/dev/null || :; wait "$pid" || :; fi; rm -rf "$tmp"' EXIT
export NAMESPACE="$tmp"
"$nine" fontsrv -p . | grep -x 'Fixed/' >/dev/null
"$nine" fontsrv -p Fixed | grep -x '19a/' >/dev/null
"$nine" fontsrv -p Fixed/31a | grep -x 'x000040.bit' >/dev/null
"$nine" fontsrv -p Fixed/15/font | grep -x "         15          11" >/dev/null
"$nine" fontsrv -p Fixed/31a/font | grep -x '0x000040 0x00005f x000040.bit' >/dev/null
if "$nine" fontsrv -p Fixed/31a/x000041.bit 2>/dev/null; then exit 1; fi
if "$nine" fontsrv -pp Fixed/not-a-size/font > "$tmp/file" 2> "$tmp/error"; then exit 1; fi
test ! -s "$tmp/file"
grep -Fx 'Fixed/not-a-size: file not found' "$tmp/error" >/dev/null
if "$nine" fontsrv -Dp . 2> "$tmp/error"; then exit 1; fi
printf 'usage: fontsrv [-m mtpt]\nor fontsrv -p path\n' > "$tmp/usage"
cmp "$tmp/usage" "$tmp/error"
{ printf '\001'; "$nine" fontsrv -p Fixed/15/font; } > "$tmp/expected"
"$nine" fontsrv -m unused -pp -- //Fixed/./15/font/. > "$tmp/file"
cmp "$tmp/expected" "$tmp/file"
"$nine" fontsrv -s testfont &
pid=$!
i=0
while ! test -S "$tmp/testfont"; do
    i=$((i+1))
    test "$i" -lt 80
    sleep .05
done
"$nine" 9p ls testfont/Fixed/15 | grep -x 'font' >/dev/null
"$nine" fontsrv -p Fixed/15/x000040.bit > "$tmp/file"
"$nine" 9p read testfont/Fixed/+015/x0x0040.bit > "$tmp/remote"
cmp "$tmp/file" "$tmp/remote"
for file in Fixed/15/font Fixed/15/x000040.bit Fixed/61a/x000040.bit Lucida/17a/x000020.bit Times-Roman/12/font; do
    "$nine" fontsrv -p "$file" > "$tmp/file"
    "$nine" 9p read "testfont/$file" > "$tmp/remote"
    test -s "$tmp/file"
    cmp "$tmp/file" "$tmp/remote"
done
if test -f /usr/X11R6/lib/X11/fonts/misc/9x15.pcf.gz; then
    "$nine" fontsrv -p 9x15/19a/x000040.bit > "$tmp/file"
    "$nine" 9p read testfont/9x15/19a/x000040.bit > "$tmp/remote"
    test -s "$tmp/file"
    cmp "$tmp/file" "$tmp/remote"
fi
if test -f /usr/X11R6/lib/X11/fonts/TTF/DejaVuSans.ttf; then
    for file in DejaVuSans/19a/font DejaVuSans/19a/x0000e0.bit DejaVuSans/37/x000040.bit; do
        "$nine" fontsrv -p "$file" > "$tmp/file"
        "$nine" 9p read "testfont/$file" > "$tmp/remote"
        test -s "$tmp/file"
        cmp "$tmp/file" "$tmp/remote"
    done
fi
if test -n "${PLAN9:-}" && test -x "$PLAN9/bin/fontsrv" && test -f /usr/X11R6/lib/X11/fonts/TTF/DejaVuSans.ttf; then
    for face in DejaVuSans/12a DejaVuSans/19a DejaVuSans/258 DejaVuSans/542 DejaVuSerif/22 DejaVuSansMono/17; do
        "$nine" fontsrv -p "$face/font" > "$tmp/file"
        "$PLAN9/bin/fontsrv" -p "$face/font" > "$tmp/reference"
        cmp "$tmp/file" "$tmp/reference"
    done
fi
if test -f /usr/X11R6/lib/X11/fonts/OTF/GohaTibebZemen.otf; then
    file=GohaTibebZemen/18a/x001200.bit
    "$nine" fontsrv -p "$file" > "$tmp/file"
    "$nine" 9p read "testfont/$file" > "$tmp/remote"
    test -s "$tmp/file"
    cmp "$tmp/file" "$tmp/remote"
fi
