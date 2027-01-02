#!/bin/sh
# Optional differential tests against an installed plan9port tree.
set -eu
ref=${PLAN9:-../plan9port}/bin
nine=${NINE:-zig-out/bin/9}
tmp=$(mktemp -d)
trap 'rm -f "$tmp/link" "$tmp/dangling" "$tmp/err" "$tmp/referr" "$tmp/lines" "$tmp/ref" "$tmp/got" "$tmp/input" "$tmp/created"; rmdir "$tmp/d/sub" "$tmp/d" "$tmp"' EXIT
printf 'a\rb\t\342\202\254\n\000\377\360\237\230\200\302' > "$tmp/input"
compare() {
    cmd=$1
    shift
    expected=0
    actual=0
    if [ "$cmd" = tar ]; then
        # tar includes argv[0] in diagnostics. Invoke both versions as tar.
        test -x "$ref/tar"
        PATH="$ref:$PATH" tar "$@" < "$tmp/input" > "$tmp/ref" 2>"$tmp/referr" || expected=$?
    else
        "$ref/$cmd" "$@" < "$tmp/input" > "$tmp/ref" 2>"$tmp/referr" || expected=$?
    fi
    "$nine" "$cmd" "$@" < "$tmp/input" > "$tmp/got" 2>"$tmp/err" || actual=$?
    test "$expected" = "$actual" || { echo "$cmd status $actual, expected $expected" >&2; exit 1; }
    cmp "$tmp/ref" "$tmp/got" || { echo "failed $cmd $*" >&2; exit 1; }
    cmp "$tmp/referr" "$tmp/err"
    actual=0
    "$(dirname "$nine")/$cmd" "$@" < "$tmp/input" > "$tmp/got" 2>"$tmp/err" || actual=$?
    test "$expected" = "$actual" || { echo "direct $cmd returned $actual, expected $expected" >&2; exit 1; }
    cmp "$tmp/ref" "$tmp/got"
    cmp "$tmp/referr" "$tmp/err"
}
"$nine"
test "$(PLAN9="$tmp" "$nine" sh -c 'echo "$PLAN9 ${PATH%%:*}"')" = "$tmp $tmp/bin"
actual=0
"$nine" sh -c 'exit 23' || actual=$?
test "$actual" = 23
compare u sh -c 'echo ok'
test "$("$(dirname "$nine")/9.rc" echo ok)" = ok
test "$(PLAN9="$tmp" "$nine" u.rc sh -c 'echo "${PATH##*:}"')" = "$tmp/bin"
compare echo -n a '' b
compare echo
(
    export PLAN9="$(cd "$ref/.." && pwd)"
    compare man -w echo 9p
    compare man -w 1 basename
    compare man echo
    compare man -n 1 basename
    compare troff -N -man "$PLAN9/man/man1/echo.1"
    compare lookman unicode
    compare lookman file system
    export PATH="$PLAN9/bin:$PATH"
    compare doctype man/man1/echo.1
    printf ".G1\n.EQ\n.TS\n.PP\n" > "$tmp/lines"
    compare doctype -n "$tmp/lines"
    printf ".so %s\n.nx %s\nignored\n" "$tmp/lines" "$tmp/lines" > "$tmp/created"
    compare soelim "$tmp/created"
    printf ".   x\n.  xx\n'\tZ\n.    €\na\000b\n" > "$tmp/lines"
    printf ".so %s\n . so %s\n.nx %s\nignored\n" "$tmp/absent" "$tmp/lines" "$tmp/absent" > "$tmp/created"
    compare soelim "$tmp/created"
    compare soelim "$tmp/lines" "$tmp/absent" "$tmp/created"
    printf ".nx %s\nignored\n" "$tmp/lines" > "$tmp/created"
    compare soelim "$tmp/created" "$tmp/lines"
    printf ".so %s\n.nx %s\nignored\n" "$tmp/absent2" "$tmp/lines" > "$tmp/created"
    compare soelim "$tmp/created" "$tmp/absent" "$tmp/absent2"
    printf 'ordinary text\n' > "$tmp/lines"
    compare doctype "$tmp/lines"
    compare doctype "$tmp/absent" "$tmp/lines"
    compare doctype "$tmp"
    printf '.begin other\n' > "$tmp/lines"
    compare doctype "$tmp/lines"
    printf '.TH€a\n' > "$tmp/lines"
    compare doctype "$tmp/lines"
    printf '.TH€ab\n.PP\n' > "$tmp/lines"
    compare doctype "$tmp/lines"
    compare doctype "$tmp/absent" "$tmp/lines" "$tmp/absent2"
    printf '.EQ' > "$tmp/created"
    compare doctype "$tmp/created" "$tmp/lines"
    compare doctype "$tmp/lines" "$tmp/created"
    printf '.G1\n.TS\n.EQ\n|reference\n.BM\n.PI\n' > "$tmp/created"
    compare doctype -n -T -x -y "$tmp/created"
    rm -f "$tmp/created"
)
compare rc -c 'echo hello | cat'
compare rc -c 'x=(a b); echo $x $#x $x(2)'
compare rc -c 'fn f { echo $1 }; for(i in a b) f $i'
compare rc -c 'if (~ a a) echo yes; if not echo no'
compare rc -c 'echo hello > $1; echo there >> $1; cat < $1' "$tmp/lines"
compare rc -c 'exit 2'
compare rc -c 'x=`{echo a b}; echo $#x $x; echo `{echo hello | cat}'
compare rc -c 'cd /; pwd'
compare rc -c 'shift; echo $*' a b c
(
    export PLAN9="$(cd "$ref/.." && pwd)"
    export PATH="$PLAN9/bin:$PATH"
    printf "aa\nbb\nc\nd\ne\n" > "$tmp/lines"
    compare mc -6 "$tmp/lines"
    compare lc README.md build.zig
    printf "xx\bZ\n" > "$tmp/lines"
    compare nobs "$tmp/lines"
)
(
    export NAMESPACE="$tmp/directory"
    compare namespace
    unset NAMESPACE DISPLAY
    compare namespace
)
compare zerotrunc
compare read
compare read -m
compare read -n2 "$tmp/input" "$tmp/input"
printf "a x\nb x\nc y\nc y\nz" > "$tmp/lines"
for mode in -c -d -u -s; do
    compare uniq "$mode" -1 "$tmp/lines"
    compare uniq "$mode" +1 "$tmp/lines"
done
compare basename
compare basename -d
compare basename a b c
compare basename -d /foo
compare basename "$(printf 'a/xx\377')"
compare basename "$(printf 'x\200y/z')" z
compare basename -d 'C:/a b/δ' ignored
compare basename 'C:\dir\foo.txt' .txt
compare basename /a/b/ b
compare basename .txt .txt
compare basename /a/b.txt .txt
compare cleanname
compare cleanname -d
compare cleanname -x path
compare cleanname -d/dir -- -file "" ../../x
compare cleanname "$(printf 'x\200y/./z')" "$(printf 'a/\342\202')"
compare cleanname -d "$(printf 'x\342')" ./file
compare cleanname -d /a/b ../c /x //x/./y/..
compare cleanname ../a/../../b 'a//b/' .
for cmd in cat wc md5sum sha1sum; do
    compare "$cmd"
    compare "$cmd" "$tmp/input" src/main.zig
    compare "$cmd" "$tmp/input" "$tmp/missing" "$tmp/input"
    compare "$cmd" "$tmp" "$tmp/input"
    compare "$cmd" "$tmp/input/not-directory"
done
compare md5sum -x
compare sha1sum -x
compare wc -lwrbc "$tmp/input"
for cmd in sum freq; do
    compare "$cmd"
    compare "$cmd" "$tmp/input" src/main.zig
done
compare sum -r src/main.zig
compare sum -r5 src/main.zig
compare freq -r
compare freq -xc "$tmp/input"
compare freq "$tmp/missing" "$tmp/input"
compare freq -r "$tmp"
compare tee "$tmp/missing/output"
if "$nine" sum "$tmp/missing" > "$tmp/got" 2>"$tmp/err"; then exit 1; fi
test "$(cat "$tmp/err")" = "sum: $tmp/missing: No such file or directory"
sumcmd=$(dirname "$nine")/sum
if "$sumcmd" -Z 2>"$tmp/err"; then exit 1; fi
test "$(cat "$tmp/err")" = "Usage: $sumcmd [-r5] [files]"
printf 'a\nb\nc\nd\ntrailing' | "$ref/split" -l2 -f "$tmp/ref"
printf 'a\nb\nc\nd\ntrailing' | "$nine" split -n 2 -f "$tmp/got"
for suffix in aa ab; do
    cmp "$tmp/ref$suffix" "$tmp/got$suffix"
    rm "$tmp/ref$suffix" "$tmp/got$suffix"
done
test ! -e "$tmp/gotac"
compare split "$tmp/missing"
compare split -f "$tmp/missing/piece"
for pattern in '[' '[a-]' 'a(' 'a)' 'a|' '*' '+' '?'; do
    compare split -e "$pattern" -f "$tmp/piece"
done
printf 'a\nb\n' | "$ref/split" -e '' -f "$tmp/ref"
printf 'a\nb\n' | "$nine" split -e '' -f "$tmp/got"
for suffix in aa ab; do
    cmp "$tmp/ref$suffix" "$tmp/got$suffix"
    rm "$tmp/ref$suffix" "$tmp/got$suffix"
done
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
compare gzip -vc "$tmp/input" "$tmp/lines" "$tmp/input"
compare gzip -c "$tmp/absent" "$tmp/input" "$tmp/lines"
compare gunzip -c "$tmp/created" "$tmp/created"
compare gunzip -t "$tmp/created"
(
    export PATH="$ref:$PATH"
    compare gzip -td "$tmp/created"
    compare gzip -c1d "$tmp/created"
    compare gzip -dt "$tmp/created"
)
# On stdin, table mode emits each member's bytes before the name.
cat "$tmp/created" "$tmp/created" > "$tmp/lines"
"$ref/gunzip" -t < "$tmp/lines" > "$tmp/ref"
"$nine" gunzip -t < "$tmp/lines" > "$tmp/got"
cmp "$tmp/ref" "$tmp/got"
compare gunzip -c "$tmp/created"
"$nine" gzip -c "$tmp/input" > "$tmp/created"
"$nine" gzip -DDDc "$tmp/input" > "$tmp/got" 2>"$tmp/err"
cmp "$tmp/created" "$tmp/got"
grep -q '^block: bytes=' "$tmp/err"
grep -q 'lit 61 a' "$tmp/err"
"$ref/gzip" -DDDc "$tmp/input" > "$tmp/ref" 2>"$tmp/referr"
cmp "$tmp/referr" "$tmp/err"
# libflate totals span both block boundaries and calls in the same process.
refgzip=$(cd "$ref" && pwd)/gzip
ninebin=$(cd "$(dirname "$nine")" && pwd)/$(basename "$nine")
(
    cd "$tmp"
    trap 'rm -f input.gz lines.gz' EXIT
    awk 'BEGIN { for(i=0; i<8000; i++) print "abcdefghi" }' > lines
    for debug in -D -DD -DDD; do
        "$refgzip" "$debug" input lines 2>referr
        "$ninebin" gzip "$debug" input lines 2>err
        cmp referr err
    done
)
for payload in '' abc 'hello world' mississippi abcdefabcdefabcdefabc; do
    printf %s "$payload" | "$ref/gzip" -Dc > "$tmp/ref" 2>"$tmp/referr"
    printf %s "$payload" | "$nine" gzip -Dc > "$tmp/got" 2>"$tmp/err"
    cmp "$tmp/referr" "$tmp/err"
done
"$ref/gunzip" -c "$tmp/created" > "$tmp/got"
cmp "$tmp/input" "$tmp/got"
# A broken header following a valid member keeps the completed output.
cat "$tmp/created" "$tmp/created" > "$tmp/lines"
printf 'garbage' >> "$tmp/lines"
compare gunzip -c "$tmp/lines"
compare gunzip -t "$tmp/lines"
# Distinguish deflate payload errors from truncated gzip metadata.
for payload in '\003' '\007' '\001\003\000\374\377ab' '\003\002\000'; do
    printf '\037\213\010\000\000\000\000\000\000\000%b' "$payload" > "$tmp/created"
    compare gunzip -c "$tmp/created"
done
rm "$tmp/created"
compare tar t
compare tar tf "$tmp/input"
compare tar tf "$tmp/absent"
compare tar rf "$tmp/absent" README.md
compare tar cf "$tmp/absent/archive" README.md
dd if=/dev/zero of="$tmp/created" bs=512 count=1 2>/dev/null
compare tar tf "$tmp/created"
printf 'bad' | dd of="$tmp/created" conv=notrunc 2>/dev/null
compare tar tf "$tmp/created"
compare tar rf "$tmp/created" README.md
dd if=/dev/zero of="$tmp/ref" bs=512 count=1 2>/dev/null
printf 'bad' | dd of="$tmp/ref" conv=notrunc 2>/dev/null
cmp "$tmp/created" "$tmp/ref"
# A short initial record sets the blocking factor when appending.
dd if=/dev/zero of="$tmp/created" bs=512 count=3 2>/dev/null
cp "$tmp/created" "$tmp/got"
PATH="$ref:$PATH" tar rf "$tmp/created" "$tmp/input" 2>"$tmp/referr"
"$nine" tar rf "$tmp/got" "$tmp/input" 2>"$tmp/err"
cmp "$tmp/created" "$tmp/got"
cmp "$tmp/referr" "$tmp/err"
# Header checksums count the eight checksum bytes as spaces. The trailing
# letters in these octal fields are deliberately outside the numeric prefix.
dd if=/dev/zero of="$tmp/created" bs=10240 count=1 2>/dev/null
printf 'member' | dd of="$tmp/created" conv=notrunc 2>/dev/null
printf '\t644x' | dd of="$tmp/created" bs=1 seek=100 conv=notrunc 2>/dev/null
printf '3z' | dd of="$tmp/created" bs=1 seek=124 conv=notrunc 2>/dev/null
printf '%s' '-1' | dd of="$tmp/created" bs=1 seek=136 conv=notrunc 2>/dev/null
printf '2642q' | dd of="$tmp/created" bs=1 seek=148 conv=notrunc 2>/dev/null
compare tar tvf "$tmp/created"
printf '\377\000' | dd of="$tmp/created" bs=1 seek=124 conv=notrunc 2>/dev/null
printf '2764q' | dd of="$tmp/created" bs=1 seek=148 conv=notrunc 2>/dev/null
compare tar tvf "$tmp/created"
compare tar tf "$tmp/created" absent
longname="$tmp/$(printf '%0101d' 1)"
printf data > "$longname"
compare tar cv "$longname" "$tmp/input"
compare tar cvP "$longname" "$tmp/input"
rm "$longname"
"$ref/tar" cf "$tmp/created" ./src//main.zig README.md
compare tar tf "$tmp/created" src/main.zig
compare tar tf "$tmp/created" ./src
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
# The z flag only pushes a filter for named archives.
compare tar cz "$tmp/input"
compare tar tz
"$ref/tar" c "$tmp/input" | "$ref/gzip" > "$tmp/ref"
"$nine" tar czf "$tmp/created" "$tmp/input"
# gzip reads the wall clock when used as a filter.
for file in "$tmp/ref" "$tmp/created"; do
    dd if=/dev/zero of="$file" bs=1 seek=4 count=4 conv=notrunc 2>/dev/null
done
cmp "$tmp/ref" "$tmp/created"
compare tar tzf "$tmp/created"
printf bad >> "$tmp/created"
compare tar tzf "$tmp/created"
# One tar stream may span independent gzip members.
"$ref/tar" c "$tmp/input" > "$tmp/ref"
dd if="$tmp/ref" bs=512 count=1 2>/dev/null | "$ref/gzip" > "$tmp/created"
dd if="$tmp/ref" bs=512 skip=1 2>/dev/null | "$ref/gzip" >> "$tmp/created"
"$ref/tar" tf "$tmp/ref" > "$tmp/err"
"$nine" tar tzf "$tmp/created" > "$tmp/got" 2>"$tmp/referr"
cmp "$tmp/err" "$tmp/got"
"$nine" tar czf "$tmp/created" README.md
tarbin=$(cd "$(dirname "$nine")" && pwd)/tar
(cd "$tmp" && "$tarbin" xzf created)
cmp README.md "$tmp/README.md"
rm "$tmp/README.md" "$tmp/created"
# A failing filter reports its own diagnostics before tar reaches EOF.
printf bad > "$tmp/created.tar.Z"
compare tar tf "$tmp/created.tar.Z"
printf '\037\235\221' > "$tmp/created.tar.Z"
compare tar tf "$tmp/created.tar.Z"
rm "$tmp/created.tar.Z"
printf bad > "$tmp/created.tbz2"
compare tar tf "$tmp/created.tbz2"
# A checksum failure still delivers the partial record to tar.
dd if=/dev/zero bs=512 count=1 2>/dev/null | "$ref/bzip2" > "$tmp/created.tbz2"
printf '\000\000\000\000' | dd of="$tmp/created.tbz2" bs=1 seek=10 conv=notrunc 2>/dev/null
compare tar tf "$tmp/created.tbz2"
rm "$tmp/created.tbz2"
for suffix in tar.Z tbz2 tgz; do
    archive="$tmp/created.$suffix"
    "$nine" tar czf "$archive" README.md
    case "$suffix" in
        tar.Z) "$ref/zcat" "$archive" > "$tmp/ref" ;;
        tbz2) "$ref/bunzip2" -c "$archive" > "$tmp/ref" ;;
        tgz) "$ref/gunzip" -c "$archive" > "$tmp/ref" ;;
    esac
    "$ref/tar" tf "$tmp/ref" > "$tmp/err"
    "$nine" tar tf "$archive" > "$tmp/got"
    cmp "$tmp/err" "$tmp/got"
    (cd "$tmp" && "$tarbin" xf "created.$suffix")
    cmp README.md "$tmp/README.md"
    rm "$tmp/README.md" "$archive"
done
compare bzip2 -c src/main.zig
compare bzip2 -vc "$tmp/input" src/main.zig "$tmp/input"
compare bzip2 -c "$tmp/absent" "$tmp/input" "$tmp/input"
dd if=/dev/zero of="$tmp/created" bs=10240 count=1 2>/dev/null
compare bzip2 -c "$tmp/created"
"$ref/bzip2" -c src/main.zig > "$tmp/created"
compare bunzip2 -c "$tmp/created"
compare bunzip2 -9fcq "$tmp/created" "$tmp/created"
# A damaged block CRC leaves the last Biobuf pending. A subsequent
# decode replaces it, while a failed open leaves it for the exit flush.
printf '\000\000\000\000' | dd of="$tmp/created" bs=1 seek=10 conv=notrunc 2>/dev/null
compare bunzip2 -c "$tmp/created" "$tmp/created"
compare bunzip2 -c "$tmp/created" "$tmp/absent"
printf 'BZh0' > "$tmp/created"
compare bunzip2 -c "$tmp/created"
compare bunzip2 -c "$tmp/absent" "$tmp/created"
"$nine" bzip2 -1c src/main.zig > "$tmp/created"
"$ref/bunzip2" -c "$tmp/created" > "$tmp/got"
cmp src/main.zig "$tmp/got"
rm "$tmp/created"
compare zip -v "$tmp/lines" "$tmp/absent"
compare zip -f "$tmp/created" "$tmp/lines" "$tmp/absent"
test ! -e "$tmp/created"
compare zip "$tmp/input/absent"
compare unzip -scf "$tmp/input"
printf 'PK\003\004' > "$tmp/created"
compare unzip -stf "$tmp/created"
"$nine" zip -f "$tmp/created" README.md src/main.zig
"$nine" zip -Df "$tmp/got" README.md src/main.zig 2>"$tmp/err"
cmp "$tmp/created" "$tmp/got"
grep -q 'matches=.*eof=1' "$tmp/err"
compare zip -v "$tmp/input" "$tmp/lines"
compare unzip -tvf "$tmp/created"
compare unzip -tvvf "$tmp/created" src
compare unzip -stvvf "$tmp/created" README.md
compare unzip -cvvf "$tmp/created" README.md
compare unzip -cf "$tmp/created" src
compare unzip -stf "$tmp/created"
"$ref/unzip" -cf "$tmp/created" src/main.zig > "$tmp/got"
cmp src/main.zig "$tmp/got"
"$nine" zip README.md | "$ref/unzip" -sc > "$tmp/got"
cmp README.md "$tmp/got"
# Damaged local metadata ends a stream but permits seeking to the next member.
for offset in 14 18 22 8 0; do
    printf '\201\202\203\004' | dd of="$tmp/created" bs=1 seek="$offset" conv=notrunc 2>/dev/null
    compare unzip -cf "$tmp/created"
    compare unzip -stf "$tmp/created"
    "$nine" zip -f "$tmp/created" README.md src/main.zig
done
# Classic ZIP stores the end record in the last 22 bytes. The original
# reports inconsistent disk/count/size fields but still visits the entries.
footer=$(($(wc -c < "$tmp/created") - 22))
for offset in 4 10 12 16 20 0; do
    printf '\003\000' | dd of="$tmp/created" bs=1 seek="$((footer + offset))" conv=notrunc 2>/dev/null
    compare unzip -tvvf "$tmp/created"
    "$nine" zip -f "$tmp/created" README.md src/main.zig
done
printf 'comment' >> "$tmp/created"
compare unzip -tf "$tmp/created"
rm "$tmp/created"
"$ref/zip" README.md | "$nine" unzip -sc > "$tmp/got"
cmp README.md "$tmp/got"
rm -f "$tmp/ref" "$tmp/got"
mkdir "$tmp/cdsrc"
printf 'cd image test' > "$tmp/cdsrc/hello.txt"
printf '+\n' > "$tmp/lines"
# Update each other's dump image. The three immutable snapshots must use
# the same file extent regardless of which implementation wrote it first.
for flags in -9cj -r; do
    "$ref/dump9660" "$flags" -n 1735819200 -p "$tmp/lines" -s "$tmp/cdsrc" "$tmp/ref"
    "$nine" dump9660 -n 1735905600 -s "$tmp/cdsrc" "$tmp/ref"
    "$ref/dump9660" -n 1735992000 -p "$tmp/lines" -s "$tmp/cdsrc" "$tmp/ref"
    "$nine" dump9660 "$flags" -n 1735819200 -s "$tmp/cdsrc" "$tmp/got"
    "$ref/dump9660" -n 1735905600 -p "$tmp/lines" -s "$tmp/cdsrc" "$tmp/got"
    "$nine" dump9660 -n 1735992000 -s "$tmp/cdsrc" "$tmp/got"
    for which in ref got; do
        test "$(LC_ALL=C grep -ao 'plan 9 dump cd' "$tmp/$which" | wc -l)" -eq 4
        test "$(LC_ALL=C grep -ao 'cd image test' "$tmp/$which" | wc -l)" -eq 1
        rm "$tmp/$which"
    done
done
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
    printf '\024\000\000\000h\001\000\001\000\000\000\201\202\203\004\001\000u\000\000'
    printf '\034\000\000\000n\002\000\001\000\000\000\002\000\000\000\001\000\011\000hello.txt'
    printf '\014\000\000\000p\003\000\002\000\000\000\002'
    printf '\014\000\000\000p\004\000\002\000\000\000\000'
    printf '\027\000\000\000t\005\000\002\000\000\000\003\000\000\000\000\000\000\000\012\000\000\000'
} > "$tmp/isoreq"
"$nine" 9660srv -s -f "$tmp/ref" < "$tmp/isoreq" > "$tmp/isorep"
grep -a -q 'permission denied' "$tmp/isorep"
test "$(tail -c 10 "$tmp/isorep")" = 'image test'
if "$nine" 9660srv -s -f "$tmp/isoreq" </dev/null 2>/dev/null; then exit 1; fi
rm "$tmp/ref" "$tmp/got"
"$ref/dump9660" -Mr -p "$tmp/lines" -s "$tmp/cdsrc" "$tmp/ref"
"$nine" mk9660 -r -s "$tmp/cdsrc" "$tmp/got"
# Compare the file record through NM, omitting volatile TF access times.
for which in ref got; do
    dd if="$tmp/$which" bs=1 skip=39176 count=97 of="$tmp/$which.data" 2>/dev/null
done
cmp "$tmp/ref.data" "$tmp/got.data"
"$nine" 9660srv -s -f "$tmp/got" < "$tmp/isoreq" > "$tmp/isorep"
test "$(tail -c 10 "$tmp/isorep")" = 'image test'
rm "$tmp/ref" "$tmp/got"
(cd "$tmp/cdsrc" && "$tarbin" cf "$tmp/created" hello.txt)
"$nine" fs/tarfs -i "$tmp/created" < "$tmp/isoreq" > "$tmp/isorep"
test "$(tail -c 10 "$tmp/isorep")" = 'image test'
printf '0707070000000000011006440000070000110000010000000000000000100001200000000015hello.txt\000cd image test' > "$tmp/created"
"$(dirname "$nine")/fs/cpiofs" -i "$tmp/created" < "$tmp/isoreq" > "$tmp/isorep"
test "$(tail -c 10 "$tmp/isorep")" = 'image test'
rm "$tmp/created"
(cd "$tmp/cdsrc" && "$(dirname "$tarbin")/zip" -f "$tmp/created" hello.txt)
"$nine" zipfs -i "$tmp/created" < "$tmp/isoreq" > "$tmp/isorep"
test "$(tail -c 10 "$tmp/isorep")" = 'image test'
rm "$tmp/created"
# mkfs -x lists only in archive mode and ignores a partial final line.
printf 'dir d755 - - /\n\tchild 644 - - /hello.txt\nhello.txt' >"$tmp/created"
compare disk/mkfs -axv -z0x20 -s "$tmp/cdsrc" "$tmp/created"
compare disk/mkfs -xd "$tmp/no-copy" -s "$tmp/cdsrc" "$tmp/created"
test ! -e "$tmp/no-copy"
compare disk/mkfs -aa "$tmp/created"
compare disk/mkfs -ad "$tmp/no-copy" "$tmp/created"
compare disk/mkfs -d "$tmp/no-copy" -a "$tmp/created"
compare disk/mkfs -ax -s "$tmp/cdsrc" "$tmp/created" "$tmp/missing proto"
# -D traces each parent visited while backing out of a nested directory.
compare disk/mkfs -Dav -s "$tmp/cdsrc" "$tmp/lines"
printf 'dir d755 - - /\n\tchild 644 - - /hello.txt\nsibling 0644 - - /hello.txt\n' >"$tmp/created"
compare disk/mkfs -Dax -s "$tmp/cdsrc" "$tmp/created"
compare disk/mkfs -Dav -s "$tmp/cdsrc" "$tmp/created"
rm "$tmp/created"
compare disk/mkfs -av -s "$tmp/cdsrc" "$tmp/lines"
"$ref/disk/mkext" -h < "$tmp/got" > "$tmp/created" 2> "$tmp/referr"
"$nine" disk/mkext -h < "$tmp/ref" > "$tmp/got" 2> "$tmp/err"
cmp "$tmp/created" "$tmp/got"
cmp "$tmp/referr" "$tmp/err"
"$(dirname "$nine")/disk/mkext" -h < "$tmp/ref" > "$tmp/got" 2> "$tmp/err"
cmp "$tmp/created" "$tmp/got"
cmp "$tmp/referr" "$tmp/err"
"$nine" mkext -Td "$tmp/copy" < "$tmp/ref" 2> "$tmp/err"
cmp "$tmp/cdsrc/hello.txt" "$tmp/copy/hello.txt"
"$nine" mkfs -rd "$tmp/copy" -s "$tmp/cdsrc" "$tmp/lines" 2> "$tmp/err"
cmp "$tmp/cdsrc/hello.txt" "$tmp/copy/hello.txt"
if printf '/../../bad 644 sys sys 1 0\nend of archive\n' | "$nine" mkext -d "$tmp/copy" 2>/dev/null; then exit 1; fi
rm "$tmp/created" "$tmp/copy/hello.txt" "$tmp/ref" "$tmp/got"
rmdir "$tmp/copy"
mv "$tmp/cdsrc/hello.txt" "$tmp/cdsrc/Boot.bin"
"$ref/dump9660" -Mcb Boot.bin -p "$tmp/lines" -s "$tmp/cdsrc" "$tmp/ref" 2>"$tmp/referr"
"$nine" mk9660 -cb Boot.bin -s "$tmp/cdsrc" "$tmp/got" 2>"$tmp/err"
cmp "$tmp/referr" "$tmp/err"
# Include the boot volume descriptor, boot catalog and file payload.
# Exclude the two timestamped special directory records.
for which in ref got; do
    dd if="$tmp/$which" bs=2048 skip=17 count=4 of="$tmp/$which.data" 2>/dev/null
    dd if="$tmp/$which" bs=1 skip=43076 2>/dev/null >> "$tmp/$which.data"
done
cmp "$tmp/ref.data" "$tmp/got.data"
rm "$tmp/isoreq" "$tmp/isorep" "$tmp/ref.data" "$tmp/got.data" "$tmp/cdsrc/Boot.bin"
rmdir "$tmp/cdsrc"
compare compress
compare compress -cC -b12 src/main.zig
"$ref/compress" -c src/main.zig > "$tmp/created.Z"
compare zcat "$tmp/created.Z"
compare uncompress -c "$tmp/created.Z"
printf '\037\235' > "$tmp/created.Z"
compare zcat "$tmp/created.Z"
printf '\037\235\221' > "$tmp/created.Z"
compare uncompress -c "$tmp/created.Z"
rm "$tmp/created.Z"
compare file
compare file -m
compare file src src/main.zig README.md tests/compare.sh "$tmp/input"
compare file -m src src/main.zig README.md tests/compare.sh "$tmp/input"
printf '%11s %11d %11d %11d %11d ' k8 0 0 8 1 > "$tmp/created"
printf '12345678%11d ' 1 >> "$tmp/created"
compare file "$tmp/created"
compare file -m "$tmp/created"
printf '%11d %11d ' 12 10 >> "$tmp/created"
compare file "$tmp/created"
compare file -m "$tmp/created"
rm "$tmp/created"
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
compare dd -if "$tmp/missing"
compare dd -of "$tmp/missing/file"
compare dd -of "$tmp/missing" -trunc 0
compare dd -of "$tmp"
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
compare tail -n010 src/main.zig
compare tail -n0x10 src/main.zig
compare tail -1rr src/main.zig
compare tail -c2147483648
compare tail -n2 -c3
compare tail -1cr
compare tail "$tmp/missing"
# Cover the source's backward block boundary and a line spanning several blocks.
awk 'BEGIN {printf "z\n"; for (i=0; i<8191; i++) printf "m"}' > "$tmp/lines"
compare tail -1 "$tmp/lines"
printf '\n\n' >> "$tmp/lines"
awk 'BEGIN { for (i=0; i<32769; i++) printf "m"; printf "\nlast" }' >> "$tmp/lines"
compare tail -r "$tmp/lines"
compare tail -2r "$tmp/lines"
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
compare sleep -1
compare sleep 0x0
compare time
if "$nine" time "$tmp/missing" 2>"$tmp/err"; then exit 1; fi
grep -Fq "time: $tmp/missing: No such file or directory" "$tmp/err"
grep -Fq "$tmp/missing  # status=1" "$tmp/err"
test "$(PATH=/nonexistent "$nine" time echo fallback 2>"$tmp/err")" = fallback
"$nine" time /bin/echo timed > "$tmp/got" 2> "$tmp/err"
test "$(cat "$tmp/got")" = timed
grep -q "r .* /bin/echo timed" "$tmp/err"
# Compare just the child status. CPU and elapsed times will differ.
if "$nine" time /bin/sh -c 'kill -USR1 $$' 2>"$tmp/err"; then exit 1; fi
grep -q ' # status= sys: usr1$' "$tmp/err"
compare fsize . "$tmp/input"
compare fsize
compare mtime -x
compare touch -x
compare mkdir -x
compare mkdir "$tmp"
compare touch -c "$tmp/nonexistent"
compare mtime "$tmp/nonexistent" "$tmp/input"
compare fsize "$tmp/nonexistent" "$tmp/input"
ln -s input "$tmp/link"
ln -s nonexistent "$tmp/dangling"
compare test -s "$tmp/dangling"
compare test -f "$tmp/dangling"
compare test "$tmp/link" -nt "$tmp/input"
compare fsize "$tmp/link" "$tmp/dangling"
compare mtime "$tmp/link" "$tmp/dangling"
rm "$tmp/link" "$tmp/dangling"
compare mtime "$tmp/input"
"$nine" mkdir -pm700 "$tmp/d/sub"
test -d "$tmp/d/sub"
test "$(find "$tmp/d" -perm 0700 | wc -l)" -eq 2
compare mkdir -p "$tmp/d/sub"
compare rm -f "$tmp/absent"
compare test 010 -eq 0x8
compare test 9223372036854775808 -eq -1
compare test -s "$tmp/d"
compare test -t -1
compare test -t bad
compare test "$tmp/input" -older 0x10m
compare test "$tmp/input" -older 09m
compare test ! -d "$tmp/input" -a -s "$tmp/input"
compare test -e "$tmp/absent" -o -r "$tmp/input"
compare test -n x -a "(" -z "" -o -f . ")"
compare test -w "$tmp/input"
compare test -x .
compare test "$tmp/input" -ot "$tmp/input"
compare test bad operator
mkdir "$tmp/remove"
ln -s "$tmp/d" "$tmp/remove/link"
"$nine" rm -r "$tmp/remove"
test ! -e "$tmp/remove"
test -d "$tmp/d/sub"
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

# Upstream forks a child. A pipe keeps the comparison waiting for its EOF.
compare_ramfs() {
    "$ref/ramfs" "$@" < "$tmp/input" 2>"$tmp/referr" | cat > "$tmp/ref"
    "$nine" ramfs "$@" < "$tmp/input" > "$tmp/got" 2>"$tmp/err"
    cmp "$tmp/ref" "$tmp/got"
    # Normalize the reference executable path and both process ids.
    sed -e 's|^.*/ramfs: |ramfs: |' -e 's/^ramfs [0-9][0-9]*://' "$tmp/referr" > "$tmp/lines"
    sed 's/^ramfs [0-9][0-9]*://' "$tmp/err" | cmp - "$tmp/lines"
}

# Complete 5- and 6-byte frames fail conversion without ending io().
# Incomplete headers and bodies are EOF, invalid lengths are read errors.
printf '\005\000\000\000x\006\000\000\000xx\011\000\000\000l\001\000\000\000' > "$tmp/input"
compare_ramfs -i
test "$(wc -c < "$tmp/got")" -eq 7
for request in '' 'abc' '\007\000\000\000x' '\004\000\000\000' '\377\377\000\000'; do
    printf "$request" > "$tmp/input"
    compare_ramfs -i
done

# A binary 9P2000 conversation. The attached user can read and write the
# initial "file" regardless of the account running the comparison.
{
    # version, attach fid 1, walk to "file" on fid 2, open read/write
    printf '\023\000\000\000d\377\377\000\040\000\000\006\0009P2000'
    printf '\024\000\000\000h\001\000\001\000\000\000\201\202\203\004\001\000u\000\000'
    printf '\027\000\000\000n\002\000\001\000\000\000\002\000\000\000\001\000\004\000file'
    printf '\014\000\000\000p\003\000\002\000\000\000\002'
    # write "abc" at offset 2, read back with the zero-filled gap, clunk
    printf '\032\000\000\000v\004\000\002\000\000\000\002\000\000\000\000\000\000\000\003\000\000\000abc'
    printf '\027\000\000\000t\005\000\002\000\000\000\000\000\000\000\000\000\000\000\005\000\000\000'
    printf '\013\000\000\000x\006\000\002\000\000\000'
} > "$tmp/input"
compare_ramfs -i
test "$(wc -c < "$tmp/got")" -eq 119
compare_ramfs -iD
test "$(wc -l < "$tmp/err")" -eq 15
compare_ramfs -ipp -m "$tmp/unused"
test ! -e "$tmp/unused"

compare cal sept 1752
compare cal feb 1900
compare cal 2024
compare date -n 0x1234
compare date -u 0
compare date -u 951782400
compare date -u -- -1
compare calendar -ydp 10 "$tmp/input"
compare calendar -dp 010suffix "$tmp/input"
compare calendar -dp 0x10 "$tmp/input"
compare calendar "$tmp/not-a-calendar"
# Exercise calendar's 8192-byte Brdline limit and C-string handling.
day=$("$ref/date" | awk '{print $2,$3}')
printf '%s\000suffix\n%8192s\n%s\n' "$day" '' "$day" > "$tmp/lines"
compare calendar "$tmp/lines"
printf "inch\\ncm\\n3 meters²\\ncm²\\n32 °F\\n°C\\n" > "$tmp/input"
compare units -v
compare units src/data/units
printf 'm%10000sbad\ncm\n1.5e-3m\ncm\n' '' > "$tmp/input"
compare units src/data/units
printf 'm #\ns #\nold missing\nmissing 2 m\ninvalid\n' > "$tmp/lines"
printf 'm+s\nm\n0 s\n?\n' > "$tmp/input"
compare units -v "$tmp/lines"
printf 'bad bad bad bad bad bad\n' > "$tmp/input"
compare units "$tmp/lines"
printf 'm #\nkilom 2 m\nΩ #\n' > "$tmp/lines"
printf 'millim +\nmillim +\nkilonames +\nkilonames +\nΩs\nkilom\nm\n' > "$tmp/input"
compare units -v "$tmp/lines"
printf 'm #\nbig 1e295 m\nsmall 1e-295 m\n' > "$tmp/lines"
printf 'yottabig\nyottabig\nm\nyoctosmall\nyoctosmall\nm\n' > "$tmp/input"
compare units "$tmp/lines"
printf 'm^100000\nm\n0.99^(0-100000)\n2^5000\n2^10000\n' > "$tmp/input"
compare units "$tmp/lines"
printf "1 2 start\\n10 200 end\\n" > "$tmp/input"
compare graph -x l -y l -g 1
printf "0 1 2\\n1 2 3\\n2 4 8\\n" > "$tmp/input"
compare graph -o 2 -m -1 -p rb
printf '1 1\n2 2\n5.2.4\n6 6\n' > "$tmp/input"
compare graph -p -g1suffix -w 1.25in -x +1s 7x
printf '0 0\n1 1\n2 1e100\n3 3\n4 4\n' > "$tmp/input"
compare graph -x 0 5 -y 0 5 -g 0
compare hoc -e "x=2" -e "x^3" -e "_+1"
compare hoc -e "func fac(n) if(n<=1) return 1 else return n*fac(n-1)" -e "fac(10)"
compare hoc -e "for(i=1;i<=3;i++) print i"
printf 'proc p() {\nreturn # no value\nprint 4\n}\np()\nx=2\n++x^2\n{\nprint 1\n-2\nprint "x",x,"\\n"\n}\n1+\\\n2\n' > "$tmp/input"
compare hoc
printf '1.23456789012345678\nread(x)\n1.2E-2-3\nx\nread(x)\n123' > "$tmp/input"
compare hoc
printf '[AB]Xp[AB]Zp[AB]p[12]1+p[]Xp[]Zp[echo]Zp[echo]Xp[abcd]p _65P12.345P_1234567P0.01P123456789123456789123P\n' > "$tmp/input"
compare dc
printf '3-fcs3pcS4pc_1;5pc2048:6pc\n100Q2p _1Q3p _2Q4p [2Q2p]x3p [[3Q2p]x4p]x5p\n' > "$tmp/input"
compare dc
printf '[12]x3p [[1]x2]x3p [[1]x]x3p [1.]x34p [4s]xa la p 3sa[[l]x]xap 3sa[[l]xa]xp 3sa[l<9]x7>p\n?12\n34p\n' > "$tmp/input"
compare dc
printf '?p 1' > "$tmp/lines"
printf '12\\\n34\n23p?45\\\n67p\n?89p' > "$tmp/input"
compare dc -d "$tmp/lines"
printf '[abc' > "$tmp/lines"
printf 'de]p\n' > "$tmp/input"
compare dc -- "$tmp/lines"
printf "10k 3vp 1 3/p 1.5 2^p 2 _3^p 2 3%%p\\n" > "$tmp/input"
compare dc
printf "[la1+dsa*pla10>y]sy\\n0sa1\\nlyx\\n" > "$tmp/input"
compare dc
printf '_2o 2p 5p _43p 2k 1.25p _16o .0625p 17o 1.45p _1o 4p 10o _2i 10p 11p 10.1p 10.01p\n' > "$tmp/input"
compare dc
printf "x=2; x^3\\nfor(i=1;i<5;i++) print i\\n" > "$tmp/input"
compare bc
compare bc -c
compare bc -s
printf 'define f(a[],i) {\na[i]=a[i]+10\nreturn(a[i])\n}\nx[2]=7\nf(x[],2)\nx[2]\n' > "$tmp/input"
compare bc
compare bc -c
printf "scale=10; s(1); c(1); a(1); j(2,1); e(1); l(2)\\n" > "$tmp/input"
compare bc -l
compare bc -cl
printf '1<2\nabc\n3+\n1+*4\n1.2.3\n1 && 2\nx=+1\n1\r\n12\n2++3\n' > "$tmp/input"
compare bc
compare bc -c
printf '~a=3\n~a=4\n~a+1\n~a\nif(1) ~a=7\n~a\nif(0) quit\n8\n' > "$tmp/input"
compare bc
compare bc -c
printf 'return 3\nif(1) return 2\nreturn\n' > "$tmp/input"
compare bc -c
cat > "$tmp/input" <<'BC'
pr 1
sc=3
sq(9)
le(99)
ba
ib
ob
12/*x*/34
1\
2
1\z2
. 3
di
quux
99
BC
compare bc -c
printf '{\n2\n4\nif(1)2\nfoo\n7\n}\n' > "$tmp/input"
compare bc -c
printf '{\n1\n' > "$tmp/lines"
printf 'if(1)2\n3+\n4\n}\n9\n' > "$tmp/input"
compare bc -c "$tmp/lines"
printf 'define f(x){return(x)}\ndefine g(a){\nauto b return(a+b)}\n' > "$tmp/input"
compare bc -c
printf '1/' > "$tmp/lines"
printf '*;\n{***/' > "$tmp/created"
printf '2\\\n3;4+;5\n6+7' > "$tmp/input"
compare bc -c "$tmp/lines" "$tmp/created"
printf 'while(2){\nif(1)2\n' > "$tmp/input"
compare bc -c
printf '{1+\n4\n' > "$tmp/input"
compare bc -c
printf '1+2;3+4' > "$tmp/input"
compare bc
compare bc -c
printf '0 0\n10 20\n30 10 "point\n30 40\n50 70\n' > "$tmp/input"
compare mapd
compare mapd unknown
compare mapd gall
compare mapd mercator -v
compare mapd mercator -m -l 30 20
compare mapd mercator -m -w 30 20
compare mapd mercator -m -p 1 2
compare mapd mercator -m -b 10 0 10 45 10 90
compare mapd mercator -m -g -b -t "$tmp/notrack"
compare mapd rectangular 0 -m -b -g -t -
compare mapd mercator -m -g 30 -l -40 40 -70 70 -b -o 60 30 5 -u -
compare mapd orthographic -m -g
printf '0-34\n0+40\n11.2e1 30"north\n-94 25\n " south\n' > "$tmp/input"
compare mapd rectangular 0deg -m -g -b -d -2 -s12 -t -
compare mapd rectangular 0 -m -g -b -o 90N 0E -s3 -t -
printf 'o\nra -8192 -8192 8192 8192\n:cross\nm -10 0\nv 10 0\nm 0 -10\nv 0 10\ncl\n' > "$tmp/created"
printf '0 0 :cross\n10 20 !cross 2\n20 30:cross\n40 50\n:cross\n12 8 :unknown\n' > "$tmp/input"
compare mapd rectangular 0 -m -g -b -y "$tmp/created" -t -
compare mapd mercator -m -g -b -y "$tmp/absent"
printf 'o open\nra 0 0 100 100\n:cross\nm0 0v.125 .125m.1 .2 v.1 .3\n:cross\n1 2\ncl close\n' > "$tmp/created"
compare mapd perspective 2 -v -m -g -b -y "$tmp/created" -t -
compare mapd rectangular 0 -m -g -b -y "$tmp/absent" -y "$tmp/created" -t -
printf 'ra 0 0 0 0\n' > "$tmp/created"
compare mapd mercator -m -g -b -y "$tmp/created"
printf 'm 0 0\n' > "$tmp/created"
compare mapd mercator -m -g -b -y "$tmp/created"
printf '0 0\n10 20\n30 10 "point\n30 40\n50 70\n' > "$tmp/input"
compare mapd albers 28 45 -m -g 30 -b -t -
compare mapd mecca 30 -m -g
compare mapd guyou -m -g -b -t -
compare mapd square -m -g -b -t -
compare mapd hex -m -g 30 -b
compare mapd tetra -m -g 30 -b
compare mapd tetra -m -b 90 0 -90 0 -g 30
compare mapd orthographic -m -b -10 -10 40 40 -g 30 -t -
compare mapd perspective 2 -m -p 0 0 30 -g 30
compare mapd mercator -m -b -l -20 20 140 -140 -g 10
printf '0 165\n0 175\n0 -180\n0 -175\n0 -165\n0 0\n' > "$tmp/input"
compare mapd mercator -m -b -l -20 20 140 220 -g 10 -t -
compare mapd rectangular 0 -m -b -l -20 20 -220 -140 -g 10 -t -
printf '2024 4 8 0 0\n40 74 0\n' > "$tmp/input"
compare astro -dl
compare astro -djpl
compare astro -dlsmop
compare astro -dl -e sun moon
compare astro -dlo
compare astro -dl -c 2 -C .25
printf '2024 4 8 18h 00m\n40N 74W 0m\n' > "$tmp/input"
compare astro -djpl -c 0x2 -C .25d
printf '2024 4 8 0 0\n40.0000 74.0000 100' > "$tmp/input"
compare astro -djpl
printf '2024 4 8 0 0\n40\r74 80 10\n' > "$tmp/input"
compare astro -djpl
printf 'intro\n.PS\nA: box "start"; arrow; circle fill\n.PE\n.PS\narc; spline right 1 then up 1\n.PE\n' > "$tmp/input"
compare pic
compare svgpic
printf '.PS\ndefine sym @circle rad $1 at $2@\nsym(.1,(1,2))\nfor i=1 to 3 do {box wid i/4}\n.PE\n' > "$tmp/input"
compare pic
compare svgpic
printf '.G1\n1 2\n2 4\n.G2\n' > "$tmp/input"
compare grap -l
printf '.G1\ncoord log log x 1,100 y 1,100\n1 1\n10 10\n.G2\n' > "$tmp/input"
compare grap -l
compare grap -l "$tmp/lines-do-not-exist"
printf '.G1\ncoord x 0,10 y 0,20\nticks off\nlabel left "time"\nlabel bot "day"\ndraw dashed\n0 0\n1 2\n.G2\n' > "$tmp/input"
compare grap -l
printf '.G1\nticks off\nfor i=1 to 3 do {next at i,i*i}\n.G2\n' > "$tmp/input"
compare grap -l
printf '.G1\nticks off\ncopy thru {next at $1,$2}\n1 2\n2 3\n.G2\n' > "$tmp/input"
compare grap -l
(
    export PLAN9="$(cd "$ref/.." && pwd)"
    export PATH="$PLAN9/bin:$PATH"
    printf '%s\n' '%!PS' '%%DocumentFonts: (atend)' 'showpage' '%%DocumentFonts: LuxiMono00' '%%+ LuxiMono01 LuxiMono00' > "$tmp/input"
    compare psdownload -mfontmap
    compare psfonts
    printf '%s\n' 'LuxiMono00 % skip' > "$tmp/lines"
    compare psdownload -mfontmap -r "$tmp/lines" "$tmp/input" "$tmp/input"
    printf 'p1\ns10\nf1\nH720\nV120\ncA\n72B\nCem\nf3\ncB\np2\nH300\nV80\nDl 10 20 .\nDc 15\nD~ 10 20 10 -20\n' > "$tmp/input"
    compare tr2post
    compare tr2post -n 2 -a 1.5 -c 2 -x -0.2 -y 0 -p l -m 0.8 -P '% test'
    printf '%s\n' '%!PS' '%%BoundingBox: 1 2 35 40' '100 200 lineto' > "$tmp/lines"
    printf 'p1\ns10\nf1\nx X PI:720:0:4320:600:%s:1i,2i,0,0:ltoa90\n' "$tmp/lines" > "$tmp/input"
    compare tr2post
)
compare netfileget
compare netfileput
compare netfilestat
compare primes
compare primes -1
compare primes 3 1
compare primes 0 16500
compare primes 230
compare primes 241.5 248
compare primes 1e4 10100
compare primes 0 1e17
compare seq -w 0 .05 .1
compare seq 3 -2 -1
compare seq -f '%.2e%%' 1
compare seq 999999 1000000
compare seq 0x1 0x1.ap1extra
compare seq 1_2 '  2e+tail'
compare seq -w -f '  % 5g' -1 1
compare seq -f '%+ g' -0 1
compare seq -f '%8.2+,f' 1234 1234
compare seq -f "%'08hu.2f" 1234 1234
compare seq -f '%8+2f' 1234 1234
compare seq -f '%.17g' 4.9e-324 4.9e-324 5e-323
compare seq -f '%.1g' 5e-309 5e-309 1.6e-308
compare seq -f '%.6E' 1e-312 1e-312 1e-311
compare ascii
compare ascii -8b2
compare ascii -8b36
compare ascii -b0x10 -c 7f a0 ff 100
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
# Place a multibyte rune at byte 8191 in the formatted output buffer.
awk 'BEGIN { for (i = 0; i < 97; i++) printf "%069d", 0; printf "%033déabcdef\n", 0 }' >"$tmp/runes"
compare strings "$tmp/runes" "$tmp/input"
rm -f "$tmp/runes"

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

printf "only one\nignored" > "$tmp/lines"
compare fortune "$tmp/lines"
compare fortune "$tmp/missing"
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

printf 'Foo12\na.b\nother\nfoo23' > "$tmp/input"
printf '^foo[0-9]+$\n*a.b\n' > "$tmp/created"
compare grep -in '^foo[0-9]+$'
compare grep -e 'foo' -e 'other'
compare grep -ivf "$tmp/created" "$tmp/input"
compare grep -n '*a.b' "$tmp/input" "$tmp/created"
compare grep -cl 'Foo' "$tmp/input" "$tmp/created"
compare grep -L 'notfound' "$tmp/input" "$tmp/created"
compare grep -q 'Foo'
compare grep -hvn 'other' "$tmp/input" "$tmp/created"

printf '日本 語\nother   text\n\n\tfoo\n    bar\n\n\nend' > "$tmp/input"
compare fmt -l 10
compare fmt -ji 2 -w8 "$tmp/input" "$tmp/input"
tabstop=4 compare fmt -i3 -l20

printf 'ab\r12\b3\tword\n\0337xy\nmore\0339half\0338next\n' > "$tmp/input"
compare col
compare col -bx
compare col -f

printf 'Zulu:9\nalpha:10\nBeta:-2\nalpha:2\nZulu:9\n' > "$tmp/input"
compare sort
compare sort -ur
compare sort -f -t: -k2,2n -k1,1
compare sort -l2 -T "$tmp" -t: +1nr -2
compare sort -c
printf 'Apr\nJAN\nmar\nOCT\nunknown\n' > "$tmp/input"
compare sort -M
printf '1e3\n3.4\n-23\n0\n.123\n0.003\n' > "$tmp/input"
compare sort -g
compare sort -n
printf 'aabbbcλλ日本\n' > "$tmp/input"
compare tr 'a-c' 'A-C'
compare tr -d 'a-c'
compare tr -ds 'b' 'acλ'
compare tr -cs 'a-c' '\012'
compare tr -s 'a-c\x03bb' 'XY'
compare tr -cd '日λ'

printf 'a\nb\nc\nd\ne\n' > "$tmp/input"
printf 'A\nB\nC\n' > "$tmp/created"
compare pr -t -2b
compare pr -t -a2 -s:
compare pr -t -n:2 -o3
compare pr -l12 -h title "$tmp/input"
compare pr -t -l3 -2 -s:
compare pr -tm "$tmp/input" "$tmp/created"

printf 'a\nb\nx\ny\nz\n' > "$tmp/input"
printf 'a\nc\nd\nx\nz\nend\n' > "$tmp/created"
compare diff "$tmp/input" "$tmp/created"
for option in -m -n -e -f -a -c; do
    compare diff "$option" "$tmp/input" "$tmp/created"
done
printf ' a  b\n\tc\n' > "$tmp/input"
printf ' a\tb \n c\n' > "$tmp/created"
compare diff -b "$tmp/input" "$tmp/created"
compare diff -w "$tmp/input" "$tmp/created"

printf 'one\ntwo\nthree\nFOUR\naab ab\n' > "$tmp/input"
compare sed -n '2,4p'
compare sed '1d; $s/(a+)(b)/\2-\1/g'
compare sed -n '/two/,/FOUR/{ p; =; }'
compare sed -g 's/[aeiou]/X/'
compare sed 'y/oe/OE/'
compare sed -n '1h; 2,3H; 4{ x; p; }'
compare sed -n 'N; s/\n/:/p'
compare sed -e '1q' "$tmp/input"
compare sed -n -e 's/o/O/g; t print' -e 'd' -e ':print; p'
compare sed '2a\
appended'
compare sed '2,4c\
changed'

printf 'red 3\nblue 2\nred 9\n' > "$tmp/input"
compare awk '{ print NR, NF, $1, $2 * 3 }'
compare awk '/red/ {sum += $2} END {print sum}'
compare awk -v start=2 'NR>=start {print $NF}'
compare awk 'BEGIN {OFS=":"} {a[$1]+=$2} END {print a["red"],a["blue"]}'
compare awk 'function square(x) {return x*x} {printf "%s=%03d\n",$1,square($2)}'
compare awk '{gsub(/e/,"E",$1); print}'
compare awk '$1 ~ /^b/,$2 == 9'
compare awk 'BEGIN {for(i=0;i<4;i++) print i^2}'
compare awk 'BEGIN{print length("abc"),substr("12345",2,3),index("abc","c")}'
compare awk 'BEGIN{n=split("x:y:z",t,":"); print n,t[2]}'

printf 'a\nred\nblue\nred\n.\n1ka\ng/red/s/r/R/\n,p\nu\n\047ap\nQ\n' > "$tmp/input"
compare ed -
printf 'a\none\ntwo\nthree\n.\n1,2t3\n,n\n2,3m0\n1,2j\n,p\n=\nQ\n' > "$tmp/input"
compare ed
printf 'one\ntwo\nthree\n' > "$tmp/created"
printf '/two/p\n?one?p\n1,2d\np\nq\nq\n' > "$tmp/input"
compare ed "$tmp/created"

cat > "$tmp/input" <<'ROFF'
.TH NAME 1
.SH NAME
.B bold words
.I italic
.PP
Hello, world. \fIThis\fP example shows an_object and co\%operate.
.EQ
delim $$
.EN
inline $ignored$ equation
.PS
box "drawing title"
.PE
ROFF
compare deroff
compare deroff -w
compare deroff -_
compare deroff -ms

cat > "$tmp/input" <<'TEX'
\documentclass[letter]{article}
\begin{document}
A hy\-phen isn't ABC test@example.com \(hidden\) word % ignored
\cite{ignored} \textbf{printed} \verb+ignored text+
\end{document}
TEX
compare delatex
compare delatex "$tmp/input" "$tmp/input"

cat > "$tmp/input" <<'CSOURCE'
#include <u.h>
int f(int a,int b){if(a){x=1;y=2;}else{x=3;}return a+b;}
void g(){puts("};");return;}
CSOURCE
compare cb
compare cb -s
compare cb -j "$tmp/input"
printf '%11s %11d %11d %11d %11d ' k8 0 0 6 4 > "$tmp/input"
printf 'abcdefabcdefabcxyzabcxyz' >> "$tmp/input"
compare crop -i 1
compare crop -r -1 -1 9 7 -b 255 255 255
"$nine" crop -t 1 1 < "$tmp/input" > "$tmp/lines"
compare crop -x 1 "$tmp/lines"
compare resample -x 3
compare resample -a 150%
compare resample -x 9 -y 7 "$tmp/lines"
compare toppm
compare toppm -c Sample "$tmp/lines"
compare toppm "$tmp/lines"

printf 'abc\200\351\n' > "$tmp/input"
compare tcs -f windows-1252
compare tcs -f iso-8859-1 -t html
compare tcs -l
compare tcs -lv
printf 'café 日本語 中文\n' > "$tmp/input"
for charset in unicode-be unicode-le utf1 big5 ujis jis-kanji ms-kanji gb2312 euc-k ascii html; do
    compare tcs -s -t "$charset"
done
printf '&eacute; &amp; &#x65e5; &#26412;\n' > "$tmp/input"
compare tcs -f html

cat > "$tmp/input" <<'HTML'
<html><head><title>Stuff</title></head><body>
<h1>Hello</h1><p>First <b>bold</b> word &amp; such.<br>Next.</p>
<p>Second <a href="link">link</a>. Test<img src="pic" alt="alt">.</p>
<hr><ul><li>One</li><li>Two</li></ul><p>End</p>
<div>A</div><div>B</div>
<table><tr><td>C</td><td>D</td></tr></table>
<pre>abc  def
 ghi</pre>tail</body></html>
HTML
compare htmlfmt
compare htmlfmt -a
compare htmlfmt -l 15
compare htmlfmt -u https://host/dir/page
printf 'data\000with\nbytes' > "$tmp/input"
: > "$tmp/created"
compare plumb -p "$tmp/created" -i
test ! -s "$tmp/created"
compare plumb -p "$tmp/absent" text
compare plumb -i file

printf 'MI1 2 0 1 好\nMX7 7 10 0 \nMX3 7 0 4 test\nMA0 3 0 3 a b\nML0 5 0 5 f:#12\n' > "$tmp/input"
compare acmeevent
awk 'BEGIN { printf "KI0 255 0 255 "; for (i=0;i<255;i++) printf "𐐀"; print "" }' > "$tmp/input"
compare acmeevent
for event in 'MX0 2 0 256 ' 'MX0 2 0 2 x' 'MX0 2 a' 'MX0 2 0 2 xy'; do
    printf %s "$event" > "$tmp/input"
    compare acmeevent
done
printf 'words\nspelling\nmisspelled\nwrongg\n123rd\nking\nrunning\nhello\ncolour\ncolor\n' > "$tmp/input"
compare sprog -v
compare sprog -C
compare sprog -b
compare spell
printf '1:2:cat\n1:3:zzxxxyyy\n' > "$tmp/input"
compare sprog -a
(
    unset winid text9term TMUX
    compare wintext
)
compare awd -bad
(
    export dictpath="$tmp"
    trap 'rm -f "$tmp/re" "$tmp/reindex" "$tmp/pgw" "$tmp/pgwindex" "$tmp/roget" "$tmp/rogetindex"' EXIT
    printf 'cat\tcat definition\ndog\tdog definition\n' > "$tmp/re"
    printf 'cat\t0\ncat\t0\ndog\t19\n' > "$tmp/reindex"
    printf '<p><hw>Cat</hw> animal <sn>1</sn> <def>A cat.</def></p>\n<p><hw>Dog</hw> another </p>\n' > "$tmp/pgw"
    printf 'cat\t0\ndog\t56\n' > "$tmp/pgwindex"
    printf '1. Existence. -- N. existence; being.\n2. Truth. -- N. truth; fact.\n' > "$tmp/roget"
    printf 'existence\t0\ntruth\t38\n' > "$tmp/rogetindex"
    compare dict -d pgw -k
    compare dict -d roget -k
    for d in re roget pgw; do
        compare dict -d "$d" -c '/.*/H'
        compare dict -d "$d" -c '/.*/A'
        compare dict -d "$d" '.*'
    done
    printf '/cat/\n\n.+p\n' > "$tmp/input"
    compare dict -d re
    test "$("$nine" mkindex -d re)" = "$(printf '0\tcat\n19\tdog\n')"
)
(
    export PLAN9="$tmp" HOME="$tmp"
    mkdir "$tmp/news" "$tmp/lib"
    trap 'rm -f "$tmp/news/"* "$tmp/lib/newstime"; rmdir "$tmp/news" "$tmp/lib"' EXIT
    printf '\n\nfirst\n\n\nsecond' > "$tmp/news/item"
    printf 'ignored\n' > "$tmp/news/core"
    : > "$tmp/news/empty"
    compare news -a
    compare news -n
    compare news item absent
    compare news -z
    "$nine" news > "$tmp/got"
    test -f "$tmp/lib/newstime"
    "$ref/news" -a > "$tmp/ref"
    cmp "$tmp/ref" "$tmp/got"
)
printf '1\tIX red apple\n2\tIX red apple\n3\tIX %%begin red pear\n7\tIX %%end red pear\nii\tIX [hello]~world\n' > "$tmp/input"
printf 'apple\tfruit\t%%also\n' > "$tmp/see.terms"
(
    launcher=$(cd "$(dirname "$nine")" && pwd)/9
    cd "$tmp"
    trap 'rm -f see.terms foo[1-9] foo.see foo.regular foo.hier foo.all' EXIT
    "$launcher" make.index input > got
)
cmp src/index-test.txt "$tmp/got"
printf '... Rx 3 first\n... Rx 5 second\nText\n.Rf first   punctuation\n.Rf unknown\n.Rf second\n' > "$tmp/input"
compare tref
compare tref inputfile=sample "$tmp/input"
(
    export PLAN9="$(cd "$ref/.." && pwd)"
    export PATH="$PLAN9/bin:$PATH"
    compare tref 'inputfile=chapter\040one'
    compare tref "$tmp/absent"
    compare tref "$tmp/input" "$tmp/absent"
    printf '... Rx 004 first\n' > "$tmp/lines"
    compare tref "$tmp/lines" "$tmp/absent"
    compare tref "$tmp/lines" inputfile=chapter - inputfile=unused
    printf '...,Rx,004,key;.Rf,key,,extra,;unchanged\000tail;' > "$tmp/input"
    compare tref FS=, 'RS=;' OFS=: 'ORS=\t'
)
printf 'before\n.TS\nl n r.\nx\t4\ta\ny\t12\tworld\n.TE\nafter\n' > "$tmp/input"
compare tbl
printf '.TS\nallbox;\nl l.\na\tb\nxx\t12.3\n.TE\n' > "$tmp/input"
compare tbl
printf '.TS\ncenter,expand,tab(:);\nlB rI.\na:b\n_\nxx:12.3\n.TE\n' > "$tmp/input"
compare tbl
cat > "$tmp/created" <<'MK'
O = one.o two.o
all:V: ${O:%.o=%.p9obj}
	echo build $target $prereq $newprereq
%.p9obj:Q:
	echo making $stem $target
MK
compare mk -n -f "$tmp/created"
compare mk -f "$tmp/created" O=three.o all
compare mk -f "$tmp/created" README.md
compare mk -f "$tmp/created" absent-target
(
    trap 'rm -f "$tmp/hello.c" "$tmp/hello" "$tmp/hello.o" "$tmp/libhello.a"' EXIT
    printf 'int main(void) {return 0;}\n' > "$tmp/hello.c"
    compare 9c -o "$tmp/hello.o" "$tmp/hello.c"
    test -s "$tmp/hello.o"
    compare 9ar rcs "$tmp/libhello.a" "$tmp/hello.o"
    compare 9ar t "$tmp/libhello.a"
    compare 9l -l -o "$tmp/hello" "$tmp/hello.o"
    test -x "$tmp/hello"
)
printf 'before\n.EQ\nx + y = 3\n.EN\nafter\n.EQ\nx over y\n.EN\n.EQ\nsqrt { x sup 2 + y }\n.EN\n' > "$tmp/input"
compare eqn
printf 'Inline $x+y$ and $alpha beta$.\n' > "$tmp/input"
compare eqn '-d$$'

printf 'P3\n# colors\n3 1\n15\n15 0 0  0 15 0  0 0 15\n' > "$tmp/input"
compare ppm -9
compare ppm -t
compare ppm -kc
printf 'P4\n8 2\n\377\200' > "$tmp/input"
compare ppm -3
printf 'P6\n2 1\n255\nabcxyz' > "$tmp/input"
compare ppm -ce "$tmp/input"
printf 'Hello world.\nMore text!\n.br\nTest\n' > "$tmp/input"
compare troff
compare troff -a
compare nroff
printf '.nf\nabc  abc\nHello \\fBbold\\fP and \\fIit\\fP!\n.sp\n.in 2n\n12345\n' > "$tmp/input"
compare troff
compare nroff
printf '.pl 5\n.de XX\nHello \\\\$1.\n..\n.XX reader\n.nr X 4\nValue \\nX\n.sp\nEnd\n' > "$tmp/input"
compare troff -N
printf 'P3\n3 2\n255\n255 0 0 0 255 0 0 0 255 10 20 30 40 50 60 70 80 90\n' > "$tmp/input"
"$nine" ppm -t < "$tmp/input" > "$tmp/lines"
"$nine" topng -c sample -g 0.5 < "$tmp/lines" > "$tmp/input"
compare png -9
compare png -k9
compare png -t
compare png -ce
"$nine" png -t < "$tmp/input" > "$tmp/got"
cmp "$tmp/lines" "$tmp/got"
printf 'Hello world.\nMore text!\n.br\nTest\n' | "$ref/troff" > "$tmp/input"
compare troff2html
printf '.nf\nHello \\fIit\\fP and \\fBbold\\fP\n.nf\na \\(em b \\(bu\n' | "$ref/troff" > "$tmp/input"
compare troff2html -t Examples
printf '\102\115\076\000\000\000\000\000\000\000\066\000\000\000\050\000\000\000\002\000\000\000\001\000\000\000\001\000\030\000\000\000\000\000\010\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\001\002\003\377\177\000\000\000' > "$tmp/input"
compare bmp -3
compare bmp -9
compare bmp -kc
dd if=/dev/zero of="$tmp/input" bs=1440 count=486 2>/dev/null
compare yuv -t
"$ref/togif" -t 1 "$tmp/lines" > "$tmp/input"
compare gif -t
compare gif -9
compare gif -k9
compare togif -c comment -t 0 -d 100 "$tmp/lines"
compare togif -l 2 "$tmp/lines" -d 100 "$tmp/lines"
printf 'Hello world.\nMore text!\n.br\nTest\n' > "$tmp/input"
compare htmlroff
printf '.ce\nTitle\nHello \\fIitalics\\fP <&> café\n.sp\n.nf\nA  B\n' > "$tmp/input"
compare htmlroff
compare htmlroff -u
printf 'before\n.PS\nbox "Hello"; arrow; circle "World"\n.PE\nafter\n' > "$tmp/input"
compare tpic
printf '.PS\nellipse fill\n.PE\n.PS\nspline right then down\n.PE\n' > "$tmp/input"
compare tpic

compare B
compare B +20

printf 'one\n\n-二\n' > "$tmp/input"
compare bundle
compare bundle "$tmp/input" "$tmp/lines"
compare samsave "$tmp/created" -f
cmp "$tmp/input" "$tmp/created"

printf 'ababa\nλababa\n' > "$tmp/lines"
printf '1 + 1=#\n1 + #2=#\n2 -\t#1=#\n1 + /λ/=#\n2 + 0=#\nq\n' > "$tmp/input"
compare sam -d "$tmp/lines"
# Blank file lists differ from missing arguments, especially on D.
printf '%s\n' 'D ' 'B ' 'a/α/' 'B ' 'a/β/' 'b ' ',p' 'D ' D 'a/x/' D ',p' D 'b ' ',p' n q q > "$tmp/input"
compare sam -d "$tmp/lines"
printf 'B\nb\nD\t%s\nb\t%s\nB\t%s\nn\nq\n' "$tmp/lines" "$tmp/lines" "$tmp/lines" > "$tmp/input"
compare sam -d "$tmp/lines"
# Quit confirmation survives inspection and resets on edits, including redo.
printf '%s\n' 'a/x/' ' q ' 'a/y/' q u u- q ',p' q ',p' > "$tmp/input"
compare sam -d "$tmp/lines"
printf '%s\n' 'a/x/' q 'a/y/' > "$tmp/input"
compare sam -d "$tmp/lines"
printf '3=#\n4=#\n$+=#\n$+0=#\n$-=#\n1-0=#\n2+0=#\n#2-0=#\n#2+0=#\n0/^/=#\n0/$/=#\n$?^?=#\n$?$?=#\n1#2=#\n#5+0,+=#\nq\n' > "$tmp/input"
compare sam -d "$tmp/lines"
printf '#6?aba?=#\n#6+?aba?=#\n#6-?aba?=#\n#6-/aba/=#\n#6+/aba/=#\n#6/aba/=#\nq\n' > "$tmp/input"
compare sam -d "$tmp/lines"
for text in 'αβ\nγδ' 'a\nb\n'; do
    printf '%b' "$text" > "$tmp/lines"
    printf '0/^/=#\n#1/^/=#\n#2/^/=#\n#3/^/=#\n$/^/=#\n0?^?=#\n#1?^?=#\n#2?^?=#\n#3?^?=#\n$?^?=#\n0?$?=#\n#1?$?=#\n0/$/=#\n#3/$/=#\n$?$?=#\n#2/$/=#\nq\n' > "$tmp/input"
    compare sam -d "$tmp/lines"
done
printf 'αβ\nγδ' > "$tmp/lines"
for cmd in ',s/x*/Q/g' ',s/.*$/Q/g' '0s/^/zero/' '$s/^/Q/' '#1,#2s/^/Q/' '#1,#2s/$/Q/' '#1,#2s/.+$/Q/' '#1,#1s/x*/Q/' ',x/$/a/Q/' ',x/^/a/Q/' '2s/(γ)/(&-\1)/'; do
    printf '%s\n,p\nq\nq\n' "$cmd" > "$tmp/input"
    compare sam -d "$tmp/lines"
done
printf '%s\n' '1s0/(α)/[\0:&:\1:\&]/' ',p' u '1s0/missing/x/' ',p' q > "$tmp/input"
compare sam -d "$tmp/lines"
awk 'BEGIN { for(i=0;i<5000;i++) print "αβ gamma δ" }' > "$tmp/lines"
printf '%s\n' ',s/(gamma)/[\1]/g' ',p' u ',p' q > "$tmp/input"
compare sam -d "$tmp/lines"
printf 'aa\nb\nabé\n' > "$tmp/lines"
cp "$tmp/lines" "$tmp/input"
compare ssam
compare ssam 'x g/a/s/(a)/<\1>/g'
compare ssam -n 'x/./p'
compare ssam -e 'x/^/a/-/' "$tmp/lines"
compare ssam -n '#1,#3p'
compare ssam '|cat'
compare ssam '<echo extra'
compare ssam '>cat'
compare ssam '!echo note'
compare ssam 's/a/X/
p'
printf 'other\n' > "$tmp/created"
printf '#1\n\n.=\n\n.=\n#1,#7\n\n.=\nq\n' > "$tmp/input"
compare sam -d "$tmp/lines"
printf '//p\n/a/p\nb %s\n//p\n1s//x/\n,p\nu\nq\n' "$tmp/lines" > "$tmp/input"
compare sam -d "$tmp/created" "$tmp/lines"
printf '1d\ne\nu\n,p\nu-1\n,p\nq\nq\n' > "$tmp/input"
compare sam -d "$tmp/lines"
printf '1d extra\n1pfoo\n1kq\n1t$x\n1s/a/Z/z\n1u\n1e\n1n\n1f\n1q\nz\nffoo\ns\ng\nv\ny\nY\n1sast\nq\n' > "$tmp/input"
compare sam -d "$tmp/lines"
printf '}\n{\n1d\n2s/nomatch/x/\n}\n,p\n1g/a/s/nomatch/x/\n1v/missing/s/nomatch/x/\n,x s/nomatch/x/\nX ,s/nomatch/x/\n,p\nq\n' > "$tmp/input"
compare sam -d "$tmp/lines"
printf ',s/a/a/g\nn\nw\nn\nu\nn\nq\nq\n' > "$tmp/input"
compare sam -d "$tmp/lines"
printf '0d\n$a//\nn\nf %s\nn\nu\nn\nq\n' "$tmp/lines" > "$tmp/input"
compare sam -d "$tmp/lines"
printf 'e %s\nn\nu\nn\nq\nq\n' "$tmp/created" > "$tmp/input"
compare sam -d "$tmp/lines"
printf '1t$\n.=\nu\n2m0\n.=\nu\n1m#1\n1t\nq\n' > "$tmp/input"
compare sam -d "$tmp/lines"
printf '"lines$"u\n"lines$"1n\n"missing"f\n"lines$"q\nn\n"lines$"1,2p\nn\n"lines$"8p\nn\n"lines$"1,"lines$"$p\nn\nq\n' > "$tmp/input"
compare sam -d "$tmp/created" "$tmp/lines"
printf '"lines$"1;#1p\nn\n"created$"1;1p\n1g/other/"lines$"1p\nn\n{\n"created$"1p\n2p\n}\nn\nq\n' > "$tmp/input"
compare sam -d "$tmp/created" "$tmp/lines"
printf '1g/other/X/lines$/ 1p\n1x/t/X/created$/ p\n{\nX ,p\nY/lines$/ 1p\n}\n1g/other/X/lines$/ ,c/replaced/\nX ,p\nb %s\nu\nX ,p\nq\n' "$tmp/lines" > "$tmp/input"
compare sam -d "$tmp/created" "$tmp/lines"
printf 'δ\n' > "$tmp/link"
printf 'Y/created$/ ,x t"created$"0\nX ,p\nu\nX ,p\nu-1\nX ,p\nu\nq\n' > "$tmp/input"
compare sam -d "$tmp/lines" "$tmp/created" "$tmp/link"
printf 'X/lines$|link$/ ,m"created$"0\nX ,p\nu\nX ,p\nX X ,p\nq\n' > "$tmp/input"
compare sam -d "$tmp/lines" "$tmp/created" "$tmp/link"
rm "$tmp/link"
printf 'b %s\n,x/./t"created$"0\n.=#\n"created$".=#\n,p\nu\n,p\nq\n' "$tmp/lines" > "$tmp/input"
compare sam -d "$tmp/lines" "$tmp/created"
printf 'b %s\n,x m"created$"0\n.=#\nX ,p\nu\nX ,p\nu-1\nX ,p\nu\nq\n' "$tmp/lines" > "$tmp/input"
compare sam -d "$tmp/lines" "$tmp/created"
printf 'b %s\n{\n1t"created$"0\n2t"created$"$\n}\nX ,p\nb %s\nu\nX ,p\nq\n' "$tmp/lines" "$tmp/created" > "$tmp/input"
compare sam -d "$tmp/lines" "$tmp/created"
printf 'b %s\n{\n1t"created$"$\n2t"created$"0\n}\nX ,p\nq\n' "$tmp/lines" > "$tmp/input"
compare sam -d "$tmp/lines" "$tmp/created"
printf '1m"lines$"$\n.=\nn\nX ,p\nu\nX ,p\nu-1\nX ,p\nu\nq\n' > "$tmp/input"
compare sam -d "$tmp/created" "$tmp/lines"
printf '1t"lines$"0\nn\n"lines$".=\n,p\nu\nX ,p\nq\n' > "$tmp/input"
compare sam -d "$tmp/created" "$tmp/lines"
printf 'cd %s\nn\n!pwd\nb lines\n1p\ncd d\nn\ncd ..\nn\ncd nosuch\nq\n' "$tmp" > "$tmp/input"
compare sam -d "$tmp/lines" "$tmp/created"
printf '1c/z/\nf %s\nw\nq\nq\n' "$tmp/created" > "$tmp/input"
compare sam -d "$tmp/lines"
test "$(cat "$tmp/created")" = other
printf 'B %s %s\nn\nb missing %s\nD %s\nn\n' "$tmp/lines" "$tmp/created" "$tmp/lines" "$tmp/created" > "$tmp/input"
compare sam -d "$tmp/lines"
printf 'B <echo %s\n1c/changed/\nD\nD\nn\n' "$tmp/created" > "$tmp/input"
compare sam -d "$tmp/lines"
printf '"lines$"1p\nn\n"created$"1p\n"missing$"1p\n".*"1p\nX/^ -\\. / ,p\nq\n' > "$tmp/input"
compare sam -d "$tmp/created" "$tmp/lines"
printf 'X ,a/!/\nX ,p\nu\nX ,p\nu-1\nX ,p\nu\nq\n' > "$tmp/input"
compare sam -d "$tmp/created" "$tmp/lines"
printf 'f changed\nf\nu\nf\nu-1\nf\nu\nq\n' > "$tmp/input"
compare sam -d "$tmp/lines"
printf ',>cat\n1<echo a\n,p\nu\n,p\n!echo $samfile\n!\nq\n' > "$tmp/input"
compare sam -d "$tmp/lines"
printf ',|cat\n,p\nu\nq\nq\n' > "$tmp/input"
compare sam -d "$tmp/lines"
printf '1,2=\n,x/a/c/X/\n,p\nu\n,p\nq\n' > "$tmp/input"
compare sam -d "$tmp/lines"
printf '1c\nhello\n.\n,x/a/{\ni/</\na/>/\n}\n,p\n' > "$tmp/input"
compare sam -d "$tmp/lines"
printf '1w %s\n' "$tmp/created" > "$tmp/input"
compare sam -d "$tmp/lines"
test "$(cat "$tmp/created")" = aa
printf '.LP\nPlain\n.PP\nSecond\n' > "$tmp/input"
compare troff -ms
compare troff -N -ms
compare htmlroff -ms
printf '.PP\nOne\n.SH\nHeader\n.LP\nBody\n' > "$tmp/input"
compare troff -ms
printf 'n\nX ,p\nb %s\nn\n' "$tmp/lines" > "$tmp/input"
compare sam -d "$tmp/lines" "$tmp/created"

compare osxvers
if test "$(uname)" != Darwin; then
    ( export BROWSER=/bin/echo
      compare web
      compare web "$tmp/lines" 'https://example.invalid/a b'
    )
fi

cat >"$tmp/lines" <<'DB'
ipnet=net ip=192.0.2.0 ipmask=255.255.255.0 ipgw=192.0.2.1
sys=alpha dom=alpha.invalid tag="hello world" bare
 ip=192.0.2.12 ether=123456789012
 ip=192.0.2.13 ether=213456789012
sys=beta ip=192.0.2.7 dom=beta.invalid
DB
compare ndbquery -f "$tmp/lines" sys alpha
compare ndbquery -f "$tmp/lines" ip 192.0.2.13 ether 2
compare ndbipquery -f "$tmp/lines" dom beta.invalid ip sys dom ipgw ipmask
compare ndbipquery -f "$tmp/lines" ip 192.0.2.12 ether ip sys dom
compare ndbmkhash
(
    trap 'rm -f "$tmp/lines.ip"' EXIT
    "$ref/ndbmkhash" "$tmp/lines" ip
    mv "$tmp/lines.ip" "$tmp/created"
    "$nine" ndbmkhash "$tmp/lines" ip
    cmp "$tmp/lines.ip" "$tmp/created"
)
printf '192.0.2.1 host.example host\n192.0.2.2 host.example nj/astro/C7\nname host2.example\n' > "$tmp/input"
compare ndbmkdb
compare awk 'function add(t,k){t[k]++} function twice(t,k){add(t,k);add(t,k)} BEGIN{a[1]=3;twice(a,1);print a[1]}'
compare awk 'function fill(x){split("red:blue",x,":")} BEGIN{fill(a);print a[2]}'
(
    export AWK_TEST=19
    compare awk 'BEGIN{print ENVIRON["AWK_TEST"]+1}'
    compare awk -safe 'BEGIN{print ENVIRON["AWK_TEST"]}'
)

compare adict -z
compare readcons
compare readcons -z
printf 'one\ntwo\nunfinished' > "$tmp/input"
printf 'saved\n' > "$tmp/created"
"$nine" auxclog - "$tmp/created" < "$tmp/input"
test "$(cut -c22- "$tmp/created" | tail -2)" = "$(printf 'one\ntwo')"
printf 'a 1\nb 2\nc 3\nd 4\n' > "$tmp/input"
compare awk 'BEGIN{getline first; print first,NR} {getline other;print $1,other,NR,FNR} END{print $0}'
compare awk -v file="$tmp/input" 'BEGIN{while((getline row <file)>0) print row,NR;close(file);getline <file;print $1}'
compare awk -v file="$tmp/created" 'BEGIN{print "first">file;print "second">file;close(file);printf "%s\n","third">>file;close(file);while((getline row<file)>0) print row}'
compare awk 'BEGIN{print "a" | "cat";print "b" | "cat";close("cat");print system("exit 3")}'
compare awk 'BEGIN{"echo hello" | getline line;close("echo hello");print line}'
rm -f "$tmp/created"
printf 'ab✓b\nabc\n' > "$tmp/input"
compare sed 's✓b✓β✓g'
compare sed 'y🐈ab🐈XY🐈'
compare sed 'b foo;p'
compare sed ':abcdefgh'
compare sed '1,2q'
compare sed '1:bad'
compare sed ':one;:one'
compare sed 'p z'
compare sed 's/foo/b'
compare sed 's//x/'
compare sed '0p'
compare sed '{'
compare sed '}'
printf 'a\nabc\ndef\n.\n1s✓a✓x✓p\ng✓b✓n\nQ\n' > "$tmp/input"
compare ed
printf 'a\naa\nbb\n.\n1pn\n2np\n1=n\n1s/a/b/zz\n,p\n1q\n1f\nQ\n' > "$tmp/input"
compare ed
printf 'a\na\nb\n.\n1,2i\ne\n.\n,n\nQ\n' > "$tmp/input"
compare ed
printf 'e %s\nf\nr %s\nQ\n' "$tmp/not-there" "$tmp/not-either" > "$tmp/input"
compare ed

compare pbd
printf 'one\ntwo\nthree\nfour\nfive\n' > "$tmp/lines"
printf 'zero\none\nTWO\nthree\nfive\n' > "$tmp/created"
for answer in 'q>' 'q<' 'q='; do
    printf '%s\n' "$answer" > "$tmp/input"
    (PATH="$ref:$PATH" compare idiff "$tmp/lines" "$tmp/created")
done
compare psu too many
compare kill
compare slay
compare stop
compare start
compare sig
compare sig draw smprint chartorune BiNiT
compare yesterday
compare hist
(sysname=plan9port-test-no-dumps compare hist -u "$tmp/lines")
(sysname=plan9port-test-no-dumps compare hist "$tmp/not-present")
compare dial
compare dial -x
compare 9pfuse
compare mount
compare vmount
compare vmount0
compare unmount
compare acidtypes -z
compare acidtypes -p
compare acidtypes -v -p example "$tmp/missing"
compare auxstats -z
# Compare the language session independently of host-specific module banners.
cat >"$tmp/input" <<'ACID'
1+2*3
0
-1
x=10
x
print(3,"hi")
1;2;3;
{1,2,"z"}
head {1,2,3}
tail {1,2,3}
append {1,2},3
1<3
0x1234\x
42\D
42\d
42\V
15\b
"hello"
"a"+"b"
1.75
defn sq(n) {return n*n;}
print(sq(5))
print(match(3,{5,3,2}))
source()
addsrcdir(".")
print(findsrc("src/acid.zig")[0])
source()
if 1 then print("yes")
if 0 then print("no"); else print("ok")
i=0
while i<3 do {print(i); i=i+1;}
loop 1,4 do print("A")
defn fact(n){if n<=1 then return 1; return n*fact(n-1);}
print(fact(5))
x=20
print(x++,x)
print(--x,x)
x=x\b
print(x++,x)
x=x\d
print(x++,x)
x=x\Y
print(x++,x)
x=1.5
print(x++,x)
ACID
HOME="$tmp" home="$tmp" "$ref/acid" <"$tmp/input" 2>"$tmp/referr" | sed -n '/^acid; /,$p' >"$tmp/ref"
"$nine" acid <"$tmp/input" >"$tmp/got"
cmp "$tmp/ref" "$tmp/got"
"$(dirname "$nine")/acid" <"$tmp/input" >"$tmp/got"
cmp "$tmp/ref" "$tmp/got"
