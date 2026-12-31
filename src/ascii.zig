const std = @import("std");
const Writer = std.Io.Writer;

const digits = "0123456789abcdefghijklmnopqrstuvwxyz";
const names = [_]*const [3]u8{
    "nul", "soh", "stx", "etx", "eot", "enq", "ack", "bel",
    "bs ", "ht ", "nl ", "vt ", "np ", "cr ", "so ", "si ",
    "dle", "dc1", "dc2", "dc3", "dc4", "nak", "syn", "etb",
    "can", "em ", "sub", "esc", "fs ", "gs ", "rs ", "us ",
    "sp ",
};

fn label(out: *Writer, n: u8) !void {
    switch (n) {
        0...32 => try out.writeAll(names[n]),
        127 => try out.writeAll("del"),
        128...160 => try out.print("x{x}", .{n}),
        else => try out.print(" {u} ", .{n}),
    }
}

// The reference widths describe a seven-bit table even in -8 mode.
fn number(out: *Writer, base: u8, byte: u8) !void {
    const width: usize = switch (base) {
        2 => 7,
        3 => 5,
        4, 5 => 4,
        6...11 => 3,
        else => 2,
    };
    var buf: [7]u8 = undefined;
    var n = byte;
    var i = width;
    while (i > 0) {
        i -= 1;
        buf[i] = digits[n % base];
        n /= base;
    }
    try out.writeAll(buf[0..width]);
}

fn usage(name: []const u8) u8 {
    std.debug.print("usage: {s} [-8] [-xod | -b8] [-ncst] [--] [text]\n", .{name});
    return 1;
}

pub fn run(name: []const u8, argv: []const [:0]const u8, out: *Writer) !u8 {
    var args = argv;
    var count: usize = 128;
    var base: u8 = 16;
    var text: ?bool = null;
    var strip = false;
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        const flag = args[0];
        args = args[1..];
        if (std.mem.eql(u8, flag, "--")) break;
        for (flag[1..], 2..) |c, i| switch (c) {
            '8' => count = 256,
            'x' => base = 16,
            'o' => base = 8,
            'd' => base = 10,
            'b' => {
                const value = if (i < flag.len) flag[i..] else blk: {
                    if (args.len == 0) return usage(name);
                    const arg = args[0];
                    args = args[1..];
                    break :blk arg;
                };
                // ascii.c assigns strtoul to an int before checking the base.
                const b: u32 = @truncate(@import("strtol.zig").number(value, false).value);
                if (b < 2 or b > 36) return usage(name);
                base = @intCast(b);
                break;
            },
            'n' => text = false,
            'c', 't' => {
                text = true;
                if (c == 't') strip = true;
            },
            else => return usage(name),
        };
    }
    if (args.len == 0) {
        for (0..count) |i| {
            try out.writeByte('|');
            try number(out, base, @intCast(i));
            try out.writeByte(' ');
            try label(out, @intCast(i));
            if (i % 8 == 7) try out.writeAll("|\n");
        }
    } else if (text orelse (std.mem.findNone(u8, args[0], digits[0..base]) == null)) {
        for (args) |arg| {
            var n: u8 = 0;
            for (arg) |c| {
                const digit = std.mem.findScalar(u8, digits[0..base], c) orelse {
                    // lib9 fmt drops an incomplete UTF-8 lead byte here.
                    const bad = if (c >= 0x80) "" else &[_]u8{c};
                    std.debug.print("{s}: bad input char {s}\n", .{ name, bad });
                    return 1;
                };
                n = n *% base +% @as(u8, @intCast(digit));
            }
            if (strip) {
                try out.writeByte(n);
            } else {
                try label(out, n);
                try out.writeByte('\n');
            }
        }
    } else {
        for (args) |arg| for (arg) |c| {
            try number(out, base, c);
            try out.writeByte('\n');
        };
    }
    try out.writeByte('\n');
    return 0;
}

test "ascii distinguishes byte values and labels" {
    const cases = [_]struct { []const [:0]const u8, []const u8 }{
        .{ &.{ "-dt", "65", "66", "255" }, "AB\xff\n" },
        .{ &.{ "0a", "41", "a0", "ff" }, "nl \n A \nxa0\n ÿ \n\n" },
        .{ &.{ "-b", "2", "A" }, "1000001\n\n" },
        .{ &.{ "-n", "é" }, "c3\na9\n\n" },
    };
    for (cases) |case| {
        var buf: [100]u8 = undefined;
        var out = Writer.fixed(&buf);
        try std.testing.expectEqual(0, try run("ascii", case[0], &out));
        try std.testing.expectEqualStrings(case[1], out.buffered());
    }
}
