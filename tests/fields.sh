#!/bin/sh
# Link the lib9 parity probes against the installed original.
set -eu
lib=${PLAN9:-../plan9port}/lib
# The installed archive contains a C main wrapper. Zig supplies its own.
tmp=$(mktemp -d)
trap 'rm -f "$tmp/lib9.a"; rmdir "$tmp"' EXIT
cp "$lib/lib9.a" "$tmp/lib9.a"
ar d "$tmp/lib9.a" main.o
zig test -lc "$lib/libip.a" "$lib/libbio.a" "$tmp/lib9.a" --dep plan9 -Mroot=tests/fields.zig -Mplan9=src/plan9.zig
