#!/bin/sh
# Construct a disposable Plan 9 ISO with a gap for Fossil metadata.
set -eu
nine=${NINE:-zig-out/bin/9}
nine=$(cd "$(dirname "$nine")" && pwd)/9
tmp=$(mktemp -d)
pid=
cleanup() {
    if test -n "$pid"; then
        kill "$pid" 2>/dev/null || :
        wait "$pid" 2>/dev/null || :
    fi
    rm -f "$tmp"/src/data "$tmp"/cd "$tmp"/image "$tmp"/original "$tmp"/out "$tmp"/fs "$tmp"/iso
    rmdir "$tmp"/src "$tmp"
}
trap cleanup EXIT
cd "$tmp"
export NAMESPACE="$tmp"
mkdir src
dd if=/dev/zero of=src/data bs=2048 count=1 2>/dev/null
printf 'dual file systems\n' >>src/data
"$nine" mk9660 -9 -s src cd
# The original payload occupies sectors 18 and 19. Directory records are
# at sector 20. Move the file to 256 and update both byte orders.
dd if=src/data of=cd bs=2048 seek=256 conv=notrunc 2>/dev/null
dd if=/dev/zero of=cd bs=2048 count=1 seek=258 conv=notrunc 2>/dev/null
printf '\002\001\000\000\000\000\001\002' | dd of=cd bs=1 seek=$((16*2048+80)) conv=notrunc 2>/dev/null
printf '\000\001\000\000\000\000\001\000' | dd of=cd bs=1 seek=$((20*2048+68+2)) conv=notrunc 2>/dev/null
dd if=/dev/zero of=image bs=1048576 count=2 2>/dev/null
cp image original
if "$nine" fossil/flfmt -b 2048 -i cd 0 image >out 2>&1; then exit 1; fi
grep -q IsoMismatch out
cmp image original
dd if=cd of=original bs=2048 skip=1 conv=notrunc 2>/dev/null
"$nine" fossil/flfmt -b 2048 -i cd 2048 original
"$nine" fossil/flchk -f original >out
grep -q 'lost=0(0.0%)' out
dd if=cd of=image bs=2048 conv=notrunc 2>/dev/null
"$nine" fossil/flfmt -b 2048 -i cd 0 image
"$nine" fossil/flchk -f -v image >out
grep -q 'lost=0(0.0%)' out
grep -q '^/snapshot/....' out
snapshot=$(grep '^/snapshot/....' out | tail -1)
serve() {
    service=$1
    shift
    "$nine" "$@" &
    pid=$!
    i=0
    while ! test -S "$service"; do
        i=$((i+1))
        test "$i" -lt 100 || exit 1
        sleep .05
    done
    "$nine" 9p read "$service/data" >out
    cmp src/data out
    if test "$service" = fs; then
        "$nine" 9p -A main read "fs${snapshot}data" >out
        cmp src/data out
    fi
    kill "$pid"
    wait "$pid" 2>/dev/null || :
    pid=
}
serve fs fossil/fossil -c 'fsys main config image' -c 'open -rV' -c 'srv fs'
"$nine" fossil/fossil -c 'fsys main config image' -c 'open -V' -c 'remove /active/data'
sleep 1
"$nine" fossil/fossil -c 'fsys main config image' -c 'open -V' -c 'snapclean 0'
"$nine" fossil/flchk -f image >out
grep -q 'lost=0(0.0%)' out
serve iso 9660srv -f image iso
