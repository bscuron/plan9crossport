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
        for (src[0..len], 0..) |c, i| {
            const v = std.mem.indexOfScalar(u8, alphabet32, c) orelse 0;
            // strchr also matches the alphabet's terminator. Only the
            // three unmasked digits in lib9 retain that extra bit.
            const digit = if (c == 0 and (i == 2 or i == 5 or i == 7)) 32 else v;
            bits = (bits << 5) | @as(u6, @intCast(digit));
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

/// In encodefmt precision specifies the byte count before encoding.
/// Width still applies to the entire encoded string.
pub fn encodefmt(a: std.mem.Allocator, out: *std.Io.Writer, field: @import("utf.zig").StringFormat, verb: u8, long: bool, data: ?[]const u8) !void {
    const source = data orelse return field.fmtstrcpy(out, null);
    const invalid = "<encodefmt>";
    const n = field.precision orelse return field.fmtstrcpy(out, invalid);
    var format = field;
    format.precision = null;
    if (n > source.len) return format.fmtstrcpy(out, invalid);
    const len = switch (verb) {
        'H' => n * 2 + 1,
        '<' => (8 * n + 4) / 5 + 3,
        '[' => (8 * n + 5) / 6 + 4,
        else => return format.fmtstrcpy(out, invalid),
    };
    var local: [64]u8 = undefined;
    const buf = if (len <= local.len) local[0..len] else a.alloc(u8, len) catch return format.fmtstrcpy(out, invalid);
    defer if (len > local.len) a.free(buf);
    const count = switch (verb) {
        'H' => enc16(buf, source[0..n]),
        '<' => enc32(buf, source[0..n]).?,
        '[' => enc64(buf, source[0..n]),
        else => unreachable,
    };
    if (verb == 'H' and long) {
        for (buf[0..count]) |*c| c.* = std.ascii.toLower(c.*);
    }
    try format.fmtstrcpy(out, buf[0..count]);
}

test "encodefmt counts input bytes and pads the encoded result" {
    var buf: [200]u8 = undefined;
    var out = std.Io.Writer.fixed(&buf);
    const a = std.testing.allocator;
    try encodefmt(a, &out, .{ .width = 6, .precision = 2 }, 'H', true, "\xaa\xfc\x80");
    try encodefmt(a, &out, .{ .width = 6, .precision = 1, .left = true }, '[', false, "abc");
    try encodefmt(a, &out, .{ .precision = 3 }, '<', false, "\xff\xff\xff");
    try encodefmt(a, &out, .{}, 'H', false, "foo");
    try encodefmt(a, &out, .{ .precision = 3 }, 'H', false, null);
    try encodefmt(a, &out, .{ .precision = 34 }, 'H', false, &@as([34]u8, @splat(0xfa)));
    try std.testing.expectEqualStrings("  aafcYQ==  zzzi<encodefmt><ni", out.buffered()[0 .. out.end - 68]);
    for (0..34) |i| try std.testing.expectEqualStrings("FA", out.buffered()[out.end - 68 + 2 * i ..][0..2]);
}
