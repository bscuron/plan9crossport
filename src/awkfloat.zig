// awk delegates numeric output to C printf. Round the exact binary value,
// since rounding a shortest round-trip string gives a different answer for
// values such as 2.675. A binary64 needs at most 767 significant digits.
const std = @import("std");
const Format = @import("floatfmt.zig").Format;
const Str = []const u8;
const Decimal = struct {
    digits: [800]u8 = undefined,
    n: usize = 0,
    exp: i32 = 0,

    fn from(value: f64) !Decimal {
        if (value == 0) return .zero();
        const bits: u64 = @bitCast(value);
        const exponent: u11 = @truncate(bits >> 52);
        var mantissa: u64 = @as(u52, @truncate(bits));
        if (exponent != 0) mantissa |= 1 << 52;
        var power = @as(i32, @max(exponent, 1)) - 1023 - 52;
        const removable = @min(@ctz(mantissa), @max(0, -power));
        mantissa >>= @intCast(removable);
        power += @intCast(removable);
        // m * 2^-k = m * 5^k / 10^k. Accumulate nine decimal digits
        // per limb and multiply by chunks that fit in a single u64.
        const base = 1_000_000_000;
        var limbs: [88]u32 = undefined;
        var count: usize = 0;
        while (mantissa != 0) : (mantissa /= base) {
            limbs[count] = @intCast(mantissa % base);
            count += 1;
        }
        var remaining = @abs(power);
        while (remaining != 0) {
            const steps = @min(remaining, if (power < 0) @as(u32, 12) else 29);
            const factor: u64 = if (power < 0) std.math.pow(u64, 5, steps) else @as(u64, 1) << @intCast(steps);
            var carry: u64 = 0;
            for (limbs[0..count]) |*limb| {
                const next = limb.* * factor + carry;
                limb.* = @intCast(next % base);
                carry = next / base;
            }
            if (carry != 0) {
                limbs[count] = @intCast(carry);
                count += 1;
            }
            remaining -= steps;
        }
        var d = Decimal{};
        var w = std.Io.Writer.fixed(&d.digits);
        count -= 1;
        try w.print("{d}", .{limbs[count]});
        while (count > 0) {
            count -= 1;
            try w.print("{d:0>9}", .{limbs[count]});
        }
        d.n = w.end;
        d.exp = @as(i32, @intCast(d.n)) - 1 + @min(power, 0);
        return d;
    }
    fn zero() Decimal {
        var d = Decimal{ .n = 1 };
        d.digits[0] = '0';
        return d;
    }
    fn round(d: *Decimal, keep: i32, half_up: bool) void {
        if (keep >= d.n) return;
        if (keep < 0) {
            d.* = .zero();
            return;
        }
        const at: usize = @intCast(keep);
        const next = d.digits[at];
        const odd = at > 0 and (d.digits[at - 1] & 1) != 0;
        const up = next > '5' or (next == '5' and (half_up or odd or !std.mem.allEqual(u8, d.digits[at + 1 .. d.n], '0')));
        d.n = at;
        if (!up) {
            if (at == 0) d.* = .zero();
            return;
        }
        while (d.n > 0) {
            if (d.digits[d.n - 1] != '9') {
                d.digits[d.n - 1] += 1;
                return;
            }
            d.n -= 1;
        }
        d.n = 1;
        d.digits[0] = '1';
        d.exp += 1;
    }
    fn digit(d: *const Decimal, i: i32) u8 {
        if (i < 0 or i >= d.n) return '0';
        return d.digits[@intCast(i)];
    }
};
// Even the smallest subnormal binary64 has an exact fixed-point
// representation with 1074 fractional digits.
pub const max_precision = 1074;

pub fn render(f: Format, buf: []u8, value: f64) !Str {
    if (!std.math.isFinite(value)) {
        const upper = std.ascii.isUpper(f.verb);
        if (std.math.isNan(value)) return if (upper) "NAN" else "nan";
        return if (upper) "INF" else "inf";
    }
    if (f.precision > max_precision) return error.InvalidFormat;
    return renderDigits(f, buf, try Decimal.from(value), false);
}

// Plan 9 fmt first chooses a decimal representation that reads back as the
// original double. Several adjacent 17-digit strings can meet this test.
fn scale10(exponent: i32) f64 {
    const powers = @import("charstod.zig").powers;
    var n = @abs(exponent);
    var factor: f64 = 1;
    while (n >= powers.len) : (n -= powers.len - 1) factor *= powers[powers.len - 1];
    factor *= powers[n];
    return if (exponent < 0) 1.0 / factor else factor;
}

fn readBack(digits: u64, exponent: i32) !f64 {
    // fmtstrtod rejects a decimal point position below -310. The
    // formatter keeps trying to increment these tiny candidates.
    if (exponent == -308) {
        if (digits < 10_000_000_000_000) return 0;
        // Round to the full mantissa before ldexp reduces it to subnormal
        // precision. A single parse to f64 can choose the adjacent value.
        const scaled: f64 = @floatCast(@as(f128, @floatFromInt(digits)) * (1e-324 * 0x1p64));
        return scaled * 0x1p-64;
    }
    var buf: [32]u8 = undefined;
    const text = try std.fmt.bufPrint(&buf, "{d}e{d}", .{ digits, exponent - 16 });
    return std.fmt.parseFloat(f64, text);
}

// xdtoa adjusts a fixed-width decimal digit string. Carry and borrow
// change its stored exponent in the directions used by lib9/fltfmt.c,
// even where that gives a surprising result near a power of ten.
fn adjust(digits: *u64, exponent: *i32, up: bool) void {
    const first = 10_000_000_000_000_000;
    const last = 10 * first - 1;
    if (up) {
        if (digits.* == last) {
            digits.* = first;
            exponent.* -= 1;
        } else digits.* += 1;
    } else if (digits.* == first) {
        digits.* = last;
        exponent.* += 1;
    } else digits.* -= 1;
}

fn plan9(value: f64) !Decimal {
    if (value == 0) return .zero();
    var exp: i32 = @intFromFloat(@as(f64, @floatFromInt(std.math.frexp(value).exponent)) * 0.301029995664);
    // 10^309 overflows binary64. xdtoa backs up to the last finite
    // multiplier, retaining leading zeroes for subnormal significands.
    exp = @max(-308, exp);
    var g = value * scale10(-exp);
    while (g < 1 and exp > -308) {
        exp -= 1;
        g = value * scale10(-exp);
    }
    while (g >= 10) {
        exp += 1;
        g = value * scale10(-exp);
    }
    var digits: u64 = 0;
    for (0..17) |_| {
        digits = digits * 10 + @as(u64, @intFromFloat(g));
        g = (g - @floor(g)) * 10;
    }
    for (0..10) |_| {
        const back = try readBack(digits, exp);
        if (back == value) break;
        adjust(&digits, &exp, back < value);
    }
    // Prefer trailing 9s with a possible carry, then trailing 0s.
    for ([_]u64{ 10, 100, 1000 }) |unit| {
        const candidate = digits - digits % unit + unit - 1;
        if (candidate != digits and try readBack(candidate, exp) != value) break;
        digits = candidate;
    }
    if (digits % 10 == 9) {
        var next = digits;
        var next_exp = exp;
        adjust(&next, &next_exp, true);
        if (try readBack(next, next_exp) == value) {
            digits = next;
            exp = next_exp;
        }
    }
    for ([_]u64{ 10, 100, 1000 }) |unit| {
        const candidate = digits - digits % unit;
        if (candidate != digits and try readBack(candidate, exp) != value) break;
        digits = candidate;
    }
    var d = Decimal{};
    d.n = (try std.fmt.bufPrint(&d.digits, "{d:0>17}", .{digits})).len;
    d.exp = exp + @as(i32, @intCast(d.n)) - 17;
    return d;
}

pub fn renderPlan9(f: Format, buf: []u8, value: f64) !Str {
    return renderDigits(f, buf, try plan9(value), true);
}

fn renderDigits(f: Format, buf: []u8, initial: Decimal, half_up: bool) !Str {
    var d = initial;
    const verb = std.ascii.toLower(f.verb);
    const precision: i32 = @intCast(if (verb == 'g') @max(1, f.precision) else f.precision);
    d.round(switch (verb) {
        'e' => precision + 1,
        'g' => precision,
        else => d.exp + 1 + precision,
    }, half_up);
    const sci = verb == 'e' or (verb == 'g' and (d.exp < -4 or d.exp >= precision));
    const integer = if (sci) 1 else d.exp + 1;
    const fraction = if (verb == 'g') precision - integer else precision;
    var w = std.Io.Writer.fixed(buf);
    if (integer <= 0) try w.writeByte('0') else for (0..@intCast(integer)) |i| try w.writeByte(d.digit(@intCast(i)));
    if (fraction > 0 or f.alternate) try w.writeByte('.');
    for (0..@intCast(fraction)) |i| try w.writeByte(d.digit(integer + @as(i32, @intCast(i))));
    if (verb == 'g' and !f.alternate and fraction > 0) {
        while (w.buffer[w.end - 1] == '0') w.end -= 1;
        if (w.buffer[w.end - 1] == '.') w.end -= 1;
    }
    if (sci) try w.print("{c}{c}{d:0>2}", .{ if (std.ascii.isUpper(f.verb)) @as(u8, 'E') else 'e', if (d.exp < 0) @as(u8, '-') else '+', @abs(d.exp) });
    return w.buffered();
}
test "binary64 ties, negative decimal exponents and scientific rounding" {
    var buf: [600]u8 = undefined;
    for ([_]struct { Str, f64, Str }{
        .{ "%.2f", 2.675, "2.67" }, .{ "%.2f", 0.125, "0.12" },                               .{ "%.2f", 0.375, "0.38" },
        .{ "%.0f", 0.5, "0" },      .{ "%.0f", 0.75, "1" },                                   .{ "%.6g", 100000.5, "100000" },
        .{ "%.2g", 99.9, "1e+02" }, .{ "%.4g", 0.0000999999, "0.0001" },                      .{ "%.17g", 0.1, "0.10000000000000001" },
        .{ "%#.3g", 1, "1.00" },    .{ "%.6e", std.math.floatTrueMin(f64), "4.940656e-324" }, .{ "%.6E", std.math.floatMax(f64), "1.797693E+308" },
    }) |item| try std.testing.expectEqualStrings(item[2], try render(try Format.parse(item[0]), &buf, item[1]));
}
