const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const Args = []const [:0]const u8;
const model = @import("astro/model.zig");
const Clock = @import("astro/time.zig").Clock;
const Events = @import("astro/events.zig").Events;
const names = model.names;

fn object(s: Str) ?usize {
    for (names, 0..) |name, i| {
        if (std.mem.eql(u8, s, name)) return i;
        const short = if (i < 3) name[4..] else name;
        if (std.ascii.eqlIgnoreCase(short, s) and std.mem.findNone(u8, s, "abcdefghijklmnopqrstuvwxyz") == null) return i;
    }
    return null;
}
fn numeric(s: Str) f64 {
    const n = @import("atof.zig").atof(s);
    return if (@abs(n) <= 1e9) n else 0;
}
fn periodCount(text: Str) usize {
    // nperiods is an int, even though astro parses it using atol.
    return @intCast(@max(1, @import("strtol.zig").atoi(text)));
}
fn fields(comptime count: usize, s: Str) [count]f64 {
    var tokens = std.mem.tokenizeAny(u8, std.mem.sliceTo(s, '\n'), " \t");
    var result: [count]f64 = undefined;
    for (&result) |*v| v.* = numeric(tokens.next() orelse "");
    return result;
}
fn read(comptime count: usize, in: *Io.Reader) [count]f64 {
    return fields(count, (in.takeDelimiter('\n') catch null) orelse "");
}
fn angle(out: *Io.Writer, value: f64, hours: bool) !void {
    var v = if (hours) model.fmod(value * 12 / model.pi, 24) else model.fmod(value / model.radian, 360);
    const negative = !hours and v > 180;
    if (negative) v = 360 - v;
    const h: u16 = @intFromFloat(v);
    v = model.fmod((v - @floor(v)) * 60, 60);
    const m: u16 = @intFromFloat(v);
    const s: u16 = @intFromFloat(model.fmod((v - @floor(v)) * 60, 60));
    if (hours) return out.print("{d:>2}h{d:0>2}m{d:0>2}s", .{ h, m, s });
    try out.print("{s}{d:0>2}°{d:0>2}'{d:0>2}\"", .{ if (negative) "-" else "+", h, m, s });
}
fn coordinates(out: *Io.Writer, ra: f64, dec: f64) !void {
    try out.writeByte(' ');
    try angle(out, ra, true);
    try out.writeByte(' ');
    try angle(out, dec, false);
}
fn output(out: *Io.Writer, i: usize, p: model.Point) !void {
    try out.print("{s:>10}", .{names[i]});
    try coordinates(out, p.ra, p.decl2);
    try out.print(" {d:>9.4} {d:>9.4} {d:>9.4}", .{ p.az, p.el, p.semi2 });
    if (i < 2) try out.print(" {d:>7.4}", .{p.mag});
    try out.writeByte('\n');
}
fn sidereal(out: *Io.Writer, m: *model.Model, d: f64) !void {
    m.setime(d);
    m.semi = 0;
    m.motion = 0;
    m.rad = 1e9;
    m.lambda = 0;
    m.beta = 0;
    m.helio();
    m.geo();
    try coordinates(out, m.lha, m.nlat);
    try out.writeByte(' ');
    try angle(out, m.awlong, false);
    try out.print(" {d:>4.0}", .{m.elev / 3.28084});
}
pub fn run(io: Io, alloc: std.mem.Allocator, env: *const std.process.Environ.Map, argv: Args, out: *Io.Writer) !u8 {
    var buf: [4096]u8 = undefined;
    var stdin = Io.File.stdin().readerStreaming(io, &buf);
    return runWithInput(io, alloc, env, argv, &stdin.interface, out);
}

pub fn runWithInput(io: Io, alloc: std.mem.Allocator, env: *const std.process.Environ.Map, argv: Args, input: *Io.Reader, out: *Io.Writer) !u8 {
    var args = argv;
    var flags: [256]bool = @splat(false);
    var periods: usize = 1;
    var period: f64 = 1;
    var first: ?usize = null;
    var second: ?usize = null;
    while (args.len > 0 and args[0].len >= 2 and args[0][0] == '-') {
        const opts = args[0][1..];
        args = args[1..];
        if (std.mem.eql(u8, opts, "-")) break;
        for (opts, 0..) |flag, i| {
            flags[flag] = true;
            switch (flag) {
                'd', 'j', 'k', 'l', 'm', 'o', 'p', 's', 't', 'a' => {},
                'C', 'c', 'e' => {
                    const value: ?Str = if (i + 1 < opts.len) opts[i + 1 ..] else if (args.len != 0) blk: {
                        const arg = args[0];
                        args = args[1..];
                        break :blk arg;
                    } else null;
                    if (flag == 'c') periods = periodCount(value orelse "");
                    // ARGF distinguishes a missing interval from an empty
                    // argument, which atof converts to zero.
                    if (flag == 'C' and value != null) period = numeric(value.?);
                    if (flag == 'e') {
                        first = object(value orelse "");
                        if (args.len > 0) {
                            second = object(args[0]);
                            args = args[1..];
                        } else second = null;
                        if (first == null or second == null) {
                            std.debug.print("cant recognize eclipse objects\n", .{});
                            return 1;
                        }
                    }
                    break;
                },
                else => {
                    std.debug.print("astro [-adeklmopst] [-c nperiod] [-C tperiod]\n", .{});
                    return 0;
                },
            }
        }
    }
    if (args.len != 0) {
        std.debug.print("usage: astro [-dlpsatokm] [-c nday] [-e obj1 obj2]\n", .{});
        return 1;
    }
    var clock = Clock{ .speak = flags['s'] };
    var tzbuf: [65536]u8 = undefined;
    if (flags['k']) {
        const path = env.get("timezone");
        if (@import("builtin").os.tag == .windows and path == null) {
            clock.native_zone = io;
        } else clock.tz = Io.Dir.cwd().readFile(io, path orelse "/etc/localtime", &tzbuf) catch "";
    }
    var buf: [4096]u8 = undefined;
    var day = @as(f64, @floatFromInt(Io.Timestamp.now(io, .real).toSeconds())) / 86400 + 25567.5;
    if (flags['d']) {
        std.debug.print("year mo da hr min\n", .{});
        day = clock.day(read(5, input));
    }
    if (flags['j']) {
        try out.print("jday = {d:.4}\n", .{day});
        // The next prompt may wait for a response from the user.
        try out.flush();
    }
    var m = model.Model{ .occult = flags['o'], .deltat = @min(day * 0.001704, 32.184), .comet_epoch = clock.day(.{ 2002, 3, 18.9784, 0, 0 }) };
    if (flags['t']) {
        std.debug.print("ΔT (sec) ({d:.3})\n", .{m.deltat});
        m.deltat = read(1, input)[0];
    }
    const root = env.get("PLAN9");
    const location = if (flags['l']) blk: {
        std.debug.print("nlat wlong elev\n", .{});
        break :blk read(3, input);
    } else blk: {
        const file = try std.fs.path.join(alloc, &.{ root orelse ".", "sky", "here" });
        defer alloc.free(file);
        const here = Io.Dir.cwd().readFile(io, file, &buf) catch {
            std.debug.print("{s}?\n", .{file});
            break :blk [3]f64{ 40 + 41.06 / 60.0, 74 + 23.98 / 60.0, 150 };
        };
        break :blk fields(3, here);
    };
    m.nlat = location[0] * model.radian;
    m.awlong = location[1] * model.radian;
    m.elev = location[2] * 3.28084;
    m.init();
    const catalog = if (flags['o'] and !flags['p'] and !flags['e'] and root != null)
        try std.fs.path.join(alloc, &.{ root.?, "sky", "estartab" })
    else
        null;
    defer if (catalog) |path| alloc.free(path);
    for (0..periods) |_| {
        if (@abs(day) > 4e6) return 1;
        try clock.date(out, day);
        if (flags['p'] or flags['e']) {
            try out.writeByte(' ');
            try clock.time(out, day);
            try sidereal(out, &m, day);
            try out.writeByte('\n');
            m.setime(day);
            var points: [names.len]model.Point = undefined;
            for (&points, 0..) |*p, i| {
                p.* = m.position(i);
                if (flags['p'] and (!flags['m'] or i == 11)) try output(out, i, p.*);
            }
            if (first) |a| {
                const b = second.?;
                try out.print("dist {s} to {s} = {d:.4}\n", .{ names[a], names[b], points[a].dist(points[b]) });
            }
        } else {
            try out.writeByte('\n');
            var events = Events{ .day = day, .m = &m };
            // stars() opens the catalogue once per event search, never
            // when displaying positions or angular distances.
            const stars: ?Str = if (catalog) |path| Io.Dir.cwd().readFileAlloc(io, path, alloc, .unlimited) catch blk: {
                std.debug.print("{s}?\n", .{path});
                break :blk "";
            } else null;
            defer if (stars) |data| alloc.free(data);
            try events.search(&clock, out, stars orelse @embedFile("sky/estartab"));
        }
        day += period;
    }
    return 0;
}

test "astro accepts an unterminated location and keeps input lines separate" {
    const t = std.testing;
    var in = Io.Reader.fixed("2024 4 8 18 0\n40 74 0");
    try t.expectEqual([5]f64{ 2024, 4, 8, 18, 0 }, read(5, &in));
    try t.expectEqual([3]f64{ 40, 74, 0 }, read(3, &in));
    try t.expectEqual([3]f64{ 40, 74, 0 }, fields(3, "40 74\n12 34 56"));
    try t.expectEqual([2]f64{ 2, 40 }, fields(2, "2\r3 40"));
}

test "astro accepts numeric prefixes for calendar fields, locations and intervals" {
    const t = std.testing;
    try t.expectEqual([5]f64{ 2024, 4, 8, 18, 0 }, fields(5, "2024 4 8 18h 00m"));
    try t.expectEqual([3]f64{ 40, 74, 15 }, fields(3, "40N 74W 15m"));
    try t.expectEqual(0.25, numeric(".25d"));
    try t.expectEqual(2, periodCount("4294967298"));
    try t.expectEqual(1, periodCount("9223372036854775809"));
    try t.expectEqual(0, numeric("NaN"));
}

test "astro applies hexadecimal count and fractional interval arguments" {
    const t = std.testing;
    var in = Io.Reader.fixed("2024 4 8 18h 00m\n40N 74W 0m\n");
    var out = Io.Writer.Allocating.init(t.allocator);
    defer out.deinit();
    const code = try runWithInput(t.io, t.allocator, &std.process.Environ.Map.init(t.allocator), &.{ "-djpl", "-c", "0x2", "-C", ".25d" }, &in, &out.writer);
    try t.expectEqual(0, code);
    try t.expectEqual(2, std.mem.count(u8, out.written(), " GMT "));
    try t.expect(std.mem.find(u8, out.written(), "2024  4  8 18:00:00 GMT") != null);
    try t.expect(std.mem.find(u8, out.written(), "2024  4  9 00:00:00 GMT") != null);
}
