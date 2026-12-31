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
    "$client" ls acme | grep -qx new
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
    printf 'name /work\nclean\n' | "$client" write acme/"$id"/ctl
    "$client" read acme/index | grep -q '/work '
    printf delete | "$client" write acme/"$id"/ctl
    if "$client" read acme/index | grep -q '/work '; then exit 1; fi
done

# Only the private namespace's scratch files are saved.
printf put | "$bin/9p" write acme/1/ctl
test "$(cat "$NAMESPACE/file")" = λabc
printf 'external\n' >"$NAMESPACE/file"
if printf put | "$bin/9p" write acme/1/ctl 2>/dev/null; then exit 1; fi
test "$(cat "$NAMESPACE/file")" = external
printf get | "$bin/9p" write acme/1/ctl
test "$("$bin/9p" read acme/1/body)" = external
printf 'name %s/new file\n' "$NAMESPACE" | "$bin/9p" write acme/1/ctl
printf 'more\n' | "$bin/9p" write acme/1/body
if printf get | "$bin/9p" write acme/1/ctl 2>/dev/null; then exit 1; fi
printf put | "$bin/9p" write acme/1/ctl
"$bin/9p" read acme/1/body | cmp - "$NAMESPACE/new file"
