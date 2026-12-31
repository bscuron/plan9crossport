// Plan 9 devdraw's Alt composition using plan9port lib/keyboard (5eb5c9fa).
const std = @import("std");
const keyboard = @import("keyboard.zig");
const Compose = @This();

active: bool = false,
pending: [9]u32 = undefined,
len: usize = 0,

// Return zero or more keys to deliver. Invalid combinations are replayed
// verbatim. A second Alt toggles composition off and discards the prefix.
pub fn feed(c: *Compose, k: u32) []const u32 {
    if (k == keyboard.Kalt) {
        c.* = .{ .active = !c.active };
        return &.{};
    }
    c.pending[c.len] = k;
    c.len += 1;
    const input = c.pending[0..c.len];
    if (c.active) switch (lookup(input)) {
        .more => return &.{},
        .rune => |r| {
            c.pending[0] = r;
            c.len = 1;
        },
        .literal => {},
    };
    const result = c.pending[0..c.len];
    c.active = false;
    c.len = 0;
    return result;
}

const Result = union(enum) { more, literal, rune: u32 };
fn lookup(input: []const u32) Result {
    if (input[0] == 'X') {
        var prefix: usize = 1;
        while (prefix < input.len and prefix < 3 and input[prefix] == 'X') prefix += 1;
        var code: u32 = 0;
        for (input[prefix..]) |r| {
            if (r >= 128) return .literal;
            const digit = std.fmt.charToDigit(@intCast(r), 16) catch return .literal;
            code = 16 * code + digit;
            if (code > 0x10ffff) return .literal;
        }
        if (input.len < 3 + 2 * prefix) return .more;
        if (code == 0 or (code >= 0xd800 and code <= 0xdfff)) return .literal;
        return .{ .rune = code };
    }
    // The first six bytes contain the hexadecimal rune and padding.
    // The mnemonic column starts at byte six, including the leading
    // space in the mnemonic for dotless i.
    var rows = std.mem.tokenizeScalar(u8, @embedFile("keyboard.tbl"), '\n');
    while (rows.next()) |row| {
        var rest: []const u8 = row[6..18];
        while (rest.len >= 2) {
            const n = 2 + (std.mem.findScalar(u8, rest[2..], ' ') orelse rest.len - 2);
            const seq = rest[0..n];
            rest = std.mem.trimStart(u8, rest[n..], " ");
            if (input.len > n) continue;
            for (input, seq[0..input.len]) |r, ch| {
                if (r != ch) break;
            } else {
                if (input.len < n) return .more;
                return .{ .rune = std.fmt.parseInt(u32, std.mem.trimEnd(u8, row[0..5], " "), 16) catch unreachable };
            }
        }
    }
    return .literal;
}

test "Alt compose, hexadecimal input, cancellation and literal fallback" {
    const t = std.testing;
    var c = Compose{};
    for ([_]struct { []const u8, u32 }{ .{ "'e", 'é' }, .{ "ab", '↔' }, .{ " i", 'ı' }, .{ ":,", '😂' }, .{ "X03bb", 'λ' }, .{ "XX1F680", '🚀' }, .{ "XXX010000", 0x10000 } }) |pair| {
        try t.expectEqual(0, c.feed(keyboard.Kalt).len);
        const seq = pair[0];
        for (seq[0 .. seq.len - 1]) |r| try t.expectEqual(0, c.feed(r).len);
        try t.expectEqualSlices(u32, &.{pair[1]}, c.feed(seq[seq.len - 1]));
    }
    _ = c.feed(keyboard.Kalt);
    _ = c.feed('X');
    try t.expectEqualSlices(u32, &.{ 'X', 'g' }, c.feed('g'));
    _ = c.feed(keyboard.Kalt);
    _ = c.feed('X');
    _ = c.feed(keyboard.Kalt);
    try t.expectEqualSlices(u32, &.{'X'}, c.feed('X'));
}
