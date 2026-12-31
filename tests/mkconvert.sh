#!/bin/sh
set -eu
bin=${1:-zig-out/bin}
tmp=$(mktemp -d)
trap 'rm -f "$tmp/input" "$tmp/ref" "$tmp/out"; rmdir "$tmp"' EXIT
cat >"$tmp/input" <<'SAMPLE'
include $(ROOT)/Makefile
CFLAGS+= -Wall $(OPT)
foo: $(bar) $XY $Z $x_1
<mkfile
SAMPLE
for name in make2mk mk2make; do
    sh "$PLAN9/src/$name" <"$tmp/input" >"$tmp/ref"
    "$bin/9" "$name" <"$tmp/input" >"$tmp/out"
    cmp "$tmp/ref" "$tmp/out"
    sh "$PLAN9/src/$name" "$tmp/input" "$tmp/input" >"$tmp/ref"
    "$bin/$name" "$tmp/input" "$tmp/input" >"$tmp/out"
    cmp "$tmp/ref" "$tmp/out"
done
