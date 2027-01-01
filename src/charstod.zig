// lib9/fmt/charstod.c and pow10.c for buffered input.
const std = @import("std");
const Reader = std.Io.Reader;

pub const powers = blk: {
    @setEvalBranchQuota(500000);
    var tab: [160]f64 = undefined;
    for (&tab, 0..) |*x, i| x.* = std.fmt.parseFloat(f64, std.fmt.comptimePrint("1e{d}", .{i})) catch unreachable;
    break :blk tab;
};

/// Match __fmtpow10's split products. In particular, negative powers
/// beyond the table multiply reciprocals rather than invert the product.
pub fn p9pow10(n: c_int) f64 {
    if (n > 308) return std.math.inf(f64);
    if (n < -323) return 0;
    if (@abs(n) < 70) {
        const factor = powers[@abs(n)];
        return if (n < 0) 1 / factor else factor;
    }
    const half = @divTrunc(n, 2);
    return p9pow10(half) * p9pow10(n - half);
}

fn peek(in: *Reader) Reader.ShortError!?u8 {
    return in.peekByte() catch |err| switch (err) {
        error.EndOfStream => null,
        else => |e| return e,
    };
}

fn sign(in: *Reader) !bool {
    const ch = try peek(in) orelse return false;
    if (ch == '+' or ch == '-') in.toss(1);
    return ch == '-';
}

/// The final callback in fmtcharstod consumes one terminating byte.
pub fn fmtcharstod(in: *Reader) !f64 {
    const value = try read(in);
    if (in.bufferedLen() != 0) in.toss(1);
    return value;
}

/// Bgetd and expression parsers leave that byte for the next read.
pub fn read(in: *Reader) !f64 {
    while (try peek(in)) |ch| {
        if (ch != ' ' and ch != '\t') break;
        in.toss(1);
    }
    const negative = try sign(in);
    var decimal = false;
    var places: i32 = 0;
    var number: f64 = 0;
    while (try peek(in)) |ch| {
        if (!decimal and ch == '.') {
            decimal = true;
        } else if (std.ascii.isDigit(ch)) {
            // Preserve the order of operations of the original conversion.
            number = number * 10 + @as(f64, @floatFromInt(ch)) - '0';
            if (decimal) places +|= 1;
        } else break;
        in.toss(1);
    }
    var exponent: i32 = 0;
    if (try peek(in)) |ch| {
        if (ch == 'e' or ch == 'E') {
            in.toss(1);
            const negate = try sign(in);
            while (try peek(in)) |digit| {
                if (!std.ascii.isDigit(digit)) break;
                exponent = exponent *| 10 +| @as(i32, digit - '0');
                in.toss(1);
            }
            if (negate) exponent = -exponent;
        }
    }
    exponent -|= places;
    const factor = p9pow10(@intCast(@min(@abs(exponent), 309)));
    const value = if (exponent < 0) number / factor else number * factor;
    return if (negative) -value else value;
}

test "buffered decimal parser leaves its terminator" {
    var r = Reader.fixed(" -1.25e-1+2.e3\n");
    try std.testing.expectEqual(-0.125, try read(&r));
    try std.testing.expectEqual('+', try r.peekByte());
    try std.testing.expectEqual(2000, try read(&r));
    try std.testing.expectEqual('\n', try r.takeByte());
}

test "lib9 fmtcharstod consumes lookahead even for incomplete exponents and invalid numbers" {
    const t = std.testing;
    const cases = [_]struct { []const u8, usize, u64 }{
        .{ " -1.25e-1+2", 10, 0xbfc0000000000000 },
        .{ "3.e+!xyz", 5, 0x4008000000000000 },
        .{ "foo", 1, 0 },
        .{ "1e-309", 6, 0 },
        .{ "2e308!", 6, 0x7ff0000000000000 },
        .{ "-0,", 3, 0x8000000000000000 },
        .{ " -.1.23", 5, 0xbfb999999999999a },
        .{ "", 0, 0 },
    };
    for (cases) |case| {
        var in = Reader.fixed(case[0]);
        try t.expectEqual(case[2], @as(u64, @bitCast(try fmtcharstod(&in))));
        try t.expectEqual(case[1], in.seek);
    }
}

test "lib9 pow10 retains table and split-product rounding" {
    const cases = [_]struct { c_int, u64 }{
        .{ 69, 0x4e428bc8abe49f64 },
        .{ 70, 0x4e772ebad6ddc73c },
        .{ 123, 0x59783425a5f872f1 },
        .{ 308, 0x7fe1ccf385ebc89d },
        .{ 309, 0x7ff0000000000000 },
        .{ -69, 0x319b9b6364f30304 },
        .{ -70, 0x316615e91d8f359d },
        .{ -123, 0x2665275ed8d8f36c },
        .{ -308, 0x000730d67819e8d3 },
        .{ -323, 2 },
        .{ -324, 0 },
    };
    for (cases) |case| try std.testing.expectEqual(case[1], @as(u64, @bitCast(p9pow10(case[0]))));
}
