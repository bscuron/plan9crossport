#!/bin/sh
# Append to a private image. Read previous dates through a private 9P service.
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
    rm -f "$tmp"/cd "$tmp"/copy "$tmp"/out "$tmp"/bad "$tmp"/iso \
        "$tmp"/src/sub/old "$tmp"/src/sub/new "$tmp"/src/LongFilename
    rmdir "$tmp"/src/sub "$tmp"/src "$tmp"
}
trap cleanup EXIT
cd "$tmp"
export NAMESPACE="$tmp" timezone=/dev/null
mkdir -p src/sub
printf 'same contents across two backups\n' >src/LongFilename
printf 'initial version\n' >src/sub/old
"$nine" dump9660 -9cj -v TESTVOL -n 1735819200 -s src cd
printf 'system area' | dd of=cd conv=notrunc 2>/dev/null
cp cd copy
if "$nine" dump9660 -m 1024 -n 1735819200 -s src cd 2>/dev/null; then exit 1; fi
cmp cd copy
printf 'not a dump image\n' >bad
cp bad copy
if "$nine" dump9660 -s src bad 2>/dev/null; then exit 1; fi
cmp bad copy
mv src/sub/old src/sub/new
"$nine" dump9660 -n 1735819200 -s src cd
printf 'third version\n' >src/sub/new
"$nine" dump9660 -n 1735905600 -s src cd
test "$(dd if=cd bs=1 count=11 2>/dev/null)" = 'system area'
test "$(dd if=cd bs=1 skip=32808 count=7 2>/dev/null)" = TESTVOL
# Repeated and renamed payloads should each occupy a single extent.
test "$(LC_ALL=C grep -ao 'initial version' cd | wc -l)" -eq 1
test "$(LC_ALL=C grep -ao 'same contents' cd | wc -l)" -eq 1
"$nine" 9660srv -f cd iso &
pid=$!
i=0
while ! test -S iso; do
    i=$((i+1))
    test "$i" -lt 100 || exit 1
    sleep .05
done
test "$("$nine" 9p read iso/2025/0102/sub/old)" = 'initial version'
test "$("$nine" 9p read iso/2025/01021/sub/new)" = 'initial version'
test "$("$nine" 9p read iso/2025/0103/sub/new)" = 'third version'
"$nine" 9p read iso/2025/0102/LongFilename >out
cmp src/LongFilename out
