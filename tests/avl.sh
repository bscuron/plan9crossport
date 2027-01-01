#!/bin/sh
# Compare the public Zig API to an installed build of plan9port.
set -eu
lib=${PLAN9:-../plan9port}/lib
exec zig test -lc "$lib/libavl.a" --dep avl -Mroot=tests/avl.zig -Mavl=src/avl.zig
