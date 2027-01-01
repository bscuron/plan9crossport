const std = @import("std");
const Writer = std.Io.Writer;
const Str = []const u8;

fn field(s: Str, i: *usize, comptime T: type) !usize {
    const start = i.*;
    while (i.* < s.len and std.ascii.isDigit(s[i.*])) i.* += 1;
    if (start == i.*) return 0;
    return try std.fmt.parseInt(T, s[start..i.*], 10);
}

pub const Format = struct {
    /// C printf rounds the exact binary value. Plan 9 fmt rounds the
    /// decimal representation, so the two can disagree at a tie.
    printf: bool = false,
    before: Str = "",
    after: Str = "",
    verb: u8 = 'g',
    sign: ?u8 = null,
    left: bool = false,
    zero: bool = false,
    alternate: bool = false,
    width: usize = 0,
    precision: usize = 6,

    pub fn parse(s: Str) !Format {
        return parseFlags(s, .standard);
    }

    pub fn parsePlan9(s: Str) !Format {
        return parseFlags(s, .plan9);
    }

    /// awk writes to a dynamic buffer and supports C length modifiers.
    pub fn parseAwk(s: Str) !Format {
        return parseFlags(s, .awk);
    }

    fn parseFlags(s: Str, comptime mode: enum { standard, plan9, awk }) !Format {
        const plan9 = mode == .plan9;
        var fmt: Format = .{};
        var i: usize = 0;
        while (i < s.len) : (i += 1) {
            if (s[i] != '%') continue;
            if (i + 1 < s.len and s[i + 1] == '%') {
                i += 1;
                continue;
            }
            fmt.before = s[0..i];
            i += 1;
            // lib9 permits flags between and after the width and
            // precision fields. Keep the stricter printf grammar for awk.
            var width = false;
            var precision = false;
            while (i < s.len) : (i += 1) {
                const c = s[i];
                if (c == '.') {
                    if (!plan9 and precision) return error.InvalidFormat;
                    width = true;
                    if (!precision) fmt.precision = 0;
                    precision = true;
                } else if (std.ascii.isDigit(c) and (width or c != '0')) {
                    const value = try field(s, &i, if (mode == .standard) u16 else u31);
                    if (plan9 and !width and value > std.math.maxInt(u16)) return error.InvalidFormat;
                    i -= 1;
                    if (width) {
                        precision = true;
                        fmt.precision = value;
                    } else {
                        width = true;
                        fmt.width = value;
                    }
                } else {
                    if (!plan9 and width) break;
                    switch (c) {
                        '+' => fmt.sign = '+',
                        ' ' => if (fmt.sign == null) {
                            fmt.sign = ' ';
                        },
                        '-' => fmt.left = true,
                        '0' => fmt.zero = true,
                        '#' => fmt.alternate = true,
                        // These integer flags do not affect floating output.
                        ',', '\'', 'h', 'u' => if (!plan9) break,
                        else => break,
                    }
                }
            }
            if (mode == .standard and fmt.precision > 200) return error.InvalidFormat;
            if (mode == .awk and i < s.len and s[i] == 'l') i += 1;
            if (i >= s.len or std.mem.findScalar(u8, if (mode == .awk) "efgEFG" else "efgEG", s[i]) == null) return error.InvalidFormat;
            fmt.verb = s[i];
            // seq has a 256-byte line buffer. %g removes trailing zeros
            // unless # is set, so a large precision can still fit.
            if (plan9 and fmt.precision > 252 and
                (std.ascii.toLower(fmt.verb) != 'g' or (fmt.alternate and fmt.precision > 253))) return error.InvalidFormat;
            fmt.after = s[i + 1 ..];
            var tail = fmt.after;
            while (std.mem.findScalar(u8, tail, '%')) |j| {
                if (j + 1 >= tail.len or tail[j + 1] != '%') return error.InvalidFormat;
                tail = tail[j + 2 ..];
            }
            return fmt;
        }
        return .{ .before = s, .verb = 0 };
    }

    pub fn render(fmt: Format, buf: *[600]u8, v: f64) !Str {
        if (!std.math.isFinite(v)) return if (std.math.isNan(v)) "NaN" else if (v > 0) "+Inf" else "-Inf";
        // At high precision the original fmt may choose a different final
        // digit from Zig's shortest representation of the same double.
        if (fmt.precision > 252) return error.InvalidFormat;
        const careful = (v != 0 and @abs(v) < std.math.floatMin(f64)) or fmt.precision >= 15 or (fmt.verb == 'f' and @abs(v) >= @import("charstod.zig").powers[14 -| fmt.precision]);
        if (fmt.printf or careful) {
            const decimal = @import("awkfloat.zig");
            const digits = if (fmt.printf) try decimal.render(fmt, buf, @abs(v)) else try decimal.renderPlan9(fmt, buf, @abs(v));
            if (!std.math.signbit(v)) return digits;
            std.mem.copyBackwards(u8, buf[1 .. digits.len + 1], digits);
            buf[0] = '-';
            return buf[0 .. digits.len + 1];
        }
        const general = std.ascii.toLower(fmt.verb) == 'g';
        var p = fmt.precision;
        if (fmt.verb != 'f') {
            if (general) p -|= 1;
            const sci = try std.fmt.float.render(buf, v, .{ .precision = p });
            const i = std.mem.findScalar(u8, sci, 'e').?;
            const exp = try std.fmt.parseInt(i32, sci[i + 1 ..], 10);
            if (!general or exp < -4 or exp > p) {
                const m = fmt.trim(sci[0..i]);
                var w = Writer.fixed(buf[m.len..]);
                if (fmt.alternate and p == 0) try w.writeByte('.');
                try w.print("{c}{c}{d:0>2}", .{ if (std.ascii.isUpper(fmt.verb)) @as(u8, 'E') else 'e', if (exp < 0) @as(u8, '-') else '+', @abs(exp) });
                return buf[0 .. m.len + w.buffered().len];
            }
            p = @intCast(@as(i32, @intCast(p)) - exp);
        }
        const dec = try std.fmt.float.render(buf, v, .{ .mode = .decimal, .precision = p });
        if (fmt.alternate and p == 0) {
            buf[dec.len] = '.';
            return buf[0 .. dec.len + 1];
        }
        return fmt.trim(dec);
    }

    fn trim(fmt: Format, s: Str) Str {
        if (fmt.alternate or std.ascii.toLower(fmt.verb) != 'g' or std.mem.findScalar(u8, s, '.') == null) return s;
        return std.mem.trimEnd(u8, std.mem.trimEnd(u8, s, "0"), ".");
    }

    pub fn literal(out: *Writer, s: Str) !void {
        var it = std.mem.splitSequence(u8, s, "%%");
        try out.writeAll(it.first());
        while (it.next()) |piece| {
            try out.writeByte('%');
            try out.writeAll(piece);
        }
    }

    /// Write a numeric field without allocating space for the requested
    /// precision. xdtoa produces at most 17 digits starting at exponent
    /// -308 or above, so no fractional digit past position 324 is nonzero.
    pub fn writeNumber(fmt: Format, out: *Writer, v: f64, decimal: Str, leading: bool) !void {
        if (fmt.precision > std.math.maxInt(c_int)) return error.InvalidFormat;
        var buf: [640]u8 = undefined;
        const finite = std.math.isFinite(v);
        var zeros: usize = 0;
        const text = if (!finite or fmt.precision <= 252 or fmt.printf)
            try fmt.render(buf[0..600], if (finite) @abs(v) else v)
        else blk: {
            var limited = fmt;
            limited.precision = @min(fmt.precision, 324);
            if (fmt.alternate or std.ascii.toLower(fmt.verb) != 'g')
                zeros = fmt.precision - limited.precision;
            break :blk try @import("awkfloat.zig").renderPlan9(limited, &buf, @abs(v));
        };
        // xdtoa checks f < 0. Negative zero follows positive sign flags.
        // Inf and NaN already include any sign and ignore the zero flag.
        const special = !finite and !(fmt.printf and std.math.isNan(v));
        const sign: ?u8 = if (special) null else if (v < 0) '-' else fmt.sign;
        const zero = fmt.zero and !special;
        const split = if (zeros == 0) text.len else std.mem.findAny(u8, text, "eE") orelse text.len;
        const body = text[0..split];
        const dot = std.mem.cutScalar(u8, body, '.');
        const width = if (dot != null) text.len - 1 + @import("utf.zig").utflen(decimal) else text.len;
        const pad = fmt.width -| width -| zeros -| @as(usize, @intFromBool(sign != null));
        if (!fmt.left and !zero) try out.splatByteAll(if (leading) '0' else ' ', pad);
        if (sign) |c| try out.writeByte(if (leading and c == ' ') '0' else c);
        if (!fmt.left and zero) try out.splatByteAll('0', pad);
        if (dot) |parts| {
            try out.writeAll(parts[0]);
            try out.writeAll(decimal);
            try out.writeAll(parts[1]);
        } else try out.writeAll(body);
        if (zeros != 0) {
            try out.splatByteAll('0', zeros);
            try out.writeAll(text[split..]);
        }
        if (fmt.left) try out.splatByteAll(' ', pad);
    }

    pub fn print(fmt: Format, out: *Writer, v: f64, constant: bool) !void {
        // seq -w changes every leading space of the completed line, even
        // those supplied by a literal prefix or the space sign flag.
        const prefix = if (constant) std.mem.trimStart(u8, fmt.before, " ") else fmt.before;
        try out.splatByteAll('0', fmt.before.len - prefix.len);
        try literal(out, prefix);
        const leading = constant and prefix.len == 0;
        if (fmt.verb != 0) {
            try fmt.writeNumber(out, v, ".", leading);
            try literal(out, fmt.after);
        }
        if (!std.mem.endsWith(u8, if (fmt.verb == 0) fmt.before else fmt.after, "\n")) try out.writeByte('\n');
    }
};

test "signed fixed decimals, binary rounding and negative zero" {
    var buf: [600]u8 = undefined;
    var fmt = try Format.parse("%.2f");
    try std.testing.expectEqualStrings("-0.13", try fmt.render(&buf, -0.125));
    try std.testing.expectEqualStrings("2.68", try fmt.render(&buf, 2.675));
    fmt.printf = true;
    try std.testing.expectEqualStrings("-0.12", try fmt.render(&buf, -0.125));
    try std.testing.expectEqualStrings("2.67", try fmt.render(&buf, 2.675));
    try std.testing.expectEqualStrings("-0.00", try fmt.render(&buf, -0.0));
}

test "Plan 9 flags can follow numeric fields without changing printf parsing" {
    for ([_]Str{ "%8.2+,f", "%'08hu.2f", "%8+2f" }) |text| {
        const fmt = try Format.parsePlan9(text);
        try std.testing.expectEqual(8, fmt.width);
        try std.testing.expectEqual(2, fmt.precision);
        try std.testing.expectError(error.InvalidFormat, Format.parse(text));
    }
}
