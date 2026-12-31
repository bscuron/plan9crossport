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

const shifts = [_]u5{ 5, 5, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 12, 13 };
const bases = [_]usize{ 0, 32, 64, 96, 128, 192, 256, 384, 512, 768, 1024, 1536, 2048, 3072, 4096, 8192 };

const Writer = struct {
    buf: []u8,
    pos: usize = 0,
    bits: u32 = 0,
    count: u5 = 0,
    history: u4 = 15,

    fn put(w: *Writer, value: u32, n: u5) !void {
        w.bits = (w.bits << n) | value;
        w.count += n;
        while (w.count >= 8) {
            if (w.pos == w.buf.len) return error.NoSpaceLeft;
            w.count -= 8;
            w.buf[w.pos] = @truncate(w.bits >> w.count);
            w.pos += 1;
        }
    }
    fn literal(w: *Writer, byte: u8) !void {
        const special = byte < 32 or byte > 127;
        if (w.history != 0) try w.put(byte, 9) else if (special) {
            const escaped = byte +% 64;
            try w.put(escaped, if (escaped < 96) 10 else 11);
        } else try w.put(byte, 8);
        w.history = (w.history << 1) | @intFromBool(special);
    }
    fn length(w: *Writer, n: usize) !void {
        switch (n) {
            3 => return w.put(2, 2),
            4 => return w.put(6, 3),
            5, 6 => return w.put(@intCast(28 + n - 5), 5),
            else => {},
        }
        var code: u32 = 60;
        var width: u32 = 1;
        var bits: u5 = 6;
        var remaining: u32 = @intCast(n - 7);
        while (remaining >= width) {
            remaining -= width;
            code = (code + width) << 1;
            if (bits % 2 == 0) width *= 2;
            bits += 1;
        }
        try w.put(code + remaining, bits);
    }
    fn distance(w: *Writer, n: usize) !void {
        var i: usize = 0;
        while (i + 1 < bases.len and n > bases[i + 1]) i += 1;
        try w.put(@intCast(i), 4);
        try w.put(@intCast(n - 1 - bases[i]), shifts[i]);
    }
};

// Keep a chain of previous positions for each three-byte prefix.
// Level six in the original arena writer checks at most 48 candidates.
pub const Encoder = struct {
    const window = 16384;
    const none = std.math.maxInt(u16);
    heads: [window]u16,
    links: [window]u16,

    fn bucket(input: []const u8) usize {
        const key: u32 = std.mem.readInt(u24, input[0..3], .big);
        return (key *% 0x6b43a9b5) >> 18;
    }

    /// Return null when raw storage is preferable. Output must not alias input.
    pub fn encode(e: *Encoder, input: []const u8, out: []u8) ?[]const u8 {
        if (input.len < 3 or input.len > none) return null;
        var w = Writer{ .buf = out[0..@min(input.len - 1, out.len)] };
        @memset(&e.heads, none);
        var pos: usize = 0;
        var lits: usize = 0;
        var halfway = input.len / 2;
        while (pos < input.len) {
            var best: usize = 0;
            var offset: usize = 0;
            const limit = @min(input.len - pos, 2051);
            if (limit >= 3) {
                var prev: usize = e.heads[bucket(input[pos..])];
                for (0..48) |_| {
                    if (prev >= pos or pos - prev > window) break;
                    var n: usize = 0;
                    while (n < limit and input[pos + n] == input[prev + n]) n += 1;
                    if (n >= 3 and n > best) {
                        best = n;
                        offset = pos - prev;
                        if (n > 48 or n == limit) break;
                    }
                    prev = e.links[prev % window];
                }
            }
            if (best == 0) {
                w.literal(input[pos]) catch return null;
                lits += 1;
                if (pos > halfway) {
                    if (4 * pos < 5 * lits) return null;
                    halfway = input.len;
                }
                best = 1;
            } else {
                w.length(best) catch return null;
                w.distance(offset) catch return null;
            }
            const end = pos + best;
            while (pos < end) : (pos += 1) {
                if (pos + 3 > input.len) continue;
                const h = bucket(input[pos..]);
                e.links[pos % window] = e.heads[h];
                e.heads[h] = @intCast(pos);
            }
        }
        if (w.count != 0) w.put(0, 8 - w.count) catch return null;
        return w.buf[0..w.pos];
    }
};

test "Whack encoding agrees with upstream literals, escapes and long matches" {
    const t = std.testing;
    var e: Encoder = undefined;
    var buf: [4096]u8 = undefined;
    var back: [4096]u8 = undefined;
    const long: [4096]u8 = @splat('a');
    const phrase = "some text\xffmore!\x00\x8f";
    var text: [12 * phrase.len]u8 = undefined;
    for (0..12) |i| @memcpy(text[i * phrase.len ..][0..phrase.len], phrase);
    const cases = [_]struct { plain: []const u8, hex: []const u8 }{
        .{ .plain = &long, .hex = "30fffcff803ffe7e0000" },
        .{ .plain = "hello world hello world hello world hello world", .hex = "34194d86c6f20776f726c6420fe70580" },
        .{ .plain = &text, .hex = "399bcda6520746578740fcda6f39194844047ffddc20" },
    };
    for (cases) |c| {
        const encoded = e.encode(c.plain, &buf).?;
        try t.expectEqualSlices(u8, try std.fmt.hexToBytes(&back, c.hex), encoded);
        try decode(encoded, back[0..c.plain.len]);
        try t.expectEqualSlices(u8, c.plain, back[0..c.plain.len]);
    }
    try t.expect(e.encode("uncompressible", &buf) == null);
}
