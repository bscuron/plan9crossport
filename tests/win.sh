#!/bin/sh
set -eu
bin=$(cd "$(dirname "${NINE:-zig-out/bin/9}")" && pwd)
NAMESPACE=$(mktemp -d)
export NAMESPACE
"$bin/acme" &
server=$!
trap 'kill "$server" 2>/dev/null || :; wait "$server" || :; rm -f "$NAMESPACE/acme"; rmdir "$NAMESPACE"' EXIT
n=0
while ! test -S "$NAMESPACE/acme"; do
    n=$((n+1))
    test "$n" -lt 100
    sleep .05
done
timeout 10 "$bin/win" -n test /bin/sh -c 'test -t 0 && test -t 1 && test -t 2 && echo "$TERM_PROGRAM $winid λ"'
"$bin/9p" read acme/index | grep -q '/-test'
id=$("$bin/9p" read acme/index | awk '/\/-test/{print $1}')
test "$(winid=$id "$bin/wintext")" = "win $id λ"
