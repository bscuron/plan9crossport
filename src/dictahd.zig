// American Heritage Dictionary, second college edition.
// Port of plan9port src/cmd/dict/ahd.c.
const std = @import("std");
const utf = @import("utf.zig");
const Str = []const u8;

// Both the record scanner and the printer use absolute file offsets.
fn symbol(b: u8, pos: usize) u8 {
    return b ^ @as(u8, @truncate(pos >> 1));
}

pub fn next(book: Str, start: usize) ?usize {
    if (start >= book.len) return null;
    var fallback: ?usize = null;
    var marker: Str = "%@NL@%";
    var matched: usize = 0;
    for (book[start + 1 ..], start + 1..) |b, pos| {
        if (symbol(b, pos) != marker[matched]) {
            matched = 0;
            continue;
        }
        matched += 1;
        if (matched != marker.len) continue;
        const begin = pos + 1 - marker.len;
        if (fallback != null) return begin;
        fallback = begin;
        marker = "%@2@%";
        matched = 0;
    }
    return fallback;
}

fn character(c: u8) u8 {
    return switch (c) {
        0x82 => 'é',
        0x85 => 'à',
        0x89 => 'ë',
        0x8a => 'è',
        0xa4 => 'ñ',
        0xf8 => '°',
        0xf9 => '·',
        else => c,
    };
}

pub fn print(p: anytype, entry: Str, cmd: u8) !void {
    const saved = p.limit;
    defer p.limit = saved;
    p.limit = 80;
    var state: enum { text, percent, tag, close } = .text;
    var tag: [63]u8 = undefined;
    var n: usize = 0;
    for (entry, p.offset..) |b, pos| {
        const c = character(symbol(b, pos));
        switch (state) {
            .text => if (c == '%') {
                state = .percent;
                continue;
            },
            .percent => {
                if (c == '@') {
                    n = 0;
                    state = .tag;
                    continue;
                }
                try p.byte('%');
                state = .text;
            },
            .tag => {
                if (c == '@') {
                    state = .close;
                } else if (n < tag.len) {
                    tag[n] = c;
                    n += 1;
                }
                continue;
            },
            .close => {
                if (c == '%') {
                    const name = std.mem.sliceTo(tag[0..n], 0);
                    if (cmd == 'h' and std.mem.eql(u8, name, "EH")) break;
                    if (cmd == 'r') {
                        var buf: [3 * tag.len + 4]u8 = undefined;
                        const raw = try std.fmt.bufPrint(&buf, "%@{f}@%", .{utf.fmtString(name)});
                        for (raw) |v| try p.byte(v);
                    }
                    state = .text;
                } else {
                    for ([_]u8{ '@', c }) |v| {
                        if (n == tag.len) break;
                        tag[n] = v;
                        n += 1;
                    }
                    state = .tag;
                }
                continue;
            },
        }
        if (c == '\n') try p.nl(0) else try p.rune(c);
    }
    try p.nl(0);
}
