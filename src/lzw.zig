// GIF and PDF share 12-bit LZW dictionaries with clear and end codes.
// GIF packs codes least-significant bit first. PDF packs most-significant
// bit first and can increase the width one dictionary entry earlier.
const std = @import("std");
pub const Decoder = struct {
    src: []const u8,
    order: std.builtin.Endian,
    early: u1,
    reset: u16,
    initial: u5,
    width: u5,
    next_code: u16,
    pos: usize = 0,
    bits: u32 = 0,
    count: u5 = 0,
    previous: ?u16 = null,
    first: u8 = 0,
    prefix: [4096]u16 = undefined,
    suffix: [4096]u8 = undefined,
    scratch: [4096]u8 = undefined,

    pub fn init(src: []const u8, min: u8, order: std.builtin.Endian, early: u1) !Decoder {
        if (min < 2 or min > 8) return error.BadCodeSize;
        const reset = @as(u16, 1) << @intCast(min);
        return .{ .src = src, .order = order, .early = early, .reset = reset, .initial = @intCast(min + 1), .width = @intCast(min + 1), .next_code = reset + 2 };
    }
    fn read(d: *Decoder) !u16 {
        while (d.count < d.width) {
            if (d.pos >= d.src.len) return error.Truncated;
            const b: u32 = d.src[d.pos];
            d.bits = if (d.order == .little) d.bits | (b << d.count) else (d.bits << 8) | b;
            d.count += 8;
            d.pos += 1;
        }
        d.count -= d.width;
        const code = if (d.order == .little) d.bits else d.bits >> d.count;
        if (d.order == .little) d.bits >>= d.width;
        return @intCast(code & ((@as(u32, 1) << d.width) - 1));
    }
    /// Returns a decoded run valid until the next call, or null at EOD.
    pub fn next(d: *Decoder) !?[]const u8 {
        var code = try d.read();
        while (code == d.reset) {
            d.next_code = d.reset + 2;
            d.width = d.initial;
            d.previous = null;
            code = try d.read();
        }
        if (code == d.reset + 1) return null;
        if (code > d.next_code) return error.BadCode;
        var cursor = code;
        var start: usize = d.scratch.len;
        if (code == d.next_code) {
            cursor = d.previous orelse return error.BadCode;
            start -= 1;
            d.scratch[start] = d.first;
        }
        while (cursor >= d.reset) {
            if (cursor >= d.next_code or cursor < d.reset + 2 or start <= 1) return error.BadCode;
            start -= 1;
            d.scratch[start] = d.suffix[cursor];
            cursor = d.prefix[cursor];
        }
        d.first = @intCast(cursor);
        start -= 1;
        d.scratch[start] = d.first;
        if (d.previous) |prev| {
            if (d.next_code < 4096) {
                d.prefix[d.next_code] = prev;
                d.suffix[d.next_code] = d.first;
                d.next_code += 1;
                if (d.width < 12 and d.next_code + d.early == @as(u32, 1) << d.width) d.width += 1;
            }
        }
        d.previous = code;
        return d.scratch[start..];
    }
};
