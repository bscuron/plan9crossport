#!/bin/sh
# Local storage integration. Only freshly created files under tmp are formatted.
set -eu
nine=${NINE:-zig-out/bin/9}
bin=$(cd "$(dirname "$nine")" && pwd)
nine=$bin/9
tmp=$(mktemp -d)
src_pid=
dst_pid=
fs_pid=
cleanup() {
    for pid in "$fs_pid" "$src_pid" "$dst_pid"; do
        if test -n "$pid"; then
            kill "$pid" 2>/dev/null || :
            wait "$pid" 2>/dev/null || :
        fi
    done
    rm -f "$tmp"/commands "$tmp"/console "$tmp"/src "$tmp"/dst "$tmp"/src.conf "$tmp"/dst.conf \
        "$tmp"/src.sock "$tmp"/dst.sock "$tmp"/read.sock "$tmp"/archive.vac "$tmp"/dated.vac \
        "$tmp"/payload "$tmp"/out "$tmp"/dump "$tmp"/list "$tmp"/disk "$tmp"/record "$tmp"/fs "$tmp"/fossil.sock "$tmp"/mirror "$tmp"/arena \
        "$tmp"/original2 "$tmp"/index2 "$tmp"/index.sock "$tmp"/bounded.sock "$tmp"/index "$tmp"/bloom "$tmp"/index.conf "$tmp"/original
    rm -f "$tmp/dangling" "$tmp/blocked/ref" "$tmp/restore/blocked" "$tmp/restore/payload"
    rmdir "$tmp/blocked" "$tmp/restore" 2>/dev/null || :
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
printf 'mgr mirror ignored\nmem 64k#cache\nbcmem 32k\nqueuewrites#enabled\nunknown partial line' >>src.conf
"$nine" venti/venti -s -c src.conf &
src_pid=$!
"$nine" venti/venti -s -B 64k -C 32k -c dst.conf &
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
"$bin/venti/randtest" -P -m 3 -b 1k -n 12k -M 7 -s 4 -p 75 >out
grep -q '^write: 7168 bytes / ' out
grep -q '^read: 7168 bytes / ' out
"$nine" venti/randtest -rh "$venti" -b 1k -n 7169 -s 4 -p 75 >out
test "$(wc -l <out)" -eq 1
if "$nine" venti/randtest -r -b 1k -M 1 -s 5 -p 75 >out 2>/dev/null; then exit 1; fi
dd if=/dev/zero bs=8192 count=3 2>/dev/null >>payload
printf 'tail\n' >>payload
printf 'include payload\nexclude ...\n' >list
"$nine" vac -x list -e payload -f archive.vac payload dump
"$nine" unvac -t archive.vac >out
test "$(cat out)" = payload
# vac enables account lookup even under libthread. A dangling link uses
# its own UID and GID, which can differ from the invoking user's group.
ln -s absent dangling
owned=$("$nine" vac payload dangling)
"$nine" unvac -tv "$owned" >out
for entry in payload dangling; do
    actual=$(awk -v name="$entry" '$NF == name {print $2, $3}' out)
    expected=$(LC_ALL=C ls -ld "$entry" | awk '{print $3, $4}')
    test "$actual" = "$expected"
done
rm dangling
# unvac matches the first filter, reports ignored links and continues
# restoring other entries after a directory name conflicts with a file.
mkdir blocked restore
ln -s ../payload blocked/ref
collision=$("$nine" vac blocked payload)
if "$nine" unvac -st "$collision" blocked blocked/ref >out 2>list; then exit 1; fi
test "$(cat list)" = "warning: didn't find blocked/ref"
test "$(cat out)" = "$(printf 'blocked/\nblocked/ref')"
"$nine" unvac -c "$collision" blocked/ref >out 2>list
test ! -s out
test "$(cat list)" = "warning: ignoring link blocked/ref"
printf occupied >restore/blocked
if (cd restore && "$nine" unvac -s "$collision") 2>list; then exit 1; fi
test "$(cat list)" = "blocked already exists and is not a directory"
test "$(cat restore/blocked)" = occupied
cmp payload restore/payload
merged=$("$nine" vac -m archive.vac dump)
"$nine" unvac -c "$merged" payload >out
cmp payload out
"$nine" unvac -c "$merged" dump >out
cmp dump out
diff=$("$nine" vac -d archive.vac -s payload 2>list)
grep -q '^0 data bytes written, [1-9]' list
"$nine" unvac -c "$diff" >out
cmp payload out
"$nine" vac -qd archive.vac -s payload >out 2>list
grep -q '^0 files, 1 files skipped' list
"$nine" vac -a dated.vac payload
"$nine" vac -a dated.vac dump
"$nine" unvac -t dated.vac >out
grep -q '/payload$' out
grep -q '/dump$' out
"$nine" venti/copy -m "$venti" "$dst" "$(cat archive.vac)"
"$nine" unvac -c -h "$dst" archive.vac >out
cmp payload out
# Ext2 image with 8K blocks, a bitmap and one allocated data block.
# The expected root scores come from upstream vbackup on the same input.
dd if=/dev/zero of=disk bs=8192 count=128 2>/dev/null
put() {
    printf '%b' "$2" | dd of=disk bs=1 seek="$1" conv=notrunc 2>/dev/null
}
put 1024 '\010\000\000\000\200'
put 1048 '\003'
put 1056 '\200\000\000\000\200\000\000\000\010'
put 1080 '\123\357'
put 8192 '\003\000\000\000\004\000\000\000\005'
put 24576 '\377'
put 24591 '\010'
put 1007616 '\001'
"$nine" vbackup -w 3 -m box -M /home disk >record
score=$(awk 'NR==1 {print $3}' record)
test "$score" = ext2:9f0b53f3bae8e0829c9515bf7038b5dfa82333ee
"$nine" vbackup -fw2 -m box -M /home disk >record
test "$(awk 'NR==1 {print $3}' record)" = "$score"
"$nine" vcat "$score" >out
cmp disk out
put 1007616 '\002'
"$nine" vbackup -if -w 2 -m box -M /home disk "$score" >record
score=$(awk 'NR==1 {print $3}' record)
test "$score" = ext2:0debd39f270de667311fa973460fa6e4980c9baf
"$nine" vcat -z "$score" >out
cmp disk out
# Mount the previously stored VAC archive as a Fossil image, then read
# multi-block file data through its namespace service.
dd if=/dev/zero of=fs bs=1048576 count=2 2>/dev/null
"$nine" fossil/flfmt fs
"$nine" fossil/fossil -c 'fsys main config fs' -c "fsys main venti $venti" -c 'fsys main open' \
    -c 'create /active/blob adm adm 644' -c 'wstat /active/blob - - - - 8200' \
    -c 'snap -a -d /archive/first' -c 'wstat /active/blob - - - - 32' -c 'snap -a'
last=$("$nine" fossil/last fs)
PLAN9_DISPLAY= "$nine" fossil/view "$last" >out
grep -q '^vac version=0x2' out
grep -q 'dirEntry elem=blob ' out
"$nine" unvac -c "$last" archive/first/blob >out
test "$(wc -c <out)" -eq 8200
"$nine" fossil/flfmt -y -v "$last" fs
"$nine" fossil/flchk fs >out
grep -q 'lost=0(0.0%)' out
"$nine" fossil/flfmt -y -v "$(cat archive.vac)" fs
PLAN9_DISPLAY= "$nine" fossil/view fs >out
grep -q 'dirEntry elem=payload ' out
"$nine" fossil/flchk fs >out
grep -q 'lost=0(0.0%)' out
exported=$("$nine" fossil/fossil -c 'fsys main config fs' -c 'fsys main open -r' -c 'fsys main vac /')
"$nine" unvac -c "$exported" payload >out
cmp payload out
export NAMESPACE="$tmp"
mkfifo commands
"$nine" fossil/fossil -t -c "fsys main config fs $dst" -c 'fsys main open -r' -c 'srv fossil.sock' <commands >console &
fs_pid=$!
exec 3>commands
wait_socket fossil.sock
# Redial during service. A failed replacement must leave the session usable.
printf 'fsys main venti %s\nventi\nventi unix!%s/missing.sock\nepoch\n' "$venti" "$tmp" >&3
i=0
while ! grep -q 'low 1 hi 1' console; do
    i=$((i+1))
    test "$i" -lt 100 || exit 1
    sleep .05
done
test "$(grep -c '^error:' console)" -eq 1
# Remove the first server so the read requires the replacement.
kill "$dst_pid"
wait "$dst_pid" 2>/dev/null || :
dst_pid=
"$nine" 9p -A main read fossil.sock/payload >out
cmp payload out
printf 'quit\n' >&3
exec 3>&-
wait "$fs_pid"
fs_pid=
dd if=/dev/zero of=mirror bs=1048576 count=3 2>/dev/null
"$nine" venti/fmtarenas -a 1M dst mirror
"$nine" venti/mirrorarenas dst mirror 0-
cmp dst mirror
# Layout is the default 8192-byte block, 512 KiB map and 1 MiB arenas.
# Losing the reverse directory and trailer counts leaves the log intact.
first=$((270336+524288))
end=$((first+1048576))
dd if=/dev/zero of=mirror bs=1 seek=$((end-16384)) count=25 conv=notrunc 2>/dev/null
dd if=/dev/zero of=mirror bs=1 seek=$((end-8192+72)) count=8 conv=notrunc 2>/dev/null
dd if=/dev/zero of=mirror bs=1 seek=$((end-8192+92)) count=16 conv=notrunc 2>/dev/null
# The reference only compares explicitly selected arenas.
"$bin/venti/cmparenas" dst mirror >out 2>list
test ! -s out
test "$(wc -l <list)" -eq 2
"$nine" venti/cmparenas -b8K dst mirror dst0 missing >out 2>list
grep -q '^missing: did not find arena$' list
grep -q '^mismatch at fe000$' out
if test -n "${REF_INSPECT:-}"; then
    "$REF_INSPECT/cmparenas" -b8K dst mirror dst0 missing >record 2>dump
    cmp record out
    cmp dump list
fi
if "$nine" venti/checkarenas -a mirror 2>/dev/null; then exit 1; fi
"$nine" venti/checkarenas -af mirror dst0
cmp dst mirror
printf '\000' | dd of=mirror bs=1 seek=270336 conv=notrunc 2>/dev/null
cp mirror original
"$nine" venti/fixarenas -v mirror 0-
cmp original mirror
"$nine" venti/fixarenas -f -a 1M -b 8K mirror none
cmp dst mirror
# Truncated logs and invalid clump scores are never discarded by -f.
dd if=/dev/zero of=mirror bs=1 seek=$((first+8192+9)) count=20 conv=notrunc 2>/dev/null
cp mirror original
if "$nine" venti/fixarenas -f mirror 2>/dev/null; then exit 1; fi
cmp original mirror
cp dst mirror
dd if=/dev/zero of=index bs=1048576 count=2 2>/dev/null
dd if=/dev/zero of=bloom bs=1048576 count=1 2>/dev/null
"$nine" venti/fmtbloom -N 8 bloom
cp index index2
"$nine" venti/fmtisect -b 8192 sec2 index2
"$nine" venti/fmtisect -b 8192 sec index
printf 'index ix\narenas mirror\nisect index\nisect index2\nbloom bloom\nicmem 4K\n' >index.conf
if "$nine" venti/conf index >out 2>/dev/null; then exit 1; fi
"$nine" venti/conf -w index index.conf
"$bin/venti/conf" index >out
cmp index.conf out
if dd if=/dev/zero bs=8192 count=1 2>/dev/null | "$nine" venti/conf -w index 2>/dev/null; then exit 1; fi
"$nine" venti/conf index >out
cmp index.conf out
"$nine" venti/fmtindex index
cp index original
cp index2 original2
"$nine" venti/fmtindex -a index.conf
cmp original index
cmp original2 index2
# Inspect the arena directory before the index has been populated.
"$nine" venti/printmap -B 16K index.conf >out
grep -q '^index=ix version=1 blocksize=8192 tabsize=524288$' out
grep -Fq 'sect=sec for buckets [0,159)' out
grep -Fq 'sect=sec2 for buckets [159,318)' out
grep -Fq 'arena=dst0 at [1048576,2080768)' out
"$bin/venti/printarenas" -B16K index dst0 >list
test -s list
"$nine" venti/printarenas index.conf nowhere >out
test ! -s out
"$nine" venti/printarenas index.conf >list
"$nine" venti/printindex index >out
test ! -s out
cmp index original
cmp index2 original2
# A missing bucket must stop a paged service before it opens its listener.
if "$nine" venti/venti -rs -c index -a invalid >out 2>&1; then exit 1; fi
grep -q 'IndexMismatch' out
if "$nine" venti/checkindex -f index >out 2>&1; then exit 1; fi
grep -q 'IndexMismatch' out
cmp index original
cmp index2 original2
if "$nine" venti/buildindex -M1 index.conf >out 2>&1; then exit 1; fi
grep -q 'IndexMemoryTooSmall' out
cmp index original
cmp index2 original2
# Limit the sort to four records. Rebuild each section independently.
"$nine" venti/buildindex -M 152 -i sec index.conf
cmp index2 original2
"$nine" venti/buildindex -M 152 -b -i sec2 index.conf
"$nine" venti/checkindex index.conf
# Index order is by bucket. Arena order is by disk address.
"$bin/venti/printindex" index.conf sec >out
"$nine" venti/printindex index.conf sec2 >>out
"$nine" venti/printindex index.conf >dump
cmp out dump
sort out >record
sort list >dump
cmp record dump
if test -n "${REF_INSPECT:-}"; then
    for query in "printmap" "printindex" "printarenas" "printindex sec2" "printarenas dst0" "printarenas absent"; do
        set -- $query
        cmd=$1
        shift
        "$REF_INSPECT/$cmd" index.conf "$@" >record
        "$nine" "venti/$cmd" index.conf "$@" >out
        cmp record out
    done
    # ifileline discards comments even without preceding whitespace.
    # Both the header and the unterminated final directive are ignored.
    printf 'mgr ignore these fields\nindex ix#name\narenas mirror#data\nisect index\nisect index2\nbloom bloom\nicmem 0\nicmem 4K\nqueuewrites\nqueuewrites\nbad' >dump
    "$REF_INSPECT/printmap" dump >record
    "$nine" venti/printmap dump >out
    cmp record out
    "$nine" venti/clumpstats dump >record
    "$nine" venti/clumpstats index.conf >out
    cmp record out
    for bad in 'index ix' 'queuewrites extra' 'bogus key' 'icmem 32K' 'addr a extra'; do
        cp index.conf dump
        echo "$bad" >>dump
        for cmd in "$REF_INSPECT/printmap" "$bin/venti/printmap"; do
            if "$cmd" dump >out 2>&1; then exit 1; fi
        done
    done
fi
cmp dst mirror
cp index original
cp index2 original2
"$nine" venti/syncindex index
cmp original index
cmp original2 index2
"$nine" venti/syncindex -I 152 -B64K index
cmp original index
cmp original2 index2
"$nine" venti/venti -sw -c index -a "unix!$tmp/index.sock" &
fs_pid=$!
wait_socket index.sock
indexed="unix!$tmp/index.sock"
block=$(printf 'indexed-block' | "$nine" venti/write -h "$indexed")
test "$(printf 'indexed-block' | "$nine" venti/write -h "$indexed")" = "$block"
test "$(printf 'indexed-block' | "$nine" venti/write -t 8 -h "$indexed")" = "$block"
test "$("$nine" venti/read -t 8 -h "$indexed" "$block")" = indexed-block
test "$("$nine" venti/read -t 0 -h "$indexed" "$block")" = indexed-block
"$nine" venti/sync -h "$indexed"
"$nine" unvac -c -h "$indexed" archive.vac >out
cmp payload out
kill "$fs_pid"
wait "$fs_pid" 2>/dev/null || :
fs_pid=
"$nine" venti/checkindex index
# Cold lookup, a single index slot, and repeated data cache evictions.
bounded="unix!$tmp/bounded.sock"
"$nine" venti/venti -rs -I 64 -C 128 -c index -a "$bounded" &
fs_pid=$!
wait_socket bounded.sock
for kind in 0 8 0 8; do
    test "$("$nine" venti/read -t "$kind" -h "$bounded" "$block")" = indexed-block
done
"$nine" unvac -c -h "$bounded" archive.vac >out
cmp payload out
kill "$fs_pid"
wait "$fs_pid" 2>/dev/null || :
fs_pid=
cp bloom original
"$nine" venti/fmtbloom -N 8 bloom
if "$nine" venti/venti -rs -c index -a invalid >out 2>&1; then exit 1; fi
grep -q 'BloomMismatch' out
if "$nine" venti/checkindex -B 8K index >out 2>&1; then exit 1; fi
grep -q 'BloomMismatch' out
"$nine" venti/checkindex -ZfB16K index.conf scratch
cmp original bloom
test ! -e scratch
"$nine" venti/checkindex index
"$nine" venti/clumpstats index >out
grep -q '^clumps = [1-9]' out
"$nine" venti/rdarena -q mirror dst0 >arena
"$nine" venti/wrarena -v arena >out
grep -qx "$(cut -d: -f2 archive.vac)" out
"$nine" venti/wrarena -h /dev/null mirror
# Reset the arena and filter, leaving only unused buckets in the index.
"$nine" venti/fmtarenas -a 1M dst mirror
"$nine" venti/fmtbloom -N 8 bloom
if "$nine" venti/checkindex index >out 2>&1; then exit 1; fi
grep -q 'IndexMismatch' out
"$nine" venti/checkindex -Z index
"$nine" venti/verifyarena dst
"$nine" venti/checkarenas -a dst
"$nine" venti/clumpstats dst.conf >out
grep -q '^clumps = [1-9]' out
"$nine" venti/findscore dst "$(cat archive.vac)" >out
grep -q '^found 1 occurrences' out
"$nine" venti/venti -rs -c dst.conf -a "unix!$tmp/read.sock" &
dst_pid=$!
wait_socket read.sock
"$nine" unvac -c -h "unix!$tmp/read.sock" archive.vac >out
cmp payload out
