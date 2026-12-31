// lib9 fmtcharstod and Bgetd for buffered input. Leave the first byte
// following the number on the stream, including operators and newlines.
const std = @import("std");
const Reader = std.Io.Reader;

pub const powers = blk: {
    @setEvalBranchQuota(500000);
    var tab: [160]f64 = undefined;
    for (&tab, 0..) |*x, i| x.* = std.fmt.parseFloat(f64, std.fmt.comptimePrint("1e{d}", .{i})) catch unreachable;
    break :blk tab;
};

fn power(n: u32) f64 {
    if (n < 70) return powers[n];
    if (n > 308) return std.math.inf(f64);
    return power(n / 2) * power(n - n / 2);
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
    const factor = power(@abs(exponent));
    const value = if (exponent < 0) number / factor else number * factor;
    return if (negative) -value else value;
}

test "fmtcharstod consumes only a signed number and leaves its terminator" {
    var r = Reader.fixed(" -1.25e-1+2.e3\n");
    try std.testing.expectEqual(-0.125, try read(&r));
    try std.testing.expectEqual('+', try r.peekByte());
    try std.testing.expectEqual(2000, try read(&r));
    try std.testing.expectEqual('\n', try r.takeByte());
}
