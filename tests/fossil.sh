#!/bin/sh
# Format only private temporary regular files.
set -eu
nine=${NINE:-zig-out/bin/9}
bin=$(cd "$(dirname "$nine")" && pwd)
nine=$bin/9
tmp=$(mktemp -d)
pid=
cleanup() {
    if test -n "$pid"; then
        kill "$pid" 2>/dev/null || :
        wait "$pid" 2>/dev/null || :
    fi
    rm -f "$tmp/image" "$tmp/conf" "$tmp/out" "$tmp/fstest"
    rmdir "$tmp"
}
trap cleanup EXIT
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

export NAMESPACE="$tmp"
printf 'fsys main config *\nfsys main open -rV\nsrv fstest\n' | "$nine" fossil/conf -w image
"$nine" fossil/fossil -f image &
pid=$!
i=0
while ! test -S fstest; do
    i=$((i+1))
    test "$i" -lt 100 || exit 1
    sleep .05
done
"$nine" 9p -A main ls fstest/ >out
grep -qx active out
grep -qx archive out
grep -qx snapshot out
"$nine" 9p ls fstest/ >out
test ! -s out
