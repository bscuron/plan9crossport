#!/bin/sh
# Optional differential tests against an installed plan9port tree.
set -eu
ref=${PLAN9:-../plan9port}/bin
nine=${NINE:-zig-out/bin/9}
tmp=$(mktemp -d)
trap 'rm -f "$tmp/ref" "$tmp/got" "$tmp/input" "$tmp/created"; rmdir "$tmp/d/sub" "$tmp/d" "$tmp"' EXIT
printf 'a\rb\t\342\202\254\n\000\377\360\237\230\200\302' > "$tmp/input"
compare() {
    cmd=$1
    shift
    expected=0
    actual=0
    "$ref/$cmd" "$@" < "$tmp/input" > "$tmp/ref" || expected=$?
    "$nine" "$cmd" "$@" < "$tmp/input" > "$tmp/got" || actual=$?
    test "$expected" = "$actual" || { echo "$cmd status $actual, expected $expected" >&2; exit 1; }
    cmp "$tmp/ref" "$tmp/got" || { echo "failed $cmd $*" >&2; exit 1; }
}
compare echo -n a '' b
compare echo
compare basename -d /foo
compare basename /a/b.txt .txt
compare cleanname -d /a/b ../c /x //x/./y/..
compare cleanname ../a/../../b 'a//b/' .
for cmd in cat wc md5sum sha1sum; do
    compare "$cmd"
    compare "$cmd" "$tmp/input" src/main.zig
done
compare wc -lwrbc
compare wc -rb "$tmp/input" src/main.zig
compare sleep 0
compare fsize . "$tmp/input"
compare mtime "$tmp/input"
"$nine" mkdir -pm700 "$tmp/d/sub"
test -d "$tmp/d/sub"
test "$(find "$tmp/d" -perm 0700 | wc -l)" -eq 2
compare mkdir -p "$tmp/d/sub"
if "$nine" mkdir "$tmp/d" 2>/dev/null; then exit 1; fi
if "$nine" touch -c "$tmp/created" 2>/dev/null; then exit 1; fi
test ! -e "$tmp/created"
"$nine" touch -t 1234567890 "$tmp/created"
test "$("$nine" mtime "$tmp/created")" = " 1234567890 $tmp/created"
cp "$tmp/input" "$tmp/got"
"$nine" touch -ct0x1234 "$tmp/input"
cmp "$tmp/input" "$tmp/got"
test "$("$nine" mtime "$tmp/input")" = "       4660 $tmp/input"
compare mtime "$tmp/input" "$tmp/created"

# A binary 9P2000 conversation. The attached user can read and write the
# initial "file" regardless of the account running the comparison.
{
    # version, attach fid 1, walk to "file" on fid 2, open read/write
    printf '\023\000\000\000d\377\377\000\040\000\000\006\0009P2000'
    printf '\024\000\000\000h\001\000\001\000\000\000\377\377\377\377\001\000u\000\000'
    printf '\027\000\000\000n\002\000\001\000\000\000\002\000\000\000\001\000\004\000file'
    printf '\014\000\000\000p\003\000\002\000\000\000\002'
    # write "abc" at offset 2, read back with the zero-filled gap, clunk
    printf '\032\000\000\000v\004\000\002\000\000\000\002\000\000\000\000\000\000\000\003\000\000\000abc'
    printf '\027\000\000\000t\005\000\002\000\000\000\000\000\000\000\000\000\000\000\005\000\000\000'
    printf '\013\000\000\000x\006\000\002\000\000\000'
} > "$tmp/input"
# Upstream forks a child. A pipe keeps the comparison waiting for its EOF.
"$ref/ramfs" -i < "$tmp/input" 2>/dev/null | cat > "$tmp/ref"
"$nine" ramfs -i < "$tmp/input" > "$tmp/got"
cmp "$tmp/ref" "$tmp/got"
test "$(wc -c < "$tmp/got")" -eq 119

compare cal sept 1752
compare cal feb 1900
compare cal 2024
compare date -n 0x1234
compare date -u 0
compare date -u 951782400
compare date -u -- -1
compare calendar -ydp 10 "$tmp/input"
printf "inch\\ncm\\n3 meters²\\ncm²\\n32 °F\\n°C\\n" > "$tmp/input"
compare units -v
compare units src/data/units
printf "1 2 start\\n10 200 end\\n" > "$tmp/input"
compare graph -x l -y l -g 1
printf "0 1 2\\n1 2 3\\n2 4 8\\n" > "$tmp/input"
compare graph -o 2 -m -1 -p rb
compare hoc -e "x=2" -e "x^3" -e "_+1"
compare hoc -e "func fac(n) if(n<=1) return 1 else return n*fac(n-1)" -e "fac(10)"
compare hoc -e "for(i=1;i<=3;i++) print i"
printf "10k 3vp 1 3/p 1.5 2^p 2 _3^p 2 3%%p\\n" > "$tmp/input"
compare dc
printf "[la1+dsa*pla10>y]sy\\n0sa1\\nlyx\\n" > "$tmp/input"
compare dc
compare seq -w 0 .05 .1
compare seq 3 -2 -1
compare seq -f '%.2e%%' 1
compare seq 999999 1000000
compare ascii
compare ascii -8b2
compare ascii -n é
compare ascii -dt 65 66 255
compare unicode -n 'A日😀' 'λ'
compare unicode 0041 65e5 1f600
compare unicode -t 0x41 0 10ffff
compare unicode 0030-0039 1f600-1f601
printf 'abcdef\000123456\000日本語の文字\n\377bad\302' > "$tmp/input"
compare unutf
compare strings
compare strings IDEA.md "$tmp/input"
compare strings src/main.zig
