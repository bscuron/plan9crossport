#!/bin/sh
# Format only private temporary regular files.
set -eu
nine=${NINE:-zig-out/bin/9}
bin=$(cd "$(dirname "$nine")" && pwd)
nine=$bin/9
tmp=$(mktemp -d)
trap 'rm -f "$tmp/image" "$tmp/conf" "$tmp/out"; rmdir "$tmp"' EXIT
cd "$tmp"
dd if=/dev/zero of=image bs=1048576 count=8 2>/dev/null
printf 'fsys main config image\n' >conf
"$nine" fossil/conf -w image conf
"$nine" fossil/flfmt -l xyz image
if "$nine" fossil/flfmt image 2>/dev/null; then exit 1; fi
"$nine" fossil/flfmt -y -b 4K image
"$bin/fossil/conf" image >out
cmp conf out
if dd if=/dev/zero bs=1024 count=1 2>/dev/null | "$nine" fossil/conf -w image 2>/dev/null; then exit 1; fi
"$nine" fossil/conf image >out
cmp conf out
test "$("$nine" fossil/last image)" = vac:da39a3ee5e6b4b0d3255bfef95601890afd80709
"$nine" fossil/flchk -f -v image >out
grep -q 'lost=0(0.0%)' out
grep -qx '/active/' out
grep -qx '/archive/' out
grep -qx '/snapshot/' out
