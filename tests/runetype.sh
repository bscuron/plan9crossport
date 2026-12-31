#!/bin/sh
# Differential check against the installed original, including unassigned runes.
set -eu
: "${PLAN9:?set PLAN9 to a built plan9port tree}"
tmp=$(mktemp -d)
trap 'rm -f "$tmp/ref.c" "$tmp/ref" "$tmp/probe.zig" "$tmp/expected" "$tmp/actual"; rmdir "$tmp"' EXIT
cat >"$tmp/ref.c" <<'C'
#include <stdio.h>
#include <utf.h>

int main(void)
{
    for (Rune c = 0; c <= Runemax; c++) {
        int flags = islowerrune(c) + 2*isupperrune(c) + 4*istitlerune(c)
            + 8*isalpharune(c) + 16*isspacerune(c);
        Rune lo = tolowerrune(c), hi = toupperrune(c), title = totitlerune(c);
        if (flags || c != lo || c != hi || c != title)
            printf("%u %u %u %u %d\n", c, lo, hi, title, flags);
    }
    char text[] = "Aλ界𐀀Z";
    char buf[sizeof text];
    for (int i = 0; i <= sizeof text; i++) {
        int n = utfecpy(buf, buf+i, text) - buf;
        printf("%d %d %.*s\n", utfnlen(text, i), n, n, buf);
    }
    Rune rs[] = {'a', 0x3bb, 0x10000, 0}, copy[5];
    for (int i=0; i<=5; i++)
        printf("%ld\n", (long)(runestrecpy(copy, copy+i, rs)-copy));
    return 0;
}
C
cat >"$tmp/probe.zig" <<'ZIG'
const std = @import("std");
const u = @import("utf");
pub fn main(init: std.process.Init) !void {
    var buffer: [4096]u8 = undefined;
    var out = std.Io.File.stdout().writer(init.io, &buffer);
    for (0..u.max + 1) |i| {
        const c: u21 = @intCast(i);
        var flags: u8 = 0;
        inline for (.{u.islowerrune, u.isupperrune, u.istitlerune, u.isalpharune, u.isspacerune}, 0..) |test_rune, bit| {
            if (test_rune(c)) flags |= 1 << bit;
        }
        const lo = u.tolowerrune(c);
        const hi = u.toupperrune(c);
        const title = u.totitlerune(c);
        if (flags != 0 or c != lo or c != hi or c != title)
            try out.interface.print("{d} {d} {d} {d} {d}\n", .{c, lo, hi, title, flags});
    }
    const text = "Aλ界𐀀Z";
    var buf: [text.len+1]u8 = undefined;
    for (0..buf.len+1) |i| {
        const n = u.utfecpy(buf[0..i], text);
        try out.interface.print("{d} {d} {s}\n", .{u.utfnlen(text,i),n,buf[0..n]});
    }
    var copy: [5]u32 = undefined;
    for (0..copy.len+1) |i| {
        try out.interface.print("{d}\n", .{u.runestrecpy(copy[0..i], &.{'a',0x3bb,0x10000})});
    }
    try out.interface.flush();
}
ZIG
cc -I"$PLAN9/include" "$tmp/ref.c" "$PLAN9/lib/lib9.a" -o "$tmp/ref"
"$tmp/ref" >"$tmp/expected"
zig run -j1 --dep utf -Mroot="$tmp/probe.zig" -Mutf=src/utf.zig >"$tmp/actual"
cmp "$tmp/expected" "$tmp/actual"
