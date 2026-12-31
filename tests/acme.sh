#!/bin/sh
# Work in an isolated namespace, never in an existing Acme instance.
set -eu
bin=$(cd "$(dirname "${NINE:-zig-out/bin/9}")" && pwd)
NAMESPACE=$(mktemp -d)
export NAMESPACE
mkdir "$NAMESPACE/dir"
printf 'λabc\n' >"$NAMESPACE/file"
touch "$NAMESPACE/dir/visible" "$NAMESPACE/dir/hidden.o"
"$bin/acme" "$NAMESPACE/file" "$NAMESPACE/dir" &
pid=$!
trap 'kill "$pid" 2>/dev/null || :; wait "$pid" 2>/dev/null || :; rm -rf "$NAMESPACE"' EXIT
n=0
while ! test -S "$NAMESPACE/acme"; do
    n=$((n+1))
    test "$n" -lt 100
    sleep .05
done
for client in "$PLAN9/bin/9p" "$bin/9p"; do
    "$client" ls acme >"$NAMESPACE/root-list"
    for leaf in acme cons consctl draw editout index label log new; do
        grep -qx "$leaf" "$NAMESPACE/root-list"
    done
    "$client" ls acme/1 | grep -qx editout
    test -z "$("$client" ls acme/acme)"
    test "$("$client" read acme/acme/1/body)" = λabc
    if "$client" read acme/consctl 2>/dev/null; then exit 1; fi
    for leaf in editout 1/editout; do
        if printf ignored | "$client" write acme/"$leaf" 2>/dev/null; then exit 1; fi
    done
    printf '#1,#3' | "$client" write acme/1/addr
    printf 'dot=addr' | "$client" write acme/1/ctl
    test "$("$client" read acme/1/rdsel)" = ab
    printf 'Ωβ' | "$client" write acme/1/data
    test "$(winid=1 "$bin/wintext")" = λΩβc
    printf '#1,#3' | "$client" write acme/1/addr
    printf ab | "$client" write acme/1/data
    winid=2 "$bin/Getdir"
    test "$("$client" read acme/2/body)" = visible
    id=$("$client" read acme/new/ctl | awk '{print $1}')
    printf 'lock\nname /work\nclean\nunlock\n' | "$client" write acme/"$id"/ctl
    "$client" read acme/index | grep -q '/work '
    printf 'cleartag\nnomenu\nfont fix\n' | "$client" write acme/"$id"/ctl
    printf ' Look λ' | "$client" write acme/"$id"/tag
    printf 'name /work space\n' | "$client" write acme/"$id"/ctl
    test "$("$client" read acme/"$id"/tag)" = '/work space Del Snarf | Look λ'
    "$client" read acme/"$id"/ctl | grep -q 'lucm/'
    printf 'menu\nfont var\n' | "$client" write acme/"$id"/ctl
    "$client" read acme/"$id"/tag | grep -q ' Put .*| Look λ$'
    printf 'nomark' | "$client" write acme/"$id"/ctl
    printf 'start' | "$client" write acme/"$id"/body
    printf 'mark' | "$client" write acme/"$id"/ctl
    "$client" read acme/"$id"/ctl | awk '$9 != 1 || $10 != 0 {exit 1}'
    printf '#1,#4' | "$client" write acme/"$id"/addr
    printf 'dot=addr' | "$client" write acme/"$id"/ctl
    printf 'αλ' | "$client" write acme/"$id"/wrsel
    test "$("$client" read acme/"$id"/body)" = sαλt
    test "$("$client" read acme/"$id"/rdsel)" = αλ
    "$client" write acme/"$id"/wrsel </dev/null
    test "$("$client" read acme/"$id"/body)" = st
    printf delete | "$client" write acme/"$id"/ctl
    if "$client" read acme/index | grep -q '/work '; then exit 1; fi
done

# Console warnings use +Errors. Window diagnostics use the file directory.
printf 'label' | "$bin/9p" write acme/label
test -z "$("$bin/9p" read acme/label)"
printf 'first' | "$PLAN9/bin/9p" write acme/cons
printf 'second' | "$bin/9p" write acme/1/errors
errors=$("$bin/9p" read acme/index | awk '$6 == "+Errors" {print $1}')
window_errors=$("$bin/9p" read acme/index | awk -v name="$NAMESPACE/+Errors" '$6 == name {print $1}')
test "$("$bin/9p" read acme/"$errors"/body)" = 'first'
test "$("$bin/9p" read acme/"$window_errors"/body)" = 'second'

# Only the private namespace's scratch files are saved.
printf put | "$bin/9p" write acme/1/ctl
test "$(cat "$NAMESPACE/file")" = λabc
printf 'external\n' >"$NAMESPACE/file"
printf put | "$bin/9p" write acme/1/ctl
"$bin/9p" read acme/"$errors"/body | grep -qF "$NAMESPACE/file modified since last read"
test "$(cat "$NAMESPACE/file")" = external
printf get | "$bin/9p" write acme/1/ctl
test "$("$bin/9p" read acme/1/body)" = external
printf 'name %s/new file\n' "$NAMESPACE" | "$bin/9p" write acme/1/ctl
printf 'more\n' | "$bin/9p" write acme/1/body
printf get | "$bin/9p" write acme/1/ctl
"$bin/9p" read acme/"$errors"/body | grep -qF "$NAMESPACE/new file modified"
test "$("$bin/9p" read acme/1/body)" = "$(printf 'external\nmore')"
printf put | "$bin/9p" write acme/1/ctl
"$bin/9p" read acme/1/body | cmp - "$NAMESPACE/new file"

# Control-file parsing, error messages, and non-fatal font failures.
printf 'cleanshow' | "$bin/9p" write acme/1/ctl
for verb in name font dump dumpdir; do
    if printf '%s missing-newline' "$verb" | "$bin/9p" write acme/1/ctl 2>"$NAMESPACE/err"; then exit 1; fi
    grep -q 'ill-formed control message' "$NAMESPACE/err"
done
printf 'font no-such-acme.font\n' | "$bin/9p" write acme/1/ctl
"$bin/9p" read acme/"$errors"/body | grep -qF "can't open font file no-such-acme.font"

# Feed acme -l records in the upstream rows.c format. The unsaved body
# ends without a newline, immediately followed by a clean file record.
(
    NAMESPACE="$NAMESPACE/load"
    mkdir "$NAMESPACE"
    printf 'on disk\n' >"$NAMESPACE/clean"
    {
        printf '%s\n\n\n%11.7f %11.7f\n' "$NAMESPACE" 0 50
        printf 'w Newcol Exit\nc%11d New Delcol\n' 0
        printf 'F%11d %11d %11d %11d %11.7f %11d \n' 0 0 1 2 10 3
        printf '%11d %11d %11d %11d %11d  Del | \n' 1 7 3 0 1
        printf 'αβγ'
        printf 'f%11d %11d %11d %11d %11.7f \n' 1 2 0 0 10
        printf '%11d %11d %11d %11d %11d clean Del | \n' 2 12 8 0 0
    } >"$NAMESPACE/acme.dump"
    # A valid dump wins over additional files. Record the -m request
    # using a private helper and never mount anything in the test.
    mkdir "$NAMESPACE/tools" "$NAMESPACE/mount"
    cat >"$NAMESPACE/tools/mount9p" <<'HELPER'
#!/bin/sh
set -eu
test "$1" = -
test "$2" = "$NAMESPACE/mount"
python3 -c 'import socket; assert socket.socket(fileno=0).getpeername().endswith("/acme")'
touch "$NAMESPACE/requested"
HELPER
    chmod +x "$NAMESPACE/tools/mount9p"
    cp "$NAMESPACE/tools/mount9p" "$NAMESPACE/tools/9pfuse"
    USER=acme-fixture PATH="$NAMESPACE/tools:$PATH" PLAN9_DISPLAY=offscreen "$bin/acme" -D -m "$NAMESPACE/mount" -l "$NAMESPACE/acme.dump" "$NAMESPACE/ignored" &
    reload=$!
    trap 'kill "$reload" 2>/dev/null || :; wait "$reload" 2>/dev/null || :' EXIT
    n=0
    while ! test -S "$NAMESPACE/acme" || ! test -f "$NAMESPACE/requested"; do
        n=$((n+1))
        test "$n" -lt 100
        sleep .05
    done
    test "$("$bin/9p" read acme/1/rdsel)" = β
    test "$("$bin/9p" read acme/1/body)" = αβγ
    test "$("$bin/9p" read acme/2/body)" = "on disk"
    if "$bin/9p" read acme/index | grep -q ignored; then exit 1; fi
    USER=acme-fixture "$bin/9p" read acme/index >/dev/null
    "$PLAN9/bin/9p" read acme/index >/dev/null
    if USER=unrelated-acme-fixture "$bin/9p" read acme/index 2>"$NAMESPACE/refused"; then exit 1; fi
    grep -q 'permission denied' "$NAMESPACE/refused"
    grep -q 'client worker started' "$NAMESPACE/acme.tlog"
)
# Make the first file dirty for the menu events asserted by acme-mux.
printf "pending\n" | "$bin/9p" write acme/1/body
"$bin/9p" read acme/1/tag | grep -q "Undo Put |"
python3 "$(dirname "$0")/acme-mux.py" "$bin/9p"
python3 "$(dirname "$0")/acme-openfd.py" "$bin/9p"
