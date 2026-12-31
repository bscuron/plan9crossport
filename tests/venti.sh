#!/bin/sh
# Local storage integration. Only freshly created files under tmp are formatted.
set -eu
nine=${NINE:-zig-out/bin/9}
bin=$(cd "$(dirname "$nine")" && pwd)
nine=$bin/9
tmp=$(mktemp -d)
src_pid=
dst_pid=
cleanup() {
    for pid in "$src_pid" "$dst_pid"; do
        if test -n "$pid"; then
            kill "$pid" 2>/dev/null || :
            wait "$pid" 2>/dev/null || :
        fi
    done
    rm -f "$tmp"/src "$tmp"/dst "$tmp"/src.conf "$tmp"/dst.conf \
        "$tmp"/src.sock "$tmp"/dst.sock "$tmp"/read.sock "$tmp"/archive.vac \
        "$tmp"/payload "$tmp"/out "$tmp"/dump "$tmp"/list
    rmdir "$tmp"
}
trap cleanup EXIT
cd "$tmp"
wait_socket() {
    i=0
    while ! test -S "$1"; do
        i=$((i+1))
        test "$i" -lt 100 || exit 1
        sleep .05
    done
}
for name in src dst; do
    dd if=/dev/zero of="$name" bs=1048576 count=3 2>/dev/null
    "$nine" venti/fmtarenas -a 1M "$name" "$name"
    printf 'arenas %s\naddr unix!%s/%s.sock\n' "$name" "$tmp" "$name" >"$name.conf"
done
"$nine" venti/venti -s -c src.conf &
src_pid=$!
"$nine" venti/venti -s -c dst.conf &
dst_pid=$!
wait_socket src.sock
wait_socket dst.sock
export venti="unix!$tmp/src.sock"
dst="unix!$tmp/dst.sock"
printf 'word%.0s' 1 2 3 4 5 >payload
score=$("$nine" venti/writefile <payload)
"$bin/venti/readfile" "$score" >out
cmp payload out
"$nine" venti/dump "$score" >dump
grep -q 'root name=data type=file' dump
printf '%s 16\n' "${score#file:}" >list
"$nine" venti/readlist list
dd if=/dev/zero bs=8192 count=3 2>/dev/null >>payload
printf 'tail\n' >>payload
"$nine" vac -f archive.vac payload
"$nine" venti/copy -m "$venti" "$dst" "$(cat archive.vac)"
"$nine" unvac -c -h "$dst" archive.vac >out
cmp payload out
kill "$dst_pid"
wait "$dst_pid" 2>/dev/null || :
dst_pid=
"$nine" venti/verifyarena dst
"$nine" venti/venti -rs -c dst.conf -a "unix!$tmp/read.sock" &
dst_pid=$!
wait_socket read.sock
"$nine" unvac -c -h "unix!$tmp/read.sock" archive.vac >out
cmp payload out
