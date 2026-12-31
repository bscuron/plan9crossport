const std = @import("std");
const Writer = std.Io.Writer;
const Str = []const u8;
const Args = []const [:0]const u8;

fn usage() u8 {
    std.debug.print("usage: seq [-fformat] [-w] [first [incr]] last\n", .{});
    return 1;
}

const Format = @import("floatfmt.zig").Format;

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

const atof = @import("atof.zig").atof;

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
                format = Format.parsePlan9(s) catch return usage();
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
        .{ &.{ "0x1", "0x1.ap1extra" }, "1\n2\n3\n" },
        .{ &.{ "1_2", "  2e+tail" }, "1\n2\n" },
        .{ &.{ "-w", "-f", "  % 5g", "-1", "1" }, "00000-1\n0000000\n0000001\n" },
        .{ &.{ "-w", "-f", "  hi %5g", "1" }, "00hi     1\n" },
        .{ &.{ "-f", "%8.2+,f", "1234", "1234" }, "+1234.00\n" },
        .{ &.{ "-f", "%'08hu.2f", "1234", "1234" }, "01234.00\n" },
        .{ &.{ "-f", "%+ g", "-0", "1" }, "+0\n+1\n" },
        .{ &.{ "-f", "%.17g", "4.9e-324", "4.9e-324" }, "0.0000000000000014e-308\n" },
        .{ &.{ "-f", "%.6G", "1e-312", "1e-312" }, "0.0001E-308\n" },
        .{ &.{ "-f", "%.1g", "5e-309", "5e-309", "1.6e-308" }, "1e-308\n1e-308\n1e-308\n" },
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
