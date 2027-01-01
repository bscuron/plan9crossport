//! lib9 u16, u32 and u64. Encoder counts exclude the terminating NUL.
const std = @import("std");
const hex = "0123456789ABCDEF";
const alphabet32 = "23456789abcdefghijkmnpqrstuvwxyz";
const alphabet64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

pub fn enc16(out: []u8, in: []const u8) usize {
    if (out.len == 0) return 0;
    const n = @min(in.len, (out.len - 1) / 2);
    for (in[0..n], 0..) |c, i| {
        out[2 * i] = hex[c >> 4];
        out[2 * i + 1] = hex[c & 15];
    }
    out[2 * n] = 0;
    return 2 * n;
}

pub fn dec16(out: []u8, in: []const u8) usize {
    var high: ?u8 = null;
    var n: usize = 0;
    for (in) |c| {
        // Even letters beyond F contribute to the accumulated byte.
        const v = std.fmt.charToDigit(c, 36) catch continue;
        if (high) |h| {
            if (n == out.len) break;
            out[n] = (h << 4) +% v;
            n += 1;
            high = null;
        } else high = v;
    }
    return n;
}

pub fn enc32(out: []u8, in: []const u8) ?usize {
    if (out.len <= (8 * in.len + 4) / 5) return null;
    var n: usize = 0;
    var src = in;
    while (src.len > 0) {
        const len: usize = @min(src.len, 5);
        // The original tail writes one symbol per byte plus one.
        // Its final symbol uses only the high portion of that group.
        var bits: u40 = 0;
        for (src[0..len], 0..) |c, i| bits |= @as(u40, c) << @intCast(32 - i * 8);
        const count = if (len == 5) @as(usize, 8) else len + 1;
        for (0..count) |i| {
            var digit: u5 = @truncate(bits >> @intCast(35 - i * 5));
            if (i == 3 and len == 3) digit &= 16;
            if (i == 4 and len == 4) digit &= 30;
            out[n] = alphabet32[digit];
            n += 1;
        }
        src = src[len..];
    }
    out[n] = 0;
    return n;
}

pub fn dec32(out: []u8, in: []const u8) ?usize {
    // C permits a one-byte overrun for a short buffer and a full group.
    if (out.len < in.len * 5 / 8) return null;
    var n: usize = 0;
    var src = in;
    while (src.len > 0) {
        const len: usize = @min(src.len, 8);
        if (len == 1 or len == 3 or len == 6) return null;
        var bits: u40 = 0;
        for (src[0..len]) |c| {
            const v = std.mem.indexOfScalar(u8, alphabet32, c) orelse 0;
            bits = (bits << 5) | @as(u5, @intCast(v));
        }
        for (0..len * 5 / 8) |i| {
            out[n] = @truncate(bits >> @intCast(len * 5 - (i + 1) * 8));
            n += 1;
        }
        src = src[len..];
    }
    return n;
}

pub fn enc64(out: []u8, in: []const u8) usize {
    if (out.len == 0) return 0;
    const len = @min(in.len, (out.len - 1) / 4 * 3);
    const result = std.base64.standard.Encoder.encode(out, in[0..len]);
    out[result.len] = 0;
    return result.len;
}

pub fn dec64(out: []u8, in: []const u8) usize {
    var bits: u24 = 0;
    var count: usize = 0;
    var n: usize = 0;
    for (in) |c| {
        const digit = std.mem.indexOfScalar(u8, alphabet64, c) orelse continue;
        bits = (bits << 6) | @as(u6, @intCast(digit));
        count += 1;
        if (count == 4) {
            if (out.len - n < 3) return n;
            std.mem.writeInt(u24, out[n..][0..3], bits, .big);
            n += 3;
            count = 0;
        }
    }
    if (count == 2 and n < out.len) {
        out[n] = @truncate(bits >> 4);
        n += 1;
    } else if (count == 3 and out.len - n >= 2) {
        std.mem.writeInt(u16, out[n..][0..2], @truncate(bits >> 2), .big);
        n += 2;
    }
    return n;
}

test "lib9 truncation and permissive alphabets" {
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("FF", buf[0..enc16(buf[0..4], "\xffa")]);
    try std.testing.expectEqualStrings("\x33", buf[0..dec16(&buf, "h-z")]);
    try std.testing.expectEqualStrings("zzzi", buf[0..enc32(&buf, "\xff\xff\xff").?]);
    try std.testing.expect(dec32(&buf, "ava") == null);
    try std.testing.expectEqualStrings("Zg==", buf[0..enc64(&buf, "f")]);
    try std.testing.expectEqualStrings("foo", buf[0..dec64(&buf, "Z=m 9v")]);
}
