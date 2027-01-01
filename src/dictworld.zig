// "Languages of the World" records, from plan9port src/cmd/dict/world.c.
const std = @import("std");
const tables = @import("tcsdata.zig");
const chartab = @import("dictdata.zig").world;
const Str = []const u8;

// worldnextoff uses all three declared lengths even after a short read.
pub fn next(book: Str, start: usize) ?usize {
    if (start >= book.len or book.len - start < 6) return null;
    const record = book[start..];
    var total: usize = 6;
    for (0..3) |i| total += std.mem.readInt(u16, record[2 * i ..][0..2], .big);
    return start + total;
}

const Shift = enum { plain, jis, gb };

// Convert the dictionary's Shift-JIS byte pairs to row/cell indices.
// Most entries agree with tcs. The dictionary has its own punctuation,
// width folding and vowel mappings in jis208.c and gb2312.c.
fn pair(shift: Shift, high: u8, low: u8) u16 {
    var row = (@as(i32, high) - @as(i32, if (high >= 0xe0) 0xc1 else 0x81)) * 2 + 1;
    var cell: i32 = @as(i32, low) - 0x1f;
    if (cell > 0x60) cell -= 1;
    if (cell > 0x7e) {
        row += 1;
        cell -= 0x5e;
    }
    const index: usize = @intCast(row * 100 + cell - 0x20);
    const table: Str = if (shift == .jis) tables.tabkuten208 else tables.tabgb;
    if (index >= table.len / 2) return 0xffff;
    const mapped = std.mem.readInt(u16, table[2 * index ..][0..2], .little);
    if (shift == .jis) return switch (index) {
        117 => 0x203e,
        130 => 0xad,
        133 => 0xff5e,
        169 => 0x2264,
        170 => 0x2265,
        179 => 0xa5,
        181 => 0xa2,
        182 => 0xa3,
        244 => 0xac,
        262 => 0x2040,
        270 => 0x224c,
        294 => 0x20dd,
        else => mapped,
    };
    return switch (index) {
        104 => 0x2024,
        111 => 0x223c,
        128 => 0x301a,
        129 => 0x301b,
        146 => 0x1c1,
        148 => 0x2322,
        171 => '$',
        173 => 0xa2,
        174 => 0xa3,
        301...303, 305...393 => @intCast(index - 268),
        304 => 0xa5,
        394 => 0xaf,
        803 => 0x103,
        807 => 0x115,
        811 => 0x12d,
        815 => 0x14f,
        819 => 0x16d,
        else => mapped,
    };
}

pub fn print(printer: anytype, entry: Str, cmd: u8) !void {
    if (entry.len < 6) return;
    const head = std.mem.readInt(u16, entry[0..2], .big);
    var text = entry[6..];
    if (cmd == 'h') text = text[0..@min(head, text.len)];
    var shift: Shift = .plain;
    var hidden = false;
    var buf: [6]u8 = undefined;
    while (text.len != 0) {
        const b = text[0];
        text = text[1..];
        if (cmd == 'r') {
            try printer.byte(b);
            continue;
        }
        if (shift != .plain and ((b >= 0x81 and b < 0xa0) or (b >= 0xe0 and b < 0xf0) or b == 0xff)) {
            if (text.len == 0) break;
            const low = text[0];
            text = text[1..];
            if (b == 0xff and low == 0xff) {
                shift = .plain;
                continue;
            }
            const r = pair(shift, b, low);
            if (r == 0xffff)
                try printer.put(try std.fmt.bufPrint(&buf, "\\{x:0>2}\\{x:0>2}", .{ b, low }))
            else
                try printer.rune(r);
            continue;
        }
        switch (b) {
            0xfe => shift = .jis,
            0xff => shift = .gb,
            0xfb => hidden = true,
            0xfc => hidden = false,
            0x10, 0xc7, 0xc8, 0xd8...0xda, 0xdc...0xdf, 0xfd => {},
            else => if (chartab[b] == 0xffff) {
                try printer.put(try std.fmt.bufPrint(&buf, "\\{x:0>2}", .{b}));
            } else if (!hidden) try printer.rune(chartab[b]),
        }
    }
    try printer.nl(0);
}
