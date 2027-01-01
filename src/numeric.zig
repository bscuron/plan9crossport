// lib9 integer conversions, IEEE binary64 helpers and decimal parsing.
const std = @import("std");
const Str = []const u8;
const infinity = 0x7ff0000000000000;
const magnitude = 0x7fffffffffffffff;

pub const p9pow10 = @import("charstod.zig").p9pow10;

/// lib9's atoi converts through strtol with base zero before narrowing.
pub fn p9atoi(text: Str) c_int {
    return @truncate(p9atol(text));
}

pub fn p9atol(text: Str) c_long {
    return @intCast(std.math.clamp(p9atoll(text), std.math.minInt(c_long), std.math.maxInt(c_long)));
}

pub fn p9atoll(text: Str) i64 {
    return @import("strtol.zig").atol(text);
}

pub fn NaN() f64 {
    return @bitCast(@as(u64, infinity | 1));
}

pub fn Inf(sign: c_int) f64 {
    return if (sign < 0) -std.math.inf(f64) else std.math.inf(f64);
}

pub fn isNaN(x: f64) bool {
    return @as(u64, @bitCast(x)) & magnitude > infinity;
}

pub fn isInf(x: f64, sign: c_int) bool {
    const bits: u64 = @bitCast(x);
    return bits & magnitude == infinity and (sign == 0 or (sign < 0) == (bits >> 63 != 0));
}

pub fn p9frexp(x: f64, exponent: *c_int) f64 {
    if (@import("builtin").link_libc) return std.c.frexp(x, exponent);
    if (isNaN(x) or isInf(x, 0)) return x;
    const result = std.math.frexp(x);
    exponent.* = result.exponent;
    return result.significand;
}

pub const Parsed = struct {
    value: f64,
    rest: Str,
    range_error: bool = false,
};

fn overflow(negative: bool, rest: Str) Parsed {
    return .{ .value = Inf(if (negative) -1 else 1), .rest = rest, .range_error = true };
}

/// Parse a decimal prefix. The unconsumed suffix corresponds to *endptr.
/// range_error reports the explicit ERANGE cases in lib9/fmt/strtod.c.
pub fn fmtstrtod(text: Str) Parsed {
    const s = std.mem.sliceTo(text, 0);
    var i = s.len - std.mem.trimStart(u8, s, " \t\n\x0b\x0c\r").len;
    const negative = i < s.len and s[i] == '-';
    if (negative or (i < s.len and s[i] == '+')) {
        i += 1;
    } else if (std.ascii.startsWithIgnoreCase(s[i..], "nan")) {
        return .{ .value = NaN(), .rest = text[i + 3 ..] };
    }
    if (std.ascii.startsWithIgnoreCase(s[i..], "inf")) {
        i += if (std.ascii.startsWithIgnoreCase(s[i..], "infinity")) @as(usize, 8) else 3;
        return overflow(negative, text[i..]);
    }

    // C reserves 50 digits of its 1500-byte scratch area for scaling.
    var buf: [1500]u8 = undefined;
    var n: usize = 0;
    var point: ?i32 = null;
    var any = false;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (c == '.' and point == null) {
            point = @intCast(n);
            continue;
        }
        if (!std.ascii.isDigit(c)) break;
        any = true;
        if (n == 0 and c == '0') {
            if (point) |*p| p.* -|= 1;
        } else if (n < 1450) {
            buf[5 + n] = c;
            n += 1;
        }
    }
    if (!any) return .{ .value = 0, .rest = text };

    var exp: i32 = 0;
    var end = i;
    if (i < s.len and (s[i] == 'e' or s[i] == 'E')) {
        i += 1;
        const neg = i < s.len and s[i] == '-';
        if (neg or (i < s.len and s[i] == '+')) i += 1;
        const start = i;
        while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1)
            exp = exp *% 10 +% (s[i] - '0');
        if (i > start) end = i;
        // The C scanner sets Fesign before checking whether '-' can
        // continue the token. Likewise a second '.' updates dp below.
        if (neg or (i < s.len and s[i] == '-')) exp = -%exp;
    }
    if (i < s.len and s[i] == '.') point = @intCast(n);
    const rest = text[end..];
    if (n == 0) return .{ .value = 0, .rest = rest };
    const dp = (point orelse @as(i32, @intCast(n))) +% exp;
    if (dp < -310) return .{ .value = 0, .rest = rest, .range_error = true };
    if (dp > 310) return overflow(negative, rest);

    // lib9 rounds to 53 bits before ldexp can produce a subnormal.
    // Scale tiny inputs by 2^16 in decimal first to retain that rounding.
    var first: usize = 5;
    const scaled = dp <= -307;
    if (scaled) {
        var carry: u32 = 0;
        var j = 5 + n;
        while (j > 5) {
            j -= 1;
            carry += @as(u32, buf[j] - '0') << 16;
            buf[j] = @intCast('0' + carry % 10);
            carry /= 10;
        }
        while (carry != 0) : (carry /= 10) {
            first -= 1;
            buf[first] = @intCast('0' + carry % 10);
        }
    }
    const suffix = std.fmt.bufPrint(buf[5 + n ..], "e{d}", .{dp - @as(i32, @intCast(n))}) catch unreachable;
    var x = std.fmt.parseFloat(f64, buf[first .. 5 + n + suffix.len]) catch unreachable;
    if (scaled) x *= 0x1p-16;
    return .{ .value = if (negative) -x else x, .rest = rest };
}

test "lib9 binary64 helpers preserve NaN payloads and signed infinity" {
    const t = std.testing;
    try t.expectEqual(0x7ff0000000000001, @as(u64, @bitCast(NaN())));
    try t.expect(isNaN(NaN()) and isNaN(-std.math.nan(f64)));
    try t.expect(!isNaN(Inf(-1)) and !isInf(NaN(), 0));
    try t.expect(isInf(Inf(-2), -1) and isInf(Inf(0), 1));
    try t.expect(!isInf(Inf(-1), 2) and isInf(Inf(-1), 0));
    var exp: c_int = undefined;
    try t.expectEqual(-0.75, p9frexp(-12, &exp));
    try t.expectEqual(4, exp);
    try t.expectEqual(0.5, p9frexp(@bitCast(@as(u64, 1)), &exp));
    try t.expectEqual(-1073, exp);
}

test "fmtstrtod retains lib9 token boundaries and exact rounding" {
    const t = std.testing;
    const Case = struct { Str, Str, u64 };
    const cases = [_]Case{
        .{ " \tNaN(1)", "(1)", 0x7ff0000000000001 },
        .{ "+nan", "+nan", 0 },
        .{ "-INFINITY...", "...", 0xfff0000000000000 },
        .{ " \n.", " \n.", 0 },
        .{ "-0e5!", "!", 0 },
        .{ "2e+foo", "e+foo", 0x4000000000000000 },
        .{ "0x1a", "x1a", 0 },
        .{ "1.2.3", ".3", 0x4028000000000000 },
        .{ "1e2-3", "-3", 0x3f847ae147ae147b },
        .{ "0.005", "", 0x3f747ae147ae147b },
        .{ "1e-311", "", 0x1d74124e3d1 },
        .{ "1.7976931348623157e308", "", 0x7fefffffffffffff },
        .{ "9007199254740993", "", 0x4340000000000000 },
    };
    for (cases) |case| {
        const result = fmtstrtod(case[0]);
        try t.expectEqualStrings(case[1], result.rest);
        try t.expectEqual(case[2], @as(u64, @bitCast(result.value)));
    }
    for ([_]Str{ "-1e-312", "inf", "1e310" }) |s| try t.expect(fmtstrtod(s).range_error);
}

test "lib9 base-zero conversions saturate at long and vlong widths" {
    const t = std.testing;
    try t.expectEqual(0, p9atoi("09"));
    try t.expectEqual(8, p9atol("010tail"));
    try t.expectEqual(-26, p9atoll(" \t-0x1a\x00ignored"));
    try t.expectEqual(std.math.maxInt(i64), p9atoll("9223372036854775808"));
    try t.expectEqual(std.math.minInt(i64), p9atoll("-9223372036854775809"));
    try t.expectEqual(std.math.maxInt(c_long), p9atol("9223372036854775808"));
    try t.expectEqual(std.math.minInt(c_long), p9atol("-9223372036854775809"));
    try t.expectEqual(if (@bitSizeOf(c_long) == 32) std.math.maxInt(i32) else std.math.minInt(i32), p9atoi("2147483648"));
}
