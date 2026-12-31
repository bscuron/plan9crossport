const std = @import("std");
const Writer = std.Io.Writer;
const Str = []const u8;
const Args = []const [:0]const u8;

fn usage() u8 {
    std.debug.print("usage: seq [-fformat] [-w] [first [incr]] last\n", .{});
    return 1;
}

fn field(s: Str, i: *usize) !usize {
    const start = i.*;
    while (i.* < s.len and std.ascii.isDigit(s[i.*])) i.* += 1;
    if (start == i.*) return 0;
    return try std.fmt.parseInt(u16, s[start..i.*], 10);
}

const Format = struct {
    before: Str = "",
    after: Str = "",
    verb: u8 = 'g',
    sign: ?u8 = null,
    left: bool = false,
    zero: bool = false,
    alternate: bool = false,
    width: usize = 0,
    precision: usize = 6,

    fn parse(s: Str) !Format {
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
            while (i < s.len) : (i += 1) switch (s[i]) {
                '+', ' ' => fmt.sign = s[i],
                '-' => fmt.left = true,
                '0' => fmt.zero = true,
                '#' => fmt.alternate = true,
                else => break,
            };
            fmt.width = try field(s, &i);
            if (i < s.len and s[i] == '.') {
                i += 1;
                fmt.precision = try field(s, &i);
                if (fmt.precision > 200) return error.InvalidFormat;
            }
            if (i >= s.len or std.mem.findScalar(u8, "efgEG", s[i]) == null) return error.InvalidFormat;
            fmt.verb = s[i];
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

    fn render(fmt: Format, buf: *[600]u8, v: f64) !Str {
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

    fn literal(out: *Writer, s: Str) !void {
        var it = std.mem.splitSequence(u8, s, "%%");
        try out.writeAll(it.first());
        while (it.next()) |piece| {
            try out.writeByte('%');
            try out.writeAll(piece);
        }
    }

    fn print(fmt: Format, out: *Writer, v: f64, constant: bool) !void {
        try literal(out, fmt.before);
        if (fmt.verb != 0) {
            var buf: [600]u8 = undefined;
            const number = try fmt.render(&buf, @abs(v));
            const sign: ?u8 = if (std.math.signbit(v)) '-' else fmt.sign;
            const pad = fmt.width -| (number.len + @as(usize, @intFromBool(sign != null)));
            if (!fmt.left and !fmt.zero) try out.splatByteAll(if (constant and fmt.before.len == 0) '0' else ' ', pad);
            if (sign) |c| try out.writeByte(c);
            if (!fmt.left and fmt.zero) try out.splatByteAll('0', pad);
            try out.writeAll(number);
            if (fmt.left) try out.splatByteAll(' ', pad);
            try literal(out, fmt.after);
        }
        if (!std.mem.endsWith(u8, if (fmt.verb == 0) fmt.before else fmt.after, "\n")) try out.writeByte('\n');
    }
};

const Sequence = struct {
    value: f64,
    step: f64,
    last: f64,

    fn next(seq: *Sequence) ?f64 {
        const v = seq.value;
        if (if (seq.step > 0) v > seq.last else v < seq.last) return null;
        seq.value += seq.step;
        if (seq.value == v) seq.value = std.math.copysign(std.math.inf(f64), seq.step);
        return v;
    }

    fn survey(self: Sequence) !Format {
        var seq = self;
        var width: usize = 0;
        var p: usize = 0;
        // Upstream only surveys ascending ranges.
        if (seq.step > 0) while (seq.next()) |v| {
            var buf: [600]u8 = undefined;
            const s = try (Format{}).render(&buf, v);
            if (std.mem.findScalar(u8, s, 'e') != null) return .{};
            const point = std.mem.findScalar(u8, s, '.') orelse s.len;
            width = @max(width, point);
            p = @max(p, s.len -| (point + 1));
        };
        return .{ .verb = 'f', .precision = p, .width = width + if (p > 0) p + 1 else 0 };
    }
};

fn atof(s: Str) f64 {
    return std.fmt.parseFloat(f64, std.mem.trim(u8, s, " \r\n\t")) catch 0;
}

pub fn run(argv: Args, out: *Writer) !u8 {
    var args = argv;
    var constant = false;
    var format: ?Format = null;
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        const flag = args[0];
        if (flag[1] != 'w' and flag[1] != 'f' and !std.mem.eql(u8, flag, "--")) break;
        args = args[1..];
        if (std.mem.eql(u8, flag, "--")) break;
        for (flag[1..], 2..) |c, i| switch (c) {
            'w' => constant = true,
            'f' => {
                const s = if (i < flag.len) flag[i..] else blk: {
                    if (args.len == 0) return usage();
                    const arg = args[0];
                    args = args[1..];
                    break :blk arg;
                };
                format = Format.parse(s) catch return usage();
                break;
            },
            else => return usage(),
        };
    }
    if (args.len == 0 or args.len > 3) return usage();
    var seq: Sequence = .{ .value = if (args.len > 1) atof(args[0]) else 1, .step = if (args.len > 2) atof(args[1]) else 1, .last = atof(args[args.len - 1]) };
    if (!std.math.isFinite(seq.value) or !std.math.isFinite(seq.step) or !std.math.isFinite(seq.last)) return usage();
    if (seq.step == 0) {
        std.debug.print("seq: zero increment\n", .{});
        return 1;
    }
    const fmt: Format = format orelse if (constant) try seq.survey() else .{};
    while (seq.next()) |v| try fmt.print(out, v, constant);
    return 0;
}

test "seq ranges and formats" {
    const cases = [_]struct { Args, Str }{
        .{ &.{"3"}, "1\n2\n3\n" },
        .{ &.{ "-w", "0", ".05", ".1" }, "0.00\n0.05\n0.10\n" },
        .{ &.{ "3", "-2", "-1" }, "3\n1\n-1\n" },
        .{ &.{ "-f", "%.2e%%", "1" }, "1.00e+00%\n" },
        .{ &.{ "999999", "1000000" }, "999999\n1e+06\n" },
    };
    for (cases) |case| {
        var buf: [100]u8 = undefined;
        var out = Writer.fixed(&buf);
        try std.testing.expectEqual(0, try run(case[0], &out));
        try std.testing.expectEqualStrings(case[1], out.buffered());
    }
}
