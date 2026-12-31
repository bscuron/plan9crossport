const std = @import("std");
const ppm = @import("ppm.zig");
const mem = @import("memdraw.zig");
const d = @import("draw.zig");
const Str = []const u8;
const Alloc = std.mem.Allocator;
const Cursor = struct {
    bytes: Str,
    fn take(c: *Cursor, n: usize) !Str {
        if (n > c.bytes.len) return error.Truncated;
        const result = c.bytes[0..n];
        c.bytes = c.bytes[n..];
        return result;
    }
    fn byte(c: *Cursor) !u8 {
        return (try c.take(1))[0];
    }
    fn table(c: *Cursor, flags: u8) !Str {
        if (flags & 128 == 0) return "";
        return c.take(@as(usize, 6) << @intCast(flags & 7));
    }
    fn blocks(c: *Cursor, a: Alloc, dst: ?*std.ArrayList(u8)) !void {
        while (true) {
            const n = try c.byte();
            if (n == 0) return;
            const b = try c.take(n);
            if (dst) |list| try list.appendSlice(a, b);
        }
    }
};
fn decode(src: Str, min: u8, out: []u8) !void {
    if (min < 2 or min > 8) return error.BadCodeSize;
    const reset = @as(u16, 1) << @intCast(min);
    var prefix: [4096]u16 = undefined;
    var suffix: [4096]u8 = undefined;
    var scratch: [4096]u8 = undefined;
    var next = reset + 2;
    var width: u5 = @intCast(min + 1);
    var bits: u32 = 0;
    var count: u5 = 0;
    var pos: usize = 0;
    var written: usize = 0;
    var previous: ?u16 = null;
    var first: u8 = 0;
    while (written < out.len) {
        while (count < width) {
            if (pos >= src.len) return error.Truncated;
            bits |= @as(u32, src[pos]) << count;
            count += 8;
            pos += 1;
        }
        const code: u16 = @intCast(bits & ((@as(u32, 1) << width) - 1));
        bits >>= width;
        count -= width;
        if (code == reset) {
            next = reset + 2;
            width = @intCast(min + 1);
            previous = null;
            continue;
        }
        if (code == reset + 1 or code > next) return error.BadCode;
        var cursor = code;
        var n: usize = 0;
        if (code == next) {
            cursor = previous orelse return error.BadCode;
            scratch[n] = first;
            n += 1;
        }
        while (cursor >= reset) {
            if (cursor >= next or cursor < reset + 2 or n >= scratch.len) return error.BadCode;
            scratch[n] = suffix[cursor];
            n += 1;
            cursor = prefix[cursor];
        }
        first = @intCast(cursor);
        if (out.len - written < n + 1) return error.BadLength;
        out[written] = first;
        written += 1;
        while (n != 0) {
            n -= 1;
            out[written] = scratch[n];
            written += 1;
        }
        if (previous) |prev| {
            if (next < 4096) {
                prefix[next] = prev;
                suffix[next] = first;
                next += 1;
                if (width < 12 and next == @as(u32, 1) << width) width += 1;
            }
        }
        previous = code;
    }
}
const Pixels = struct {
    indexes: Str,
    table: Str,
    width: usize,
    pub fn pixel(p: Pixels, x: usize, y: usize) ![3]i32 {
        const off = @as(usize, p.indexes[y * p.width + x]) * 3;
        if (off + 3 > p.table.len) return error.BadPalette;
        return .{ p.table[off], p.table[off + 1], p.table[off + 2] };
    }
};
pub fn read(a: Alloc, bytes: Str, opt: ppm.Options, name: Str) !mem.Image {
    var c = Cursor{ .bytes = bytes };
    const hdr = try c.take(13);
    if (!std.mem.eql(u8, hdr[0..6], "GIF87a") and !std.mem.eql(u8, hdr[0..6], "GIF89a")) return error.BadSignature;
    const global = try c.table(hdr[10]);
    var transparent: ?u8 = null;
    var count: usize = 0;
    var result: ?mem.Image = null;
    errdefer if (result) |*im| im.deinit();
    while (c.bytes.len != 0) {
        switch (try c.byte()) {
            0x3b => break,
            0x21 => {
                const id = try c.byte();
                if (id == 0xf9) {
                    const ctl = try c.take(try c.byte());
                    if (ctl.len != 4) return error.BadControl;
                    transparent = if (ctl[0] & 1 != 0) ctl[3] else null;
                }
                try c.blocks(a, null);
            },
            0x2c => {
                const desc = try c.take(9);
                const width = std.mem.readInt(u16, desc[4..6], .little);
                const height = std.mem.readInt(u16, desc[6..8], .little);
                if (width == 0 or height == 0) return error.BadDimensions;
                const local = try c.table(desc[8]);
                const table = if (local.len != 0) local else global;
                const min = try c.byte();
                count += 1;
                if (count > 1) {
                    try c.blocks(a, null);
                    continue;
                }
                var packed_bytes: std.ArrayList(u8) = .empty;
                defer packed_bytes.deinit(a);
                try c.blocks(a, &packed_bytes);
                const indexes = try a.alloc(u8, @as(usize, width) * height);
                defer a.free(indexes);
                if (desc[8] & 64 != 0) {
                    const tmp = try a.alloc(u8, indexes.len);
                    defer a.free(tmp);
                    try decode(packed_bytes.items, min, tmp);
                    var off: usize = 0;
                    for ([_]usize{ 0, 4, 2, 1 }, [_]usize{ 8, 8, 4, 2 }) |start, step| {
                        var y = start;
                        while (y < height) : (y += step) {
                            @memcpy(indexes[y * width ..][0..width], tmp[off..][0..width]);
                            off += width;
                        }
                    }
                } else try decode(packed_bytes.items, min, indexes);
                var im = try ppm.convert(a, width, height, false, opt, Pixels{ .indexes = indexes, .width = width, .table = table });
                if (transparent) |index| {
                    defer im.deinit();
                    var alpha = try mem.Image.init(a, im.r, (im.chan << 8) | 0x48);
                    for (indexes, 0..) |v, i| {
                        const pt = d.Pt(@intCast(i % width), @intCast(i / width));
                        alpha.put(pt, if (v == index) 0 else (im.pixel(pt) << 8) | 255);
                    }
                    result = alpha;
                } else result = im;
            },
            else => return error.BadBlock,
        }
    }
    if (count > 1) std.debug.print("gif: warning: only writing first image in {d}-image GIF {s}\n", .{ count, name });
    return result orelse error.NoImage;
}
test "GIF clear and repeated pattern codes" {
    var out: [3]u8 = undefined;
    try decode(&.{ 0x84, 0x0b }, 2, &out);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0 }, &out);
}
