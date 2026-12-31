#!/bin/sh
# Optional differential tests against an installed plan9port tree.
set -eu
ref=${PLAN9:-../plan9port}/bin
nine=${NINE:-zig-out/bin/9}
tmp=$(mktemp -d)
trap 'rm -f "$tmp/err" "$tmp/referr" "$tmp/lines" "$tmp/ref" "$tmp/got" "$tmp/input" "$tmp/created"; rmdir "$tmp/d/sub" "$tmp/d" "$tmp"' EXIT
printf 'a\rb\t\342\202\254\n\000\377\360\237\230\200\302' > "$tmp/input"
compare() {
    cmd=$1
    shift
    expected=0
    actual=0
    "$ref/$cmd" "$@" < "$tmp/input" > "$tmp/ref" 2>"$tmp/referr" || expected=$?
    "$nine" "$cmd" "$@" < "$tmp/input" > "$tmp/got" 2>"$tmp/err" || actual=$?
    test "$expected" = "$actual" || { echo "$cmd status $actual, expected $expected" >&2; exit 1; }
    cmp "$tmp/ref" "$tmp/got" || { echo "failed $cmd $*" >&2; exit 1; }
    cmp "$tmp/referr" "$tmp/err"
    actual=0
    "$(dirname "$nine")/$cmd" "$@" < "$tmp/input" > "$tmp/got" 2>"$tmp/err" || actual=$?
    test "$expected" = "$actual"
    cmp "$tmp/ref" "$tmp/got"
    cmp "$tmp/referr" "$tmp/err"
}
"$nine"
test "$(PLAN9="$tmp" "$nine" sh -c 'echo "$PLAN9 ${PATH%%:*}"')" = "$tmp $tmp/bin"
actual=0
"$nine" sh -c 'exit 23' || actual=$?
test "$actual" = 23
compare echo -n a '' b
compare echo
compare zerotrunc
compare read
compare read -m
compare read -n2 "$tmp/input" "$tmp/input"
printf "a x\nb x\nc y\nc y\nz" > "$tmp/lines"
for mode in -c -d -u -s; do
    compare uniq "$mode" -1 "$tmp/lines"
    compare uniq "$mode" +1 "$tmp/lines"
done
compare basename -d /foo
compare basename /a/b.txt .txt
compare cleanname -d /a/b ../c /x //x/./y/..
compare cleanname ../a/../../b 'a//b/' .
for cmd in cat wc md5sum sha1sum; do
    compare "$cmd"
    compare "$cmd" "$tmp/input" src/main.zig
done
for cmd in sum freq; do
    compare "$cmd"
    compare "$cmd" "$tmp/input" src/main.zig
done
compare sum -r src/main.zig
compare sum -r5 src/main.zig
compare freq -r
compare freq -xc "$tmp/input"
printf 'a\nb\nc\nd\ntrailing' | "$ref/split" -l2 -f "$tmp/ref"
printf 'a\nb\nc\nd\ntrailing' | "$nine" split -n 2 -f "$tmp/got"
for suffix in aa ab; do
    cmp "$tmp/ref$suffix" "$tmp/got$suffix"
    rm "$tmp/ref$suffix" "$tmp/got$suffix"
done
test ! -e "$tmp/gotac"
printf 'before\nfile One\n1\nfile TWO\n2\n' > "$tmp/lines"
"$ref/split" -ix -e '^file' -f "$tmp/ref" "$tmp/lines"
"$nine" split -ix -e '^file' -f "$tmp/got" "$tmp/lines"
for suffix in aa ab; do
    cmp "$tmp/ref$suffix" "$tmp/got$suffix"
    rm "$tmp/ref$suffix" "$tmp/got$suffix"
done
printf 'file %s/One\n1\n' "$tmp" | "$nine" split -x -e '^file (.*)' -s .txt
test "$(cat "$tmp/One.txt")" = 1
rm "$tmp/One.txt"
"$ref/gzip" -c "$tmp/input" > "$tmp/created"
compare gunzip -t "$tmp/created"
compare gunzip -c "$tmp/created"
"$nine" gzip -c "$tmp/input" > "$tmp/created"
"$ref/gunzip" -c "$tmp/created" > "$tmp/got"
cmp "$tmp/input" "$tmp/got"
rm "$tmp/created"
"$ref/tar" cf "$tmp/created" src/main.zig README.md
compare tar tf "$tmp/created"
compare tar tvf "$tmp/created" src
"$nine" tar cf "$tmp/got" src/main.zig README.md
"$ref/tar" tf "$tmp/got" > "$tmp/ref"
"$nine" tar tf "$tmp/got" > "$tmp/err"
cmp "$tmp/ref" "$tmp/err"
"$nine" tar rf "$tmp/got" tests/compare.sh
"$ref/tar" tf "$tmp/got" > "$tmp/ref"
test "$(tail -1 "$tmp/ref")" = tests/compare.sh
"$nine" tar czf "$tmp/created" README.md
tarbin=$(cd "$(dirname "$nine")" && pwd)/tar
(cd "$tmp" && "$tarbin" xzf created)
cmp README.md "$tmp/README.md"
rm "$tmp/README.md" "$tmp/created"
"$ref/bzip2" -c src/main.zig > "$tmp/created"
compare bunzip2 -c "$tmp/created"
"$nine" bzip2 -1c src/main.zig > "$tmp/created"
"$ref/bunzip2" -c "$tmp/created" > "$tmp/got"
cmp src/main.zig "$tmp/got"
rm "$tmp/created"
"$nine" zip -f "$tmp/created" README.md src/main.zig
compare unzip -tvf "$tmp/created"
compare unzip -cf "$tmp/created" src
compare unzip -stf "$tmp/created"
"$ref/unzip" -cf "$tmp/created" src/main.zig > "$tmp/got"
cmp src/main.zig "$tmp/got"
"$nine" zip README.md | "$ref/unzip" -sc > "$tmp/got"
cmp README.md "$tmp/got"
rm "$tmp/created"
"$ref/zip" README.md | "$nine" unzip -sc > "$tmp/got"
cmp README.md "$tmp/got"
rm -f "$tmp/ref" "$tmp/got"
mkdir "$tmp/cdsrc"
printf 'cd image test' > "$tmp/cdsrc/hello.txt"
printf '+\n' > "$tmp/lines"
"$ref/dump9660" -M9 -p "$tmp/lines" -s "$tmp/cdsrc" "$tmp/ref"
"$nine" mk9660 -9 -s "$tmp/cdsrc" "$tmp/got"
# Compare payload, file records and both path tables, excluding directory times.
for which in ref got; do
    dd if="$tmp/$which" bs=2048 skip=18 count=1 of="$tmp/$which.data" 2>/dev/null
    dd if="$tmp/$which" bs=1 skip=38980 2>/dev/null >> "$tmp/$which.data"
done
cmp "$tmp/ref.data" "$tmp/got.data"
# Read a slice of the reference image over 9P and reject write access.
{
    printf '\023\000\000\000d\377\377\000\040\000\000\006\0009P2000'
    printf '\024\000\000\000h\001\000\001\000\000\000\377\377\377\377\001\000u\000\000'
    printf '\034\000\000\000n\002\000\001\000\000\000\002\000\000\000\001\000\011\000hello.txt'
    printf '\014\000\000\000p\003\000\002\000\000\000\002'
    printf '\014\000\000\000p\004\000\002\000\000\000\000'
    printf '\027\000\000\000t\005\000\002\000\000\000\003\000\000\000\000\000\000\000\012\000\000\000'
} > "$tmp/isoreq"
"$nine" 9660srv -s -f "$tmp/ref" < "$tmp/isoreq" > "$tmp/isorep"
grep -a -q 'permission denied' "$tmp/isorep"
test "$(tail -c 10 "$tmp/isorep")" = 'image test'
if "$nine" 9660srv -s -f "$tmp/isoreq" </dev/null 2>/dev/null; then exit 1; fi
rm "$tmp/isoreq" "$tmp/isorep" "$tmp/ref.data" "$tmp/got.data" "$tmp/cdsrc/hello.txt"
rmdir "$tmp/cdsrc"
compare compress
compare compress -cC -b12 src/main.zig
"$ref/compress" -c src/main.zig > "$tmp/created.Z"
compare zcat "$tmp/created.Z"
compare uncompress -c "$tmp/created.Z"
rm "$tmp/created.Z"
compare file
compare file -m
compare file src src/main.zig README.md tests/compare.sh "$tmp/input"
compare file -m src src/main.zig README.md tests/compare.sh "$tmp/input"
compare ls -dsmqF src README.md
compare ls -lr src
compare ls -p src/main.zig tests/compare.sh
compare ls -n src
compare du -s src
compare du -an src README.md
compare du -b2k src/main.zig
compare du -aq src
compare du -t README.md
compare dd
compare dd -bs 6 -conv swab,sync
compare dd -ibs 3 -obs 4 -skip 1 -count 2
compare dd -conv block,ucase -cbs 4
compare dd -conv ascii -cbs 5
compare dd -conv ebcdic -quiet 1
compare dd -conv ibm -cbs 8
compare dd -if src/main.zig -bs 2x3 -iseek 1 -count 5
compare xd
compare xd -ao -bo -2d -lx -vo
compare xd -c -R "$tmp/input" src/main.zig
compare xd -s -S -ad -8
compare tail -n +2 src/main.zig
compare tail -2r
compare tail -c 5
compare tail -c+1024
compare tail -1b src/main.zig
compare tail -r src/main.zig
cat src/main.zig | "$nine" tail -3 > "$tmp/got"
"$ref/tail" -3 src/main.zig > "$tmp/ref"
cmp "$tmp/ref" "$tmp/got"
compare tee -iu "$tmp/created"
cmp "$tmp/input" "$tmp/created"
"$nine" tee -a "$tmp/created" < "$tmp/input" > "$tmp/got"
cat "$tmp/input" "$tmp/input" > "$tmp/ref"
cmp "$tmp/ref" "$tmp/created"
rm "$tmp/created"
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
compare strings README.md "$tmp/input"
compare strings src/main.zig

printf 'a\na\nc\nd\n' > "$tmp/input"
printf 'a\nb\nc\nd\n' > "$tmp/created"
compare cmp -L "$tmp/input" "$tmp/created"
compare cmp -s "$tmp/input" "$tmp/created"
compare cmp -l "$tmp/input" "$tmp/created"
compare cmp "$tmp/input" "$tmp/created" 0x4 04
compare cmp "$tmp/input" "$tmp/created" 2
compare comm - "$tmp/created"
compare comm -11 -2 "$tmp/input" "$tmp/created"
compare comm -3 "$tmp/input" "$tmp/created"

compare look aardv
compare look -x AARDVARK
printf 'a\nA-b\nabacus\nb\nc\n' > "$tmp/created"
compare look -df ab "$tmp/created"
compare look -dft- a "$tmp/created"
compare look -fx z "$tmp/created"
printf 'ab\nb\nz\n' > "$tmp/input"
compare look -idf "$tmp/created"
printf '%s\n' -3 -2.1 0 1 2 2.00 23 > "$tmp/input"
compare look -n 02 "$tmp/input"
(
    export flagfmt='a,b,c from to' args='files ...'
    compare getflags -acfoo "it's" 'x y' ''
    compare getflags -c missing
    compare getflags -z
    expected=0
    actual=0
    "$ref/usage" bin/tool 2>"$tmp/ref" || expected=$?
    "$nine" usage bin/tool 2>"$tmp/got" || actual=$?
    test "$expected" = "$actual"
    cmp "$tmp/ref" "$tmp/got"
)

printf 'a one\na two\nb three\nd four\n' > "$tmp/input"
printf 'a x\na y\nc z\nd w\n' > "$tmp/created"
compare join "$tmp/input" "$tmp/created"
compare join -a1 -a2 -e NA -o 0,1.2,2.2 - "$tmp/created"
printf 'one:a\ntwo:a\nthree:b\n' > "$tmp/input"
printf 'a:x\nb:y\nc:z\n' > "$tmp/created"
compare join -t: -1 2 -a2 -o 0 1.1 2.2 "$tmp/input" "$tmp/created"
