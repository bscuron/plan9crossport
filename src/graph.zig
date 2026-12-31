const std = @import("std");
const Io = std.Io;
const Writer = Io.Writer;
const Str = []const u8;
const Args = []const [:0]const u8;
const Format = @import("floatfmt.zig").Format;
const modes = [_]Str{ "disconnected", "solid", "dotted", "dotdashed", "shortdashed", "longdashed" };
const colors = [_]Str{ "blue", "cyan", "green", "kblack", "magenta", "red", "white", "yellow" };

fn quantize(value: f32, step: f32, upper: bool) f32 {
    const ratio = value / @abs(step);
    return (if (upper) @ceil(ratio) else @floor(ratio)) * @abs(step);
}

fn integer(x: f64) !i32 {
    if (!std.math.isFinite(x) or @abs(x) > 2147483000) return error.BadArgument;
    return @intFromFloat(x);
}

const Axis = struct {
    low: f32 = 1e37,
    high: f32 = -1e37,
    step: f32 = 0,
    low_given: bool = false,
    high_given: bool = false,
    step_given: bool = false,
    log: bool = false,
    size: f32 = 1,
    offset: f32 = 0,
    mult: f32 = 1,
    scale: f32 = 0,
    shift: f32 = 0,
    bottom: i32 = 0,
    top: i32 = 0,

    fn options(axis: *Axis, args: *Args) void {
        if (args.len != 0 and std.mem.startsWith(u8, args.*[0], "l")) {
            axis.log = true;
            args.* = args.*[1..];
        }
        axis.low = argNumber(args) orelse return;
        axis.low_given = true;
        axis.high = argNumber(args) orelse return;
        axis.high_given = true;
        axis.step = argNumber(args) orelse return;
        axis.step_given = true;
    }

    fn include(axis: *Axis, value: f32) void {
        if (!axis.low_given) axis.low = @min(axis.low, value);
        if (!axis.high_given) axis.high = @max(axis.high, value);
    }

    fn equalize(axis: *Axis, other: Axis) void {
        if (axis.low_given or (other.high_given and other.low > other.high)) return;
        if (axis.low > other.low) {
            axis.low = other.low;
            axis.low_given = other.low_given;
        }
        if (axis.high < other.high) {
            axis.high = other.high;
            axis.high_given = other.high_given;
        }
    }

    fn logarithmic(axis: *Axis) !bool {
        while (axis.low * axis.mult < 1) axis.mult *= 10;
        axis.low *= axis.mult;
        axis.high *= axis.mult;
        if (!std.math.isFinite(axis.high)) return error.BadArgument;
        const low = axis.low;
        const high = axis.high;
        axis.step = 1;
        while (10 * axis.step <= low) axis.step *= 10;
        if (!axis.low_given) {
            axis.low = axis.step;
            if (high / low < 100) {
                if (low >= 5 * axis.low) axis.low *= 5 else if (low >= 2 * axis.low) axis.low *= 2;
            }
        }
        if (!axis.high_given) {
            axis.high = 1;
            while (axis.high < high) axis.high *= 10;
            if (high / low < 100) {
                if (high * 5 <= axis.high) axis.high /= 5 else if (high * 2 <= axis.high) axis.high /= 2;
            }
        }
        var iterator = axis.marks();
        if (try iterator.next() != null and try iterator.next() != null) return true;
        axis.low_given = true;
        axis.high_given = true;
        axis.step_given = true;
        return false;
    }

    fn limits(axis: *Axis) !void {
        if (!std.math.isFinite(axis.low) or !std.math.isFinite(axis.high)) return error.BadArgument;
        if (axis.step_given) {
            if ((axis.high - axis.low) * axis.step <= 0) return error.BadArgument;
            return;
        }
        const reversed = axis.low > axis.high;
        if (reversed) {
            std.mem.swap(f32, &axis.low, &axis.high);
            std.mem.swap(bool, &axis.low_given, &axis.high_given);
        } else if (axis.low == axis.high) {
            if (axis.high > 0) {
                axis.high *= 2;
                axis.low = 0;
            } else if (axis.low < 0) {
                axis.low *= 2;
                axis.high = 0;
            } else {
                axis.low = -1;
                axis.high = 1;
            }
        }
        if (axis.log and axis.low > 0 and try axis.logarithmic()) return;
        while (true) {
            var delta = axis.high - axis.low;
            if (!std.math.isFinite(delta) or delta <= 0) return error.BadArgument;
            var mult: f32 = 1;
            while (delta * mult < 10) mult *= 10;
            delta *= mult;
            if (!std.math.isFinite(delta)) return error.BadArgument;
            var step: f32 = 1;
            while (10 * step < delta) step *= 10;
            if (step >= delta / 2) step /= 2 else if (step < delta / 5) step *= 2;
            const lo = if (axis.low_given) axis.low * mult else quantize(axis.low * mult, step, false);
            const hi = if (axis.high_given) axis.high * mult else quantize(axis.high * mult, step, true);
            if (!axis.low_given and lo <= step and lo > 0) {
                axis.low = 0;
                continue;
            }
            if (!axis.high_given and hi >= -step and hi < 0) {
                axis.high = 0;
                continue;
            }
            axis.low = if (reversed) hi else lo;
            axis.high = if (reversed) lo else hi;
            axis.mult *= mult;
            axis.step = if (reversed) -step else step;
            return;
        }
    }

    fn transform(axis: Axis, value: f32) f64 {
        return if (axis.log) @log10(@as(f64, value)) else value;
    }

    fn prepare(axis: *Axis) !void {
        try axis.limits();
        if (axis.log and (axis.low <= 0 or axis.high <= 0)) return error.BadArgument;
        const edge: f32 = 3800;
        axis.scale = @floatCast(@as(f64, axis.size * edge) / (axis.transform(axis.high) - axis.transform(axis.low)));
        axis.bottom = try integer(200 + edge * axis.offset);
        axis.top = try integer(@as(f32, @floatFromInt(axis.bottom)) + edge * axis.size);
        axis.shift = @floatCast(@as(f64, @floatFromInt(axis.bottom)) - axis.transform(axis.low) * axis.scale + 0.5);
    }

    fn pixel(axis: Axis, value: f32) !i32 {
        return integer(axis.transform(value) * axis.scale + axis.shift);
    }

    fn coordinate(axis: Axis, value: f32) ?i32 {
        const x = axis.pixel(value * axis.mult) catch return null;
        return if (x >= axis.bottom and x <= axis.top) x else null;
    }

    const Marks = struct {
        axis: Axis,
        x: f32,
        end: f32,
        factor: usize = 0,

        fn next(it: *Marks) !?f32 {
            const axis = it.axis;
            if (axis.log and !axis.step_given) {
                const factors = [_]f32{ 1, 2, 5 };
                while (it.x < it.end) {
                    const value = it.x * factors[it.factor];
                    it.factor += 1;
                    if (it.factor == factors.len or axis.high / axis.low > 100) {
                        it.factor = 0;
                        it.x *= 10;
                    }
                    if (value > 1.001 * @as(f64, axis.low) and value < 0.999 * @as(f64, axis.high)) return value;
                }
                return null;
            }
            if (it.x > it.end) return null;
            const value = it.x;
            it.x += @abs(axis.step);
            // A step smaller than the representable spacing would loop forever.
            if (!(it.x > value)) return error.BadArgument;
            return value;
        }
    };

    fn marks(axis: Axis) Marks {
        if (axis.log and !axis.step_given) return .{ .axis = axis, .x = axis.step, .end = axis.high };
        const q = @abs(axis.step);
        return .{
            .axis = axis,
            .x = quantize(@min(axis.low, axis.high) + q / 6, q, true),
            .end = quantize(@max(axis.low, axis.high) - q / 6, q, false) + q / 2,
        };
    }

    fn grid(axis: Axis, other: Axis, horizontal: bool, style: u8, out: *Writer) !void {
        var iterator = axis.marks();
        while (try iterator.next()) |value| {
            const pos = try axis.pixel(value);
            for (0..if (style == 1) @as(usize, 2) else 1) |i| {
                const from = if (i == 0) other.bottom else other.top - 50;
                const to = if (style == 2 or i == 1) other.top else other.bottom + 50;
                if (horizontal) try out.print("li {d} {d} {d} {d}\n", .{ pos, from, pos, to }) else try out.print("li {d} {d} {d} {d}\n", .{ from, pos, to, pos });
            }
        }
    }

    fn caption(axis: Axis, letter: u8, out: *Writer) !void {
        const direction: Str = if (axis.low < axis.high) "<=" else ">=";
        var buf: [600]u8 = undefined;
        try out.print(" {s} {s} {c}{s} {s} ", .{ try (Format{ .printf = true }).render(&buf, axis.low / axis.mult), direction, letter, if (axis.log) " (log)" else "", direction });
        try out.writeAll(try (Format{ .printf = true }).render(&buf, axis.high / axis.mult));
    }
};

fn argNumber(args: *Args) ?f32 {
    if (args.len == 0) return null;
    const arg = std.mem.trimStart(u8, args.*[0], "+");
    if (arg.len == 0) return null;
    if (!std.ascii.isDigit(arg[0]) and arg[0] != '.' and !(arg[0] == '-' and (arg.len == 1 or arg[1] < 'A'))) return null;
    const value: f32 = @floatCast(@import("atof.zig").atof(arg));
    if (!std.math.isFinite(value)) return null;
    args.* = args.*[1..];
    return value;
}

const Point = struct { x: f32, y: f32, label: ?Str };
const Plot = struct {
    x: Axis = .{},
    y: Axis = .{},
    title: Str = "",
    mode: i32 = 1,
    overlay: usize = 1,
    dx: ?f32 = null,
    start: ?f32 = null,
    erase: bool = true,
    style: u8 = 2,
    symbol: ?Str = null,
    transpose: bool = false,
    equal: bool = false,
    disconnect: bool = false,
    first: u8 = 'k',
    palette: [256]u8 = @splat('k'),

    fn options(p: *Plot, argv: Args) !void {
        var args = argv;
        while (args.len != 0) {
            const option = std.mem.trimStart(u8, args[0], "-");
            args = args[1..];
            if (option.len == 0) return error.BadArgument;
            switch (option[0]) {
                'l', 'c', 'p' => |c| {
                    if (args.len == 0) continue;
                    const arg = args[0];
                    // An absent palette leaves the next option untouched.
                    if (c == 'p' and std.mem.findNone(u8, arg, "bcgkmrwy") != null) continue;
                    args = args[1..];
                    if (c == 'l') p.title = arg else if (c == 'c') p.symbol = arg else {
                        p.first = if (arg.len == 0) 0 else arg[0];
                        p.palette[0] = 0;
                        for (arg, 0..) |color, i| p.palette[color] = arg[(i + 1) % arg.len];
                    }
                },
                'd', 'm' => {
                    const m = argNumber(&args) orelse 0;
                    p.mode = if (m >= 6) 1 else if (m < -1) 0 else @intFromFloat(m);
                },
                'o' => {
                    const n = argNumber(&args) orelse continue;
                    if (n >= 2147483648) return error.BadArgument;
                    if (n >= 1) p.overlay = @intFromFloat(n);
                },
                'a' => {
                    p.dx = argNumber(&args) orelse 1;
                    p.start = argNumber(&args);
                },
                's' => p.erase = false,
                'g' => {
                    const style = argNumber(&args) orelse if (option.len > 1 and std.ascii.isDigit(option[1])) @as(f32, @floatFromInt(option[1] - '0')) else 0;
                    p.style = if (style >= 0 and style <= 2) @intFromFloat(style) else 0;
                },
                't' => p.transpose = true,
                'e' => p.equal = true,
                'b' => p.disconnect = true,
                'x' => p.x.options(&args),
                'y' => p.y.options(&args),
                'h' => p.y.size = argNumber(&args) orelse return error.BadArgument,
                'w' => p.x.size = argNumber(&args) orelse return error.BadArgument,
                'r' => p.x.offset = argNumber(&args) orelse return error.BadArgument,
                'u' => p.y.offset = argNumber(&args) orelse return error.BadArgument,
                else => return error.BadArgument,
            }
        }
    }

    fn read(p: *Plot, gpa: std.mem.Allocator, data: Str, points: *std.ArrayList(Point)) !void {
        const start = p.start orelse if (p.x.low_given) p.x.low else if (p.x.log) @as(f32, 1) else 0;
        var input = Input{ .text = data };
        rows: while (true) {
            const n = points.items.len;
            const x = if (p.dx) |dx| @as(f32, @floatFromInt(n)) * dx / @as(f32, @floatFromInt(p.overlay)) + start else input.number() orelse break;
            for (0..p.overlay) |_| {
                const y = input.number() orelse {
                    points.shrinkRetainingCapacity(n);
                    break :rows;
                };
                try points.append(gpa, .{ .x = x, .y = y, .label = input.label() });
            }
        }
        if (p.transpose) std.mem.swap(Axis, &p.x, &p.y);
        for (points.items) |*point| {
            if (p.transpose) std.mem.swap(f32, &point.x, &point.y);
            p.x.include(point.x);
            p.y.include(point.y);
        }
        if (points.items.len == 0) {
            p.x.include(0);
            p.y.include(0);
        }
        if (p.equal) {
            p.x.equalize(p.y);
            p.y.equalize(p.x);
        }
        try p.x.prepare();
        try p.y.prepare();
    }

    fn axes(p: *const Plot, out: *Writer) !void {
        const x = p.x;
        const y = p.y;
        if (p.style != 0) {
            try out.print("li {d} {d} {d} {d}\nv {d} {d}\nv {d} {d}\nv {d} {d}\n", .{ x.bottom, y.bottom, x.top, y.bottom, x.top, y.top, x.bottom, y.top, x.bottom, y.bottom });
            try x.grid(y, true, p.style, out);
            try y.grid(x, false, p.style, out);
        }
        try out.print("m {d} {d}\nt \"   {s}", .{ x.bottom, y.bottom - 60, p.title });
        if (p.erase and p.style != 0) {
            try x.caption('x', out);
            try out.writeByte(',');
            try y.caption('y', out);
        }
        try out.writeAll("\"\n");
    }

    fn curves(p: *const Plot, points: []const Point, out: *Writer) !void {
        var color = p.first;
        for (0..p.overlay) |curve| {
            const mode: usize = if (p.mode == -1) curve % (modes.len - 1) + 1 else @intCast(p.mode);
            if (mode != 0) try out.print("pe {s}\n", .{modes[mode]});
            defer color = p.palette[color];
            if (color == 0) try out.writeAll("co (null)\n");
            for (colors) |name| if (name[0] == color) try out.print("co {s}\n", .{name});
            var connect = false;
            var i = curve;
            while (i < points.len) : (i += p.overlay) {
                const point = points[i];
                const x = p.x.coordinate(point.x) orelse {
                    connect = false;
                    continue;
                };
                const y = p.y.coordinate(point.y) orelse {
                    connect = false;
                    continue;
                };
                if (mode != 0) {
                    try out.print("{s} {d} {d}\n", .{ if (connect) "v" else "m", x, y });
                    connect = true;
                }
                if (point.label orelse p.symbol) |label| {
                    const quote: Str = if (std.mem.startsWith(u8, label, " ")) "\"" else "";
                    try out.print("m {d} {d}\nt {s}{s}{s}\nm {d} {d}\n", .{ x, y, quote, label, quote, x, y });
                    if (point.label != null and p.disconnect) connect = false;
                } else if (mode == 0) try out.print("poi {d} {d}\n", .{ x, y });
            }
        }
        try out.writeAll("pe solid\ncl\n");
    }
};

const Input = struct {
    text: Str,
    fn space(in: *Input) void {
        in.text = std.mem.trimStart(u8, in.text, " \t\r\n\x0b\x0c");
    }
    fn number(in: *Input) ?f32 {
        in.space();
        const number_text = @import("atof.zig").prefix(in.text, false);
        const value = std.fmt.parseFloat(f32, number_text) catch return null;
        // scanf consumes a decimal that overflows float. A fixed axis
        // clips this point and starts a fresh segment at the next pair.
        in.text = in.text[number_text.len..];
        return value;
    }
    fn label(in: *Input) ?Str {
        in.space();
        if (in.text.len == 0) return null;
        switch (in.text[0]) {
            '0'...'9', '+', '-', '.' => return null,
            '"' => {
                const s = in.text[1..];
                const i = std.mem.findAny(u8, s, "\"\n") orelse s.len;
                in.text = std.mem.trimStart(u8, s[i..], "\"");
                if (s.len == 0) return null;
                if (i == 0) return "\"";
                const label_text = std.mem.sliceTo(s[0..i], 0);
                return if (label_text.len == 0) null else label_text;
            },
            else => {
                const s = in.text;
                const i = std.mem.findAny(u8, s, " \t\r\n\x0b\x0c") orelse s.len;
                in.text = s[i..];
                const label_text = std.mem.sliceTo(s[0..i], 0);
                return if (label_text.len == 0) null else label_text;
            },
        }
    }
};

fn draw(gpa: std.mem.Allocator, args: Args, in: *Io.Reader, out: *Writer) !void {
    var plot: Plot = .{};
    try out.writeAll("o\nra 0 0 4096 4096\n");
    try plot.options(args);
    if (plot.erase) try out.writeAll("e\n");
    const data = try in.allocRemaining(gpa, .unlimited);
    defer gpa.free(data);
    var points: std.ArrayList(Point) = .empty;
    defer points.deinit(gpa);
    try plot.read(gpa, data, &points);
    try plot.axes(out);
    try plot.curves(points.items, out);
}

pub fn run(io: Io, gpa: std.mem.Allocator, args: Args, out: *Writer) !u8 {
    var buf: [8192]u8 = undefined;
    var input = Io.File.stdin().readerStreaming(io, &buf);
    draw(gpa, args, &input.interface, out) catch |err| switch (err) {
        error.BadArgument => {
            std.debug.print("graph: error in arguments\n", .{});
            try out.writeAll("cl\n");
            return 1;
        },
        else => return err,
    };
    return 0;
}

test "graph scales input and emits a connected curve" {
    var input = Io.Reader.fixed("0 0\n1 1\n2 4\n");
    var buf: [512]u8 = undefined;
    var out = Writer.fixed(&buf);
    try draw(std.testing.allocator, &.{ "-g", "0" }, &input, &out);
    try std.testing.expectEqualStrings("o\nra 0 0 4096 4096\ne\nm 200 140\nt \"   \"\npe solid\nco kblack\nm 200 200\nv 2100 1150\nv 4000 4000\npe solid\ncl\n", out.buffered());
}

test "graph streams dense marks and rejects an unrepresentable increment" {
    var it = (Axis{ .low = 0, .high = 8192, .step = 1, .step_given = true }).marks();
    var n: usize = 0;
    while (try it.next()) |_| n += 1;
    try std.testing.expectEqual(8191, n);
    it = (Axis{ .low = 1e10, .high = 2e10, .step = 1, .step_given = true }).marks();
    try std.testing.expectError(error.BadArgument, it.next());
}

test "graph overlays follow palette links, including duplicate colors" {
    var p: Plot = .{};
    try p.options(&.{ "-o", "65537", "-p", "rbrg" });
    try std.testing.expectEqual(65537, p.overlay);
    try std.testing.expectEqual('g', p.palette[p.first]);
    try std.testing.expectEqual('r', p.palette['g']);
}

test "graph leaves incomplete exponents for labels and parses option prefixes" {
    var p: Plot = .{};
    try p.options(&.{ "-p", "-g1suffix", "-w", "1.25in", "-x", "+1s", "3x" });
    try std.testing.expectEqual(1, p.style);
    try std.testing.expectEqual(1.25, p.x.size);
    try std.testing.expectEqual(1, p.x.low);
    try std.testing.expectEqual(3, p.x.high);
    var input: Input = .{ .text = "5.2.4E+ 6 8e1 label\x00junk" };
    try std.testing.expectEqual(@as(f32, 5.2), input.number().?);
    try std.testing.expectEqual(@as(f32, 0.4), input.number().?);
    try std.testing.expectEqualStrings("E+", input.label().?);
    try std.testing.expectEqual(6, input.number().?);
    try std.testing.expectEqual(80, input.number().?);
    try std.testing.expectEqualStrings("label", input.label().?);
}

test "graph consumes overflowing coordinates and resumes on fixed axes" {
    var input = Io.Reader.fixed("0 0\n1 1\n2 1e100\n3 3\n4 4\n");
    var buf: [512]u8 = undefined;
    var out = Writer.fixed(&buf);
    try draw(std.testing.allocator, &.{ "-x", "0", "5", "-y", "0", "5", "-g", "0" }, &input, &out);
    try std.testing.expectStringEndsWith(out.buffered(), "m 200 200\nv 960 960\nm 2480 2480\nv 3240 3240\npe solid\ncl\n");
}
