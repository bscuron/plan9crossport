#!/bin/sh
# Run the Linux collector from both trees on identical procfs snapshots.
set -eu
PLAN9=$(cd "${PLAN9:-../plan9port}" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat >"$tmp/ref.c" <<'C'
#include <u.h>
#include <libc.h>
#include <bio.h>
#include <regexp.h>
#undef main
#define main auxstats_main
#include "main.c"
#undef main
#define main p9main
#undef open
#define open(path, mode) p9open((path)+1, mode)
#include "Linux.c"

void
main(void)
{
    int i;
    for(i=0; statfn[i]; i++)
        statfn[i](1);
    Binit(&bout, 1, OWRITE);
    for(i=0; statfn[i]; i++)
        statfn[i](0);
    Bflush(&bout);
    exits(nil);
}
C
cc -I"$PLAN9/include" -I"$PLAN9/src/cmd/auxstats" "$tmp/ref.c" \
    -L"$PLAN9/lib" -lregexp9 -lbio -l9 -lm -lpthread -o "$tmp/ref"
cat >"$tmp/sample.zig" <<'ZIG'
const std = @import("std");
pub fn main(init: std.process.Init) !void {
    var buf: [4096]u8 = undefined;
    var w = std.Io.File.stdout().writerStreaming(init.io, &buf);
    try @import("auxstats").linuxStats(init.io, .cwd(), &w.interface);
    try w.interface.flush();
}
ZIG
zig build-exe --dep auxstats -Mroot="$tmp/sample.zig" -Mauxstats=src/auxstats.zig -femit-bin="$tmp/sample"
cd "$tmp"
compare() {
    ./ref >want
    ./sample >got
    diff -u want got
}
compare
mkdir -p proc/net sys/class/power_supply/BAT0
echo 76 >sys/class/power_supply/BAT0/capacity
echo '0.375 0.25 0.2' >proc/loadavg
cat >proc/meminfo <<'DATA'
Mem: 8192 2048
Swap: 4096 3072
MemTotal: 4096 kB
SwapTotal: 512 kB
MemFree: 200 kB
Buffers: 10 kB
Cached: 1024 kB
SwapFree: 300 kB
Cached: 99
DATA
cat >proc/net/dev <<'DATA'
  eth0:1024 20 2 0 0 0 0 0 333 12 1 0 0 0 0 0
wlp2s0: 250 12 1 0 0 0 0 0 150 3 0 0 0 0 0 0
   lo: 200 15 3 0 0 0 0 0 210 1 0 0 0 0 0 0
wlan2: 200 5
DATA
cat >proc/net/wireless <<'DATA'
Inter-| sta-| Quality
 wlan0: 0000 67. -42. -256
 wlp2s0: 0000 39. -60. -256
 eth0: 0000 70.
 wlan1: 0000
 wlan3 0000 23
DATA
printf 'cpu 12 1 3 100\ncpu 18 2\nintr 15\nctxt 20\nprocesses 10\npgfault 30\n' >proc/stat
printf 'intr 23\npgfault 121\n' >proc/vmstat
compare
echo -1 >sys/class/power_supply/BAT0/capacity
awk 'BEGIN { for(i=1; i<=101; i++) print "pgfault", i }' >proc/vmstat
awk 'BEGIN { printf "%16383s", ""; print "intr 99" }' >proc/stat
compare
