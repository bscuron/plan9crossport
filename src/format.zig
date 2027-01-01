// Plan 9 fmt conversions over a typed argument list.
const std = @import("std");
const utf = @import("utf.zig");
const quote = @import("quote.zig");
const floatfmt = @import("floatfmt.zig");
const Writer = std.Io.Writer;
const Str = []const u8;

pub const Arg = union(enum) {
    int: i64,
    uint: u64,
    float: f64,
    str: ?Str,
    runes: ?[]const u32,

    fn bits(a: Arg) !u64 {
        return switch (a) {
            .int => |i| @bitCast(i),
            .uint => |u| u,
            else => error.InvalidArgument,
        };
    }
};

fn next(args: *[]const Arg) !Arg {
    if (args.len == 0) return error.MissingArgument;
    defer args.* = args.*[1..];
    return args.*[0];
}

const Spec = struct {
    field: utf.StringFormat = .{},
    verb: u8 = 0,
    zero: bool = false,
    sharp: bool = false,
    unsigned: bool = false,
    comma: bool = false,
    apost: bool = false,
    sign: ?u8 = null,
    long: u2 = 0,
    short: u2 = 0,

    fn parse(fmt: *Str, args: *[]const Arg) !Spec {
        var spec: Spec = .{};
        var width = false;
        while (fmt.len > 0) {
            const ch = fmt.*[0];
            fmt.* = fmt.*[1..];
            switch (ch) {
                '-' => spec.field.left = true,
                '+' => spec.sign = '+',
                ' ' => if (spec.sign == null) {
                    spec.sign = ' ';
                },
                'u' => spec.unsigned = true,
                '#' => spec.sharp = true,
                ',' => spec.comma = true,
                '\'' => spec.apost = true,
                'h' => spec.short +|= 1,
                'l' => spec.long +|= 1,
                '.' => {
                    width = true;
                    spec.field.precision = 0;
                },
                '0'...'9', '*' => {
                    if (ch == '0' and !width) {
                        spec.zero = true;
                        continue;
                    }
                    var value: usize = 0;
                    if (ch == '*') {
                        const n: i32 = @bitCast(@as(u32, @truncate(try (try next(args)).bits())));
                        if (n < 0 and width) {
                            spec.field.precision = null;
                            continue;
                        }
                        if (n < 0) spec.field.left = true;
                        value = @abs(n);
                    } else {
                        value = ch - '0';
                        while (fmt.len > 0 and std.ascii.isDigit(fmt.*[0])) {
                            value = try std.math.mul(usize, value, 10);
                            value = try std.math.add(usize, value, fmt.*[0] - '0');
                            fmt.* = fmt.*[1..];
                        }
                    }
                    if (width) spec.field.precision = value else spec.field.width = value;
                    width = true;
                },
                else => {
                    spec.verb = ch;
                    return spec;
                },
            }
        }
        return error.InvalidFormat;
    }

    fn integer(s: Spec, w: *Writer, a: Arg) !void {
        const raw = try a.bits();
        const size: u7 = if (s.verb == 'p') @bitSizeOf(usize) else if (s.long >= 2) 64 else if (s.long == 1) @bitSizeOf(c_long) else if (s.short >= 2) 8 else if (s.short == 1) 16 else 32;
        const shift: u6 = @intCast(64 - size);
        const signed = @as(i64, @bitCast(raw << shift)) >> shift;
        const uns = s.unsigned or s.verb == 'p';
        var v = if (uns) (raw << shift) >> shift else @abs(signed);
        const sign: ?u8 = if (!uns and signed < 0) '-' else s.sign;
        const base: u8 = switch (s.verb) {
            'x', 'X', 'p' => 16,
            'o' => 8,
            'b' => 2,
            else => 10,
        };
        const digits = if (s.verb == 'X') "0123456789ABCDEF" else "0123456789abcdef";
        const hex = s.sharp and base == 16 and v != 0;
        const oct = s.sharp and base == 8;
        var buf: [140]u8 = undefined;
        var pos: usize = buf.len;
        var ndig: usize = 0;
        const group: usize = if (base == 10) 3 else 4;
        const sep: u8 = if (base == 16 or base == 2) ':' else ',';
        if (v == 0 and (s.field.precision != 0 or oct)) {
            pos -= 1;
            buf[pos] = '0';
            ndig = 1;
        }
        while (v != 0) : (v /= base) {
            if (s.comma and (buf.len - pos) % 4 == 3) {
                pos -= 1;
                buf[pos] = ',';
            }
            if (s.apost and ndig > 0 and ndig % group == 0) {
                pos -= 1;
                buf[pos] = sep;
            }
            pos -= 1;
            buf[pos] = digits[v % base];
            ndig += 1;
        }
        const zero = s.zero and !s.field.left and s.field.precision == null;
        const prefix: Str = if (hex) (if (s.verb == 'X') "0X" else "0x") else if (oct and buf[pos] != '0' and (s.field.precision orelse 0) <= buf.len - pos) "0" else "";
        const extra = prefix.len + @as(usize, @intFromBool(sign != null));
        const want = if (zero) s.field.width -| extra else s.field.precision orelse 0;
        while (buf.len - pos < want and pos > 4) {
            if (s.apost and ndig > 0 and ndig % group == 0) {
                pos -= 1;
                buf[pos] = sep;
            }
            pos -= 1;
            buf[pos] = '0';
            ndig += 1;
        }
        const pad = if (zero) 0 else s.field.width -| (extra + buf.len - pos);
        if (!s.field.left) try w.splatByteAll(' ', pad);
        if (sign) |c| try w.writeByte(c);
        try w.writeAll(prefix);
        try w.writeAll(buf[pos..]);
        if (s.field.left) try w.splatByteAll(' ', pad);
    }
};

pub fn fmtprint(out: *Writer, format: Str, values: []const Arg) !void {
    var args = values;
    var fmt = std.mem.sliceTo(format, 0);
    while (std.mem.cutScalar(u8, fmt, '%')) |parts| {
        try out.writeAll(parts[0]);
        fmt = parts[1];
        const s = try Spec.parse(&fmt, &args);
        const q = quote.Format{ .field = s.field, .sharp = s.sharp };
        switch (s.verb) {
            'd', 'x', 'X', 'b', 'o', 'p' => try s.integer(out, try next(&args)),
            's', 'q' => {
                const a = try next(&args);
                if (a != .str) return error.InvalidArgument;
                if (s.verb == 'q') try q.quotestrfmt(out, a.str) else try s.field.fmtstrcpy(out, a.str);
            },
            'S', 'Q' => {
                const a = try next(&args);
                if (a != .runes) return error.InvalidArgument;
                if (s.verb == 'Q') try q.quoterunestrfmt(out, a.runes) else try s.field.fmtrunestrcpy(out, a.runes);
            },
            'c', 'C', '%' => {
                const value: u32 = if (s.verb == '%') '%' else @truncate(try (try next(&args)).bits());
                const pad = s.field.width -| 1;
                if (!s.field.left) try out.splatByteAll(' ', pad);
                if (s.field.precision != 0) {
                    if (s.verb == 'C') {
                        var buf: [utf.UTFmax]u8 = undefined;
                        try out.writeAll(buf[0..utf.runetochar(&buf, value)]);
                    } else try out.writeByte(@truncate(value));
                }
                if (s.field.left) try out.splatByteAll(' ', pad);
            },
            'f', 'e', 'E', 'g', 'G' => {
                const a = try next(&args);
                if (a != .float) return error.InvalidArgument;
                const f = floatfmt.Format{ .verb = s.verb, .precision = s.field.precision orelse 6, .width = s.field.width, .alternate = s.sharp, .zero = s.zero, .sign = s.sign, .left = s.field.left };
                var buf: [600]u8 = undefined;
                const text = try f.render(&buf, a.float);
                const sign: ?u8 = if (text[0] == '-') '-' else if (std.math.isFinite(a.float)) f.sign else null;
                const body = if (text[0] == '-') text[1..] else text;
                const pad = f.width -| (body.len + @as(usize, @intFromBool(sign != null)));
                if (!f.left and !f.zero) try out.splatByteAll(' ', pad);
                if (sign) |ch| try out.writeByte(ch);
                if (!f.left and f.zero) try out.splatByteAll('0', pad);
                try out.writeAll(body);
                if (f.left) try out.splatByteAll(' ', pad);
            },
            else => try out.writeAll(&.{ '%', s.verb, '%' }),
        }
    }
    try out.writeAll(fmt);
}

test "lib9 mixed formatting" {
    var buf: [128]u8 = undefined;
    var w = Writer.fixed(&buf);
    try fmtprint(&w, "%#08ux %,d %C %q %.*s %%", &.{ .{ .uint = 255 }, .{ .int = -12345 }, .{ .int = 'λ' }, .{ .str = "a b" }, .{ .int = 1 }, .{ .str = "λx" } });
    try std.testing.expectEqualStrings("0x0000ff -12,345 λ 'a b' λ %", w.buffered());
}
