#!/bin/sh
# Only contact the private test service.
set -eu
bin=$(cd "${1:-zig-out/bin}" && pwd)
NAMESPACE=$(mktemp -d)
export NAMESPACE
"$bin/ramfs" -S local &
pid=$!
trap 'kill "$pid" 2>/dev/null || :; wait "$pid" 2>/dev/null || :; rm -f "$NAMESPACE/in" "$NAMESPACE/out" "$NAMESPACE/local"; rmdir "$NAMESPACE"' EXIT
n=0
while ! test -S "$NAMESPACE/local"; do
    n=$((n+1))
    test "$n" -lt 100
    sleep .05
done
test "$("$bin/netfilestat" local /)" = directory
test "$("$bin/netfilestat" local missing)" = nonexistent
"$bin/9p" create local/message
test "$("$bin/9" netfilestat local /message)" = file
test "$("$bin/netfileget" -d local /)" = "$(printf 'file\nmessage')"
dd if=/dev/zero bs=2048 count=10 >"$NAMESPACE/in" 2>/dev/null
printf 'tail α\n' >>"$NAMESPACE/in"
"$bin/netfileput" local /message <"$NAMESPACE/in"
"$bin/9" netfileget local /message >"$NAMESPACE/out"
cmp "$NAMESPACE/in" "$NAMESPACE/out"
printf short | "$bin/9" netfileput local message
test "$("$bin/9p" read local/message)" = short
printf 'new file' | "$bin/netfileput" local /draft
test "$("$bin/9p" read local/draft)" = 'new file'
if printf 'bad' | "$bin/netfileput" local /missing/leaf 2>/dev/null; then exit 1; fi
test "$("$bin/netfilestat" local missing)" = nonexistent
test "$("$bin/netfilestat" local leaf)" = nonexistent
if "$bin/netfileput" local / </dev/null 2>/dev/null; then exit 1; fi
