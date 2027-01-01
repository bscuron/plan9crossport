const std = @import("std");
const Io = std.Io;
const draw = @import("draw.zig");
const mem = @import("memdraw.zig");
const Image = mem.Image;
const atoi = @import("strtol.zig").atoi;
const fmtString = @import("utf.zig").fmtString;

fn besselI0(x: f64) f64 {
    var v: f64 = 1;
    var fact: f64 = 1;
    for (1..10) |n| {
        fact *= @floatFromInt(n);
        v += std.math.pow(f64, x / 2, @floatFromInt(2 * n)) / (fact * fact);
    }
    return v;
}
fn kaiser() [15]f64 {
    var weights: [15]f64 = undefined;
    var sum: f64 = 0;
    for (&weights, 0..) |*w, i| {
        const x = (@as(f64, @floatFromInt(i)) - 7) / 10;
        const tau: f64 = 0.7;
        w.* = besselI0(4 * @sqrt(@max(0, 1 - x * x / (tau * tau)))) / besselI0(4);
        sum += w.*;
    }
    for (&weights) |*w| w.* /= sum;
    return weights;
}

// Truncate to bytes between the horizontal and vertical passes, as in resample.c.
fn pass(src: []const u8, dst: []u8, step: usize, insize: usize, outsize: usize, weights: *const [15]f64) void {
    const ratio = @as(f64, @floatFromInt(insize)) / @as(f64, @floatFromInt(outsize));
    for (0..outsize) |x| {
        if (insize == outsize) {
            dst[x * step] = src[x * step];
            continue;
        }
        const center = @as(f64, @floatFromInt(x)) * ratio;
        var value: f64 = 0;
        for (weights, 0..) |weight, k| {
            const pos = center + ratio * (@as(f64, @floatFromInt(k)) - 7) / 10;
            const index = @min(insize - 1, @as(usize, @intFromFloat(@max(0, pos))));
            value += @as(f64, @floatFromInt(src[index * step])) * weight;
        }
        dst[x * step] = @intFromFloat(@min(value, 255));
    }
}

fn convert(im: Image, chan: u32) !Image {
    const dest = try Image.init(im.a, im.r, chan);
    var y = im.r.min.y;
    while (y < im.r.max.y) : (y += 1) {
        var x = im.r.min.x;
        while (x < im.r.max.x) : (x += 1) {
            const p = draw.Pt(x, y);
            dest.put(p, mem.encode(chan, im.rgba(p)));
        }
    }
    return dest;
}

fn resize(im: Image, w: i32, h: i32) !Image {
    const chan = switch (im.chan) {
        draw.GREY1, draw.GREY2, draw.GREY4 => draw.GREY8,
        draw.CMAP8, draw.RGB15, draw.RGB16 => draw.RGB24,
        draw.GREY8, draw.RGB24, draw.RGBA32, draw.ARGB32, draw.XRGB32 => im.chan,
        else => return error.UnsupportedChannel,
    };
    if (w <= 0 or h <= 0) return error.InvalidRectangle;
    var input = if (chan == im.chan) im else try convert(im, chan);
    defer if (chan != im.chan) input.deinit();
    const iw = draw.Dx(im.r);
    const ih = draw.Dy(im.r);
    var tmp = try Image.init(im.a, draw.Rect(0, 0, w, ih), chan);
    defer tmp.deinit();
    var result = try Image.init(im.a, draw.Rect(0, 0, w, h), chan);
    defer if (chan != im.chan) result.deinit();
    const weights = kaiser();
    const step = input.depth / 8;
    // resample.c skips byte 0 (blue on the wire) for XRGB32.
    // Keep that byte and any unused packed row bits zero-initialized.
    const start: usize = @intFromBool(chan == draw.XRGB32);
    for (0..@intCast(ih)) |y| {
        for (start..step) |k| pass(input.data[y * input.stride + k ..], tmp.data[y * tmp.stride + k ..], step, @intCast(iw), @intCast(w), &weights);
    }
    for (0..tmp.stride) |x| pass(tmp.data[x..], result.data[x..], tmp.stride, @intCast(ih), @intCast(h), &weights);
    return if (chan == im.chan) result else convert(result, im.chan);
}

const Dimension = struct {
    n: i32 = 0,
    percent: bool = false,
    fn parse(s: []const u8) !Dimension {
        const pct = std.mem.endsWith(u8, s, "%");
        const n = if (s.len == 0) 0 else switch (s[0]) {
            '+' => atoi(s[1..]),
            '-' => -%atoi(s[1..]),
            else => atoi(s),
        };
        if (n <= 0) return error.Usage;
        return .{ .n = n, .percent = pct };
    }
    fn value(d: Dimension, original: i32) i64 {
        return if (d.percent) @divTrunc(@as(i64, d.n) * original, 100) else d.n;
    }
};

pub fn run(io: Io, a: std.mem.Allocator, self: []const u8, argv: []const [:0]const u8, out: *Io.Writer) !u8 {
    return execute(io, a, self, argv, out) catch |err| switch (err) {
        error.Usage => {
            std.debug.print("usage: resample [-x xsize] [-y ysize] [imagefile]\n\twhere size is an integer or a percentage in the form 25%\n", .{});
            return 1;
        },
        else => return err,
    };
}

fn execute(io: Io, a: std.mem.Allocator, self: []const u8, argv: []const [:0]const u8, out: *Io.Writer) !u8 {
    var args = argv;
    var x = Dimension{};
    var y = Dimension{};
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        const flag = args[0];
        args = args[1..];
        if (std.mem.eql(u8, flag, "--")) break;
        const d = if (flag.len > 2) try Dimension.parse(flag[2..]) else blk: {
            if (args.len == 0) return error.Usage;
            const dim = try Dimension.parse(args[0]);
            args = args[1..];
            break :blk dim;
        };
        if (flag[1] == 'x' or flag[1] == 'a') {
            if (x.n != 0) return error.Usage;
            x = d;
        }
        if (flag[1] == 'y' or flag[1] == 'a') {
            if (y.n != 0) return error.Usage;
            y = d;
        } else if (flag[1] != 'x') return error.Usage;
    }
    if (args.len > 1 or (x.n == 0 and y.n == 0)) return error.Usage;
    const name: []const u8 = if (args.len == 0) "<stdin>" else args[0];
    const file = if (args.len == 0) Io.File.stdin() else Io.Dir.cwd().openFile(io, name, .{}) catch |err| {
        std.debug.print("{s}: can't open {f}: {s}\n", .{ self, fmtString(name), @import("metadata.zig").errorText(err) });
        return 1;
    };
    defer if (args.len != 0) file.close(io);
    var buf: [8192]u8 = undefined;
    var r = file.readerStreaming(io, &buf);
    const prefix = r.interface.peek(11) catch {
        std.debug.print("{s}: can't read {f}: readimage: short header\n", .{ self, fmtString(name) });
        return 1;
    };
    const compressed = std.mem.eql(u8, prefix, "compressed\n");
    const header = r.interface.peek(if (compressed) 71 else 60) catch {
        std.debug.print("{s}: can't read {f}: {s}: short header (2)\n", .{ self, fmtString(name), if (compressed) "readmemimage" else "readimage" });
        return 1;
    };
    const channel = header[header.len - 60 ..][0..11];
    var im = mem.readmemimage(a, &r.interface) catch |err| {
        const reader = if (compressed) "creadimage" else "readimage";
        switch (err) {
            error.InvalidHeader => std.debug.print("{s}: can't read {f}: {s}: bad format\n", .{ self, fmtString(name), reader }),
            error.InvalidChannel => std.debug.print("{s}: can't read {f}: {s}: bad channel string {f}\n", .{ self, fmtString(name), reader, fmtString(channel) }),
            error.InvalidDepth => std.debug.print("{s}: can't read {f}: {s}: bad ldepth {d}\n", .{ self, fmtString(name), reader, @as(i32, channel[10]) - '0' }),
            else => return err,
        }
        return 1;
    };
    defer im.deinit();
    const iw = draw.Dx(im.r);
    const ih = draw.Dy(im.r);
    var w = x.value(iw);
    var h = y.value(ih);
    if (w > std.math.maxInt(i32) or h > std.math.maxInt(i32)) return error.DimensionOverflow;
    if (h == 0) h = @divTrunc(w * ih, iw);
    if (w == 0) w = @divTrunc(h * iw, ih);
    const width = std.math.cast(i32, w) orelse return error.DimensionOverflow;
    const height = std.math.cast(i32, h) orelse return error.DimensionOverflow;
    var dest = resize(im, width, height) catch |err| {
        switch (err) {
            error.UnsupportedChannel => {
                var channel_buf: [8]u8 = undefined;
                std.debug.print("{s}: can't handle channel type {s}\n", .{ self, draw.chantostr(&channel_buf, im.chan).? });
            },
            error.InvalidRectangle => std.debug.print("{s}: can't allocate new image: bad rectangle [0 0] [{d} {d}]\n", .{ self, width, height }),
            else => return err,
        }
        return 1;
    };
    defer dest.deinit();
    try mem.writememimage(dest, out);
    return 0;
}

test "identity dimensions preserve byte channels and reset the origin" {
    var src = try Image.init(std.testing.allocator, draw.Rect(-3, 7, -1, 8), draw.RGB24);
    defer src.deinit();
    @memcpy(src.data, "abcdef");
    var dest = try resize(src, 2, 1);
    defer dest.deinit();
    try std.testing.expectEqual(draw.ZP, dest.r.min);
    try std.testing.expectEqualSlices(u8, src.data, dest.data);
}

test "resample keeps unused row bits and skipped XRGB32 bytes zero" {
    const a = std.testing.allocator;
    var grey = try Image.init(a, draw.Rect(-1, 2, 2, 3), draw.GREY2);
    defer grey.deinit();
    @memcpy(grey.data, &[_]u8{ 0xff, 0x6f });
    var packed_grey = try resize(grey, 3, 1);
    defer packed_grey.deinit();
    try std.testing.expectEqualSlices(u8, &.{0xd8}, packed_grey.data);

    var rgb = try Image.init(a, draw.Rect(0, 0, 2, 1), draw.XRGB32);
    defer rgb.deinit();
    @memcpy(rgb.data, "abcdefgh");
    var result = try resize(rgb, 2, 1);
    defer result.deinit();
    try std.testing.expectEqualSlices(u8, "\x00bcd\x00fgh", result.data);
}

test "resample dimensions use lib9 integer prefixes and a trailing percent" {
    try std.testing.expectEqual(8, (try Dimension.parse("010")).n);
    try std.testing.expectEqual(4, (try Dimension.parse("--4")).n);
    try std.testing.expectEqual(15, (try Dimension.parse("+0x32px%")).value(30));
    try std.testing.expectError(error.Usage, Dimension.parse("08"));
}
