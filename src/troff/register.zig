// Numeric register state and conversions from plan9port troff/n4.c.
const std = @import("std");
const Register = @This();
const Writer = std.Io.Writer;

value: i64 = 0,
increment: i64 = 0,
format: u8 = 0,

pub fn setFormat(r: *Register, arg: []const u8) void {
    if (arg.len == 0) return;
    var digits: usize = 0;
    while (digits < arg.len and std.ascii.isDigit(arg[digits])) digits += 1;
    r.format = if (digits == 0) arg[0] else @intCast(@min(255, digits));
}

pub fn writeFormat(r: Register, out: *Writer) !void {
    if (r.format > 20) return out.writeByte(r.format);
    try out.splatByteAll('0', @max(1, r.format));
}

pub fn write(r: Register, out: *Writer, value: i64) !void {
    const n = @abs(value);
    if (value < 0) try out.writeByte('-');
    switch (r.format) {
        'A', 'a' => {
            if (n == 0) return out.writeByte('0');
            // Alphabetic numbers use 1..26 for A..Z, then AA..AZ.
            var buf: [16]u8 = undefined;
            var i: usize = buf.len;
            var left = n;
            while (left > 0) {
                left -= 1;
                i -= 1;
                buf[i] = r.format + @as(u8, @intCast(left % 26));
                left /= 26;
            }
            try out.writeAll(buf[i..]);
        },
        'I', 'i' => {
            if (n == 0) return out.writeByte('0');
            // Plan 9 uses W for 5000 and Z for 10000. Fall back to
            // decimal if the next symbol would be outside these tables.
            if (n >= 40000) return out.print("{d}", .{n});
            const ones = if (r.format == 'I') "IXCMZ" else "ixcmz";
            const fives = if (r.format == 'I') "VLDW" else "vldw";
            var power: u64 = 10000;
            for (ones, 0..) |_, j| {
                const i = ones.len - 1 - j;
                const digit = n / power % 10;
                power /= 10;
                if (digit == 4 or digit == 9) {
                    try out.writeByte(ones[i]);
                    try out.writeByte(if (digit == 4) fives[i] else ones[i + 1]);
                } else {
                    if (digit >= 5) try out.writeByte(fives[i]);
                    try out.splatByteAll(ones[i], @intCast(digit % 5));
                }
            }
        },
        else => {
            var buf: [20]u8 = undefined;
            const digits = try std.fmt.bufPrint(&buf, "{d}", .{n});
            // setn1 uses a 24-character buffer, including any minus sign.
            const limit: usize = if (value < 0) 23 else 24;
            const pad = @min(limit, r.format -| digits.len);
            try out.splatByteAll('0', pad);
            try out.writeAll(digits[0..@min(digits.len, limit - pad)]);
        },
    }
}

test "register conversions and format queries" {
    var r = Register{};
    var buf: [96]u8 = undefined;
    var out = Writer.fixed(&buf);
    for ([_][]const u8{ "001", "I", "i", "a", "A" }, [_]i64{ -8, 9999, 4000, 27, 703 }) |fmt, value| {
        r.setFormat(fmt);
        try r.writeFormat(&out);
        try out.writeByte('=');
        try r.write(&out, value);
        try out.writeByte(' ');
    }
    try std.testing.expectEqualStrings("000=-008 I=MZCMXCIX i=mw a=aa A=AAA ", out.buffered());
}
