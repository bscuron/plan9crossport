// Venti's Whack compression uses MSB-first codes, an adaptive literal
// alphabet and a 16 KiB window of previously decoded bytes.
const std = @import("std");

const Bits = struct {
    input: []const u8,
    pos: usize = 0,
    fn take(b: *Bits, n: u5) !usize {
        if (b.pos + n > b.input.len * 8) return error.TruncatedWhack;
        var value: usize = 0;
        for (0..n) |_| {
            const bit = b.input[b.pos / 8] >> @as(u3, @intCast(7 - b.pos % 8)) & 1;
            value = (value << 1) | bit;
            b.pos += 1;
        }
        return value;
    }
    fn length(b: *Bits) !usize {
        if (try b.take(1) == 0) return 3;
        if (try b.take(1) == 0) return 4;
        if (try b.take(1) == 0) return 5 + try b.take(1);
        var code = try b.take(2);
        var width: usize = 1;
        var len: usize = 7;
        var double = true;
        while (code >= width) {
            len += width;
            if (len > 2051) return error.BadMatch;
            code = ((code - width) << 1) | try b.take(1);
            if (double) width *= 2;
            double = !double;
        }
        return len + code;
    }
    fn distance(b: *Bits) !usize {
        const shifts = [_]u5{ 5, 5, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 12, 13 };
        const bases = [_]usize{ 0, 32, 64, 96, 128, 192, 256, 384, 512, 768, 1024, 1536, 2048, 3072, 4096, 8192 };
        const index = try b.take(4);
        return bases[index] + 1 + try b.take(shifts[index]);
    }
};

pub fn decode(input: []const u8, out: []u8) !void {
    var b = Bits{ .input = input };
    var history: u4 = 15;
    var pos: usize = 0;
    while (b.input.len * 8 - b.pos >= 8) {
        if (try b.take(1) == 0) {
            if (pos == out.len) return error.BadLength;
            var lit: u8 = @intCast(try b.take(if (history == 0) 7 else 8));
            if (history == 0 and lit < 32) {
                const extra: u3 = if (lit < 24) 2 else 3;
                lit = ((lit << extra) | @as(u8, @intCast(try b.take(extra)))) -% 64;
            }
            out[pos] = lit;
            history = (history << 1) | @intFromBool(lit < 32 or lit > 127);
            pos += 1;
        } else {
            const n = try b.length();
            const off = try b.distance();
            if (off > pos or n > out.len - pos) return error.BadMatch;
            for (0..n) |_| {
                out[pos] = out[pos - off];
                pos += 1;
            }
        }
    }
    if (pos != out.len) return error.BadLength;
}

test "upstream Whack literal and overlapping match codes" {
    const text = "hello world hello world hello world hello world";
    const compressed = "\x34\x19\x4d\x86\xc6\xf2\x07\x76\xf7\x26\xc6\x42\x0f\xe7\x05\x80";
    var buf: [text.len]u8 = undefined;
    try decode(compressed, &buf);
    try std.testing.expectEqualStrings(text, &buf);
    try std.testing.expectError(error.BadMatch, decode("\x80\x00", &buf));
}
