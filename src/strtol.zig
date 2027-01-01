const std = @import("std");
const Str = []const u8;

// Both strtol and strtoul use base zero. Keep the unparsed suffix for
// compound ages, and consume all digits even when the value saturates.
pub const Number = struct { value: u64, rest: Str };

pub fn number(s: Str, signed: bool) Number {
    return parseNumber(s, signed, 0);
}

/// strtol(s, &end, 10) keeps leading zeroes decimal.
pub fn signedDecimal(s: Str) Number {
    return parseNumber(s, true, 10);
}

pub fn unsignedDecimal(s: Str) Number {
    return parseNumber(s, false, 10);
}

pub fn unsignedOctal(s: Str) Number {
    return parseNumber(s, false, 8);
}

/// strtoul(s, &end, 16) accepts a sign, whitespace and an optional 0x.
pub fn unsignedHex(s: Str) Number {
    return parseNumber(s, false, 16);
}

fn parseNumber(s: Str, signed: bool, comptime radix: u8) Number {
    var digits = std.mem.trimStart(u8, s, " \t\r\n\x0b\x0c");
    const neg = std.mem.startsWith(u8, digits, "-");
    if (neg or std.mem.startsWith(u8, digits, "+")) digits = digits[1..];
    var base: u8 = if (radix == 0) 10 else radix;
    if ((radix == 0 or radix == 16) and digits.len != 0 and digits[0] == '0') {
        if (radix == 0) base = 8;
        if (digits.len >= 3 and (digits[1] == 'x' or digits[1] == 'X') and std.ascii.isHex(digits[2])) {
            base = 16;
            digits = digits[2..];
        }
    }
    const limit: u64 = if (signed) @as(u64, std.math.maxInt(i64)) + @as(u64, @intFromBool(neg)) else std.math.maxInt(u64);
    var value: u64 = 0;
    var overflow = false;
    var i: usize = 0;
    while (i < digits.len) : (i += 1) {
        const digit = std.fmt.charToDigit(digits[i], base) catch break;
        if (value > (limit - digit) / base) overflow = true;
        value = value *% base +% digit;
    }
    if (i == 0) return .{ .value = 0, .rest = s };
    if (overflow) value = limit;
    if (neg and (signed or !overflow)) value = -%value;
    return .{ .value = value, .rest = digits[i..] };
}

pub fn atol(text: Str) i64 {
    return @bitCast(number(text, true).value);
}

pub fn atoi(text: Str) i32 {
    return @truncate(atol(text));
}

test "lib9 atol accepts numeric prefixes and saturates before narrowing" {
    try std.testing.expectEqual(0, atol("09"));
    try std.testing.expectEqual(-16, atol(" -0x10s"));
    try std.testing.expectEqual(8, atol("010"));
    try std.testing.expectEqual(-1, atoi("9223372036854775808"));
}
