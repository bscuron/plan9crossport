// The fractional output loop in dc.c feeds the raw result of getdec back
// into mult. In a negative radix a sign byte can land inside that block.
// At odd scales dividing the copied digits by ten then exposes signed
// intermediate bytes, which can't be represented by a normalized integer.
const std = @import("std");

// dc.c chsign works on signed bytes, including those outside the normal
// digit range. The caller reserves one extra byte for a possible sign.
pub fn changeSign(digits: []i8, len: usize) usize {
    var carry: i32 = 0;
    for (digits[0..len]) |*d| {
        const c: i8 = @truncate(100 - @as(i32, d.*) - carry);
        carry = @intFromBool(c < 100);
        d.* = if (c >= 100) c - 100 else c;
    }
    if (carry != 0) {
        const sign = if (digits[len - 1] == 99) len - 1 else len;
        digits[sign] = -1;
        return sign + 1;
    }
    return if (len > 0 and digits[len - 1] == 0) len - 1 else len;
}

// The maximum scale is 99 (50 base-100 digits). A product adds at most
// 5 radix digits, a sign and a few guard digits for decimal division.
const Block = struct {
    digits: [64]i8 = @splat(0),
    len: usize = 0,

    fn append(b: *Block, v: i32) void {
        b.digits[b.len] = @truncate(v);
        b.len += 1;
    }
    fn negative(b: *const Block) bool {
        return b.len > 0 and b.digits[b.len - 1] < 0;
    }
    fn negate(b: *Block) void {
        b.len = changeSign(&b.digits, b.len);
    }
    fn multiply(radix: Block, fraction: Block) Block {
        var r = radix;
        var f = fraction;
        const neg = r.negative() != f.negative();
        if (r.negative()) r.negate();
        if (f.negative()) f.negate();
        var product: Block = .{};
        for (f.digits[0..f.len], 0..) |x, i| {
            var carry: i32 = 0;
            for (r.digits[0..r.len], 0..) |y, j| {
                const v = @as(i32, x) * y + product.digits[i + j] + carry;
                product.digits[i + j] = @truncate(@rem(v, 100));
                product.len = i + j + 1;
                carry = @divTrunc(v, 100);
            }
            if (carry != 0) product.append(carry);
        }
        if (neg) product.negate();
        return product;
    }

    // dc's long division specialized to a single divisor digit of ten.
    // Preserve the trial digit and final borrow correction, even when a
    // previous getdec left a negative byte below a leading zero.
    fn divideTen(b: *Block) i8 {
        if (b.len == 0) return 0;
        const neg = b.digits[b.len - 1] == -1;
        if (neg) b.negate();
        var dividend = b.digits;
        dividend[b.len] = 0;
        var borrow: i32 = 0;
        var i = b.len;
        while (i > 0) {
            i -= 1;
            const top = @as(i32, dividend[i + 1]) * 100 + dividend[i];
            const trial = if (i == 0) @divTrunc(top * 100 + 1, 1000) else @divTrunc(top * 100 + dividend[i - 1], 1001);
            const lo = @as(i32, dividend[i]) - @rem(trial * 10, 100);
            const hi = @as(i32, dividend[i + 1]) - @divTrunc(trial * 10, 100) - @as(i32, @intFromBool(lo < 0));
            borrow = @intFromBool(hi < 0);
            dividend[i] = @truncate(lo + (if (lo < 0) @as(i32, 100) else 0));
            if (i > 0 and hi + 100 * borrow != 0) dividend[i] +%= 100;
            b.digits[i] = @truncate(trial);
        }
        var rem = dividend[0];
        if (borrow != 0) {
            b.digits[0] -%= 1;
            rem = @intCast(@mod(@as(i32, rem) + 10, 100));
        }
        var carry: i32 = 0;
        for (b.digits[0..b.len]) |*d| {
            const v = @as(i32, d.*) + carry;
            carry = @intFromBool(v >= 100);
            d.* = @truncate(v - 100 * carry);
        }
        if (carry != 0) b.append(carry);
        while (b.len != 0 and b.digits[b.len - 1] == 0) b.len -= 1;
        if (neg) {
            b.negate();
            if (rem != 0) {
                var rest: Block = .{};
                rest.append(rem);
                rest.negate();
                rem = rest.digits[0];
            }
        }
        return rem;
    }

    fn split(b: Block, k: usize, fraction: *Block) Block {
        const keep = (k + 1) / 2;
        fraction.* = b;
        if (b.len < keep) return .{};
        fraction.len = keep;
        var integer: Block = .{};
        for (b.digits[k / 2 .. b.len]) |d| integer.append(d);
        if (k % 2 != 0) {
            var ten: Block = .{};
            ten.append(10);
            fraction.* = multiply(ten, fraction.*);
            // getdec reads exactly keep digits, padding with the block
            // reader's end marker, then appends an explicit zero.
            while (fraction.len < keep) fraction.append(-1);
            fraction.len = keep;
            fraction.append(0);
            _ = fraction.divideTen();
            _ = integer.divideTen();
        }
        return integer;
    }

    fn print(b: *Block, out: *std.Io.Writer, width: usize) !void {
        const neg = b.negative();
        if (neg) {
            try out.writeByte('-');
            b.negate();
        }
        var buf: [32]u8 = undefined;
        var n: usize = 0;
        while (b.len > 0) {
            if (n == buf.len) return error.InvalidNumber;
            n += 1;
            buf[buf.len - n] = @bitCast(b.divideTen() +% 48);
        }
        try out.splatByteAll('0', width -| (n + @as(usize, @intFromBool(neg))));
        try out.writeAll(buf[buf.len - n ..]);
        try out.writeByte(' ');
    }
};

pub fn write(out: *std.Io.Writer, decimal: []const u8, base: i32, k: usize, places: usize, width: usize) !void {
    std.debug.assert(k > 0 and k <= 99 and base < -1);
    var r = @abs(base);
    var radix: Block = .{};
    while (r != 0) : (r /= 100) radix.append(@intCast(r % 100));
    radix.negate();
    var fraction: Block = .{};
    var i = decimal.len;
    while (i != 0) {
        const start = i -| 2;
        fraction.append(try std.fmt.parseInt(i32, decimal[start..i], 10));
        i = start;
    }
    if (fraction.len == 1 and fraction.digits[0] == 0) fraction.len = 0;
    _ = fraction.split(k, &fraction);
    for (0..places) |_| {
        const product = Block.multiply(radix, fraction);
        var digit = product.split(k, &fraction);
        try digit.print(out, width);
    }
}

test "dc sign bytes survive the fractional block split at odd scales" {
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    try write(&out.writer, "1", -2, 3, 3, 2);
    try write(&out.writer, "7", -16, 5, 5, 3);
    try write(&out.writer, "2", -100, 5, 6, 3);
    try write(&out.writer, "99999", -100, 6, 7, 3);
    try std.testing.expectEqualStrings("00 -1 -1 " ++
        "000 -04 012 -10 -15 " ++
        "000 -7/ -19 -80 000 000 " ++
        "-10 -01 -99 000 000 000 000 ", out.written());
}
