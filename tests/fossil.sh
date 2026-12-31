#!/bin/sh
# Format only private temporary regular files.
set -eu
nine=${NINE:-zig-out/bin/9}
bin=$(cd "$(dirname "$nine")" && pwd)
nine=$bin/9
tmp=$(mktemp -d)
pid=
reader=
cleanup() {
    if test -n "$reader"; then
        kill "$reader" 2>/dev/null || :
        wait "$reader" 2>/dev/null || :
    fi
    if test -n "$pid"; then
        kill "$pid" 2>/dev/null || :
        wait "$pid" 2>/dev/null || :
    fi
    rm -f "$tmp/console" "$tmp/commands" "$tmp/live" "$tmp/inspect" "$tmp/scheduled" "$tmp/fsreopen" "$tmp/fsmutable" "$tmp/payload" "$tmp/image" "$tmp/conf" "$tmp/out" "$tmp/fstest"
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
PLAN9_DISPLAY= "$bin/fossil/view" image >out
grep -q 'header version=0x1 .*blockSize=0x1000' out
grep -q 'dirEntry elem=active ' out
if grep -q 'inactive Entry' out; then exit 1; fi
PLAN9_DISPLAY= "$nine" fossil/view -a image >out
grep -q 'inactive Entry' out

edit() {
    "$nine" fossil/fossil -c 'fsys main config image' -c 'fsys main open -V' "$@"
}
edit -c 'fsys main label 0x2' -c 'block 2 0xffe' -c 'block 2 4095 99' >out
grep -qx 'label 0x2 8 1 1 4294967295 0x1' out
grep -q 'block 0x2 4094 2 0000$' out
grep -q 'block 0x2 4095 1 00$' out
if edit -c 'block 2 4096' 2>/dev/null; then exit 1; fi
if edit -c 'label 0xffffffff' 2>/dev/null; then exit 1; fi
if edit -c 'block 2 0 1 ff' 2>/dev/null; then exit 1; fi
edit -c 'create /active/test adm adm d775' -c 'create /active/test/file adm adm 664'
edit -c 'fsys main wstat /active/test/file new - - 644 9000'
if edit -c 'create /active/lost adm adm d755' -c 'remove /active/test' 2>/dev/null; then exit 1; fi
if "$nine" fossil/fossil -c 'fsys main config image' -c 'fsys main open -rV' -c 'remove /active/test/new' 2>/dev/null; then exit 1; fi
"$nine" fossil/flchk -f -v image >out
grep -q 'lost=0(0.0%)' out
grep -qx '/active/test/' out
if grep -qx '/active/lost/' out; then exit 1; fi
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
grep -qx test out
"$nine" 9p read fstest/test/new >out
test "$(wc -c <out)" -eq 9000
kill "$pid"
wait "$pid" 2>/dev/null || :
pid=
edit -c 'remove /active/test/new /active/test'
"$nine" fossil/flchk -f -v image >out
grep -q 'lost=0(0.0%)' out
if grep -qx '/active/test/' out; then exit 1; fi

user=${USER:-${USERNAME:-none}}
"$nine" fossil/fossil -c 'fsys main config image' -c 'fsys main open -V' \
    -c "create /active/work $user $user d775" -c 'srv fsmutable' &
pid=$!
i=0
while ! test -S fsmutable; do
    i=$((i+1))
    test "$i" -lt 100 || exit 1
    sleep .05
done
dd if=/dev/zero of=payload bs=4096 count=8 2>/dev/null
printf 'after pointer boundary\n' >>payload
"$nine" 9p create fsmutable/work/file
"$nine" 9p write fsmutable/work/file <payload
"$nine" 9p read fsmutable/work/file >out
cmp payload out
"$nine" 9p create fsmutable/work/transient
"$nine" 9p rm fsmutable/work/transient
kill "$pid"
wait "$pid" 2>/dev/null || :
pid=
"$nine" fossil/flchk -f -v image >out
grep -q 'lost=0(0.0%)' out
edit -c 'snap -d /snapshot/one' -c 'snap -s /active/work -d /snapshot/two' \
    -c 'wstat /active/work/file - - - - 20' -c 'snap'
if edit -c 'remove /snapshot/one/work/file' 2>/dev/null; then exit 1; fi
"$nine" fossil/flchk -f -v image >out
grep -qx 'checking epoch 4...' out
grep -q 'lost=0(0.0%)' out
"$nine" fossil/fossil -c 'fsys main config image' -c 'fsys main open -rV' -c 'srv fsreopen' &
pid=$!
i=0
while ! test -S fsreopen; do
    i=$((i+1))
    test "$i" -lt 100 || exit 1
    sleep .05
done
"$nine" 9p read fsreopen/work/file >out
test "$(wc -c <out)" -eq 20
"$nine" 9p -A main read fsreopen/snapshot/one/work/file >out
cmp payload out
"$nine" 9p -A main read fsreopen/snapshot/two/file >out
cmp payload out
"$nine" 9p ls fsreopen/work/ >out
test "$(cat out)" = file
if "$nine" 9p rm fsreopen/work/file 2>/dev/null; then exit 1; fi
kill "$pid"
wait "$pid" 2>/dev/null || :
pid=
edit -c 'snapclean 60'
"$nine" fossil/flchk -f -v image >out
grep -qx '/snapshot/one/' out
# Snapshots made during the cutoff second are retained.
sleep 1
edit -c 'snapclean 0'
"$nine" fossil/flchk -f -v image >out
grep -q 'lost=0(0.0%)' out
if grep -qx '/snapshot/one/' out; then exit 1; fi
if grep -q '^checking epoch 1' out; then exit 1; fi
grep -qx '/active/work/' out
"$nine" fossil/fossil -t >out <<'CONSOLE'
fsys main config image
fsys main open -V
create /active/info adm adm 664
wstat /active/info - - - 644 32
stat /active/info
snaptime -a none -s 15 -t 1440
snaptime
df
epoch
sync
close
open -rV
remove /active/info
stat /active/info
unconfig
close
unconfig
fsys other config image
open -rV
df
quit
CONSOLE
test "$(grep -c 'stat /active/info info adm adm 644 32$' out)" -eq 2
grep -q 'main: .* used + .* free' out
grep -q 'low 4 hi 4' out
grep -q '^error: ReadOnly$' out
grep -q 'main sync: wrote 0 blocks' out
grep -q '^error: AlreadyOpen$' out
grep -q 'other: .* used + .* free' out

grep -q 'snaptime -a none -s 15 -t 1440' out
# Keep the console open while another process uses the same service.
mkfifo commands
"$nine" fossil/fossil -t -c 'fsys main config image' -c 'open -V' -c 'srv live' <commands >console &
pid=$!
exec 3>commands
wait_for_output() {
    i=0
    while ! grep -q "$1" console; do
        kill -0 "$pid"
        i=$((i+1))
        test "$i" -lt 100 || exit 1
        sleep .05
    done
}
printf 'create /active/work/posted %s %s 664\nstat /active/work/posted\n' "$user" "$user" >&3
wait_for_output 'stat /active/work/posted posted'
"$nine" 9p write live/work/posted <payload
printf 'wstat /active/work/posted moved - - - -\nstat /active/work/moved\n' >&3
wait_for_output "stat /active/work/moved moved .* 664 $(wc -c <payload | tr -d ' ')$"
# Halt only after earlier transactions commit. A pending read must resume
# with its original result after a console check and unhalt.
printf 'fsys main halt\ncheck\nremove /active/work/moved\n' >&3
wait_for_output '^error: Halted$'
grep -q 'lost=0(0.0%)' console
: >out
"$nine" 9p read live/work/moved >out 3>&- &
reader=$!
sleep .2
kill -0 "$reader"
test ! -s out
printf 'unhalt\nunhalt\n' >&3
wait_for_output '^error: NotHalted$'
wait "$reader"
reader=
cmp payload out
printf 'remove /active/work/moved /missing\nsnap -d /snapshot/posted\nepoch\n' >&3
wait_for_output 'hi 5'
grep -q '^error: FileNotFound$' console
"$nine" 9p -A main read live/snapshot/posted/work/moved >out
cmp payload out
printf 'close\nopen -rV\nsrv inspect\nremove /active/work/moved\nstat /active/work/moved\n' >&3
wait_for_output '^error: ReadOnly$'
test ! -S live
"$nine" 9p read inspect/work/moved >out
cmp payload out
printf 'quit\n' >&3
exec 3>&-
wait "$pid"
pid=
test ! -S inspect
# End of input while halted must release the service lock before shutdown.
printf 'halt\n' | "$nine" fossil/fossil -t -c 'fsys main config image' -c 'open -V' -c 'srv live' >out
test ! -s out
test ! -S live
"$nine" fossil/flchk -f -v image >out
grep -q 'lost=0(0.0%)' out

"$nine" fossil/fossil -c 'fsys main config image' -c 'fsys main open -V' \
    -c 'snaptime -s 1' -c 'srv scheduled' &
pid=$!
i=0
until test -S scheduled && "$nine" 9p -A main ls scheduled/snapshot/ >out && grep -q '^[0-9]' out; do
    i=$((i+1))
    test "$i" -lt 100 || exit 1
    sleep .1
done
"$nine" 9p create scheduled/work/after
"$nine" 9p write scheduled/work/after <payload
"$nine" 9p read scheduled/work/after >out
cmp payload out
