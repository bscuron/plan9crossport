const std = @import("std");
const Writer = std.Io.Writer;
const fprint = @import("format.zig").fprint;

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

fn usage(io: std.Io, name: []const u8) u8 {
    _ = fprint(io, .stderr(), "usage: %s [-8] [-xod | -b8] [-ncst] [--] [text]\n", &.{.{ .str = name }}) catch {};
    return 1;
}

// ascii.c narrows strtoul to int before checking the base. Overflow
// returns ULONG_MAX for either sign. Use the Unix unsigned long width
// for the target architecture, including the 64-bit Windows port.
fn parseBase(comptime Word: type, arg: []const u8) ?u8 {
    const s = std.mem.trimStart(u8, arg, " \t\r\n\x0b\x0c");
    const negative = std.mem.startsWith(u8, s, "-");
    const magnitude = if (negative) s[1..] else s;
    if (negative and (magnitude.len == 0 or !std.ascii.isDigit(magnitude[0]))) return null;
    const value = @import("strtol.zig").number(magnitude, false).value;
    if (value >= std.math.maxInt(Word)) return null; // ±ULONG_MAX narrows to ±1.
    const base: u32 = @truncate(if (negative) -%value else value);
    return if (base >= 2 and base <= 36) @intCast(base) else null;
}

pub fn command(io: std.Io, name: []const u8, argv: []const [:0]const u8) !u8 {
    @import("byteio.zig").restorePipe(io);
    @import("streams.zig").restoreSigio(io);
    // ascii uses a Biobuf even when a later argument fails validation.
    var buf: [@import("bio.zig").buffer_size]u8 = undefined;
    var output = @import("text.zig").RuneOutput.init(io, &buf);
    const status = try run(io, name, argv, &output.out);
    try output.out.flush();
    return status;
}

fn run(io: std.Io, name: []const u8, argv: []const [:0]const u8, out: *Writer) !u8 {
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
                    if (args.len == 0) return usage(io, name);
                    const arg = args[0];
                    args = args[1..];
                    break :blk arg;
                };
                base = parseBase(usize, value) orelse return usage(io, name);
                break;
            },
            'n' => text = false,
            'c', 't' => {
                text = true;
                if (c == 't') strip = true;
            },
            else => return usage(io, name),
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
                    _ = fprint(io, .stderr(), "%s: bad input char %s\n", &.{ .{ .str = name }, .{ .str = &.{c} } }) catch {};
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
        try std.testing.expectEqual(0, try run(std.testing.io, "ascii", case[0], &out));
        try std.testing.expectEqualStrings(case[1], out.buffered());
    }
}

test "ascii -b limits the unsigned magnitude before narrowing" {
    const t = std.testing;
    for ([_][]const u8{ "4294967312", "0x100000010", " -8589934576" }) |arg| {
        try t.expectEqual(null, parseBase(u32, arg));
        try t.expectEqual(16, parseBase(u64, arg).?);
    }
    for ([_][]const u8{ "020", " -4294967280", "+16tail" }) |arg| {
        try t.expectEqual(16, parseBase(u32, arg).?);
        try t.expectEqual(16, parseBase(u64, arg).?);
    }
    for ([_][]const u8{ "-+4294967280", "- 4294967280", "-18446744073709551632", "18446744073709551632" }) |arg| {
        try t.expectEqual(null, parseBase(u32, arg));
        try t.expectEqual(null, parseBase(u64, arg));
    }
}
