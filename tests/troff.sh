#!/bin/sh
# Compare register values, device output and page boundaries with pinned troff.
set -eu
nine=${NINE:-zig-out/bin/9}
ref=${PLAN9:-../plan9port}/bin
tmp=$(mktemp -d)
trap 'rm -f "$tmp/in" "$tmp/want" "$tmp/have"; rmdir "$tmp"' EXIT
compare(){
    "$ref/$1" <"$tmp/in" >"$tmp/want"
    "$nine" "$1" <"$tmp/in" >"$tmp/have"
    cmp "$tmp/want" "$tmp/have"
    "$(dirname "$nine")/$1" <"$tmp/in" >"$tmp/have"
    cmp "$tmp/want" "$tmp/have"
}
cat >"$tmp/in" <<'ROFF'
.nf
.di XX
hello
.sp
world
.di
Count: \n(dn x \n(dl
.XX
.da XX
Third
.di
.XX
ROFF
compare troff
compare nroff
cat >"$tmp/in" <<'ROFF'
.nf
.di AA
First
.di BB
Second
.di
.BB
Third
.di
.rn AA CC
.rm BB
.CC
.BB
ROFF
compare troff
compare nroff
python3 - >"$tmp/in" <<'PY'
print(".nf\n.di XX")
for i in range(10000):
    print("Line", i)
print(".di\n.XX")
PY
compare troff
compare nroff
