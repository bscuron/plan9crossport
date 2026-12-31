const std = @import("std");
const Io = std.Io;
const draw = @import("draw.zig");
const mem = @import("memdraw.zig");
const Image = mem.Image;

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
        else => im.chan,
    };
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
    for (0..@intCast(ih)) |y| {
        for (0..step) |k| pass(input.data[y * input.stride + k ..], tmp.data[y * tmp.stride + k ..], step, @intCast(iw), @intCast(w), &weights);
    }
    for (0..tmp.stride) |x| pass(tmp.data[x..], result.data[x..], tmp.stride, @intCast(ih), @intCast(h), &weights);
    return if (chan == im.chan) result else convert(result, im.chan);
}

const Dimension = struct {
    n: i32 = 0,
    percent: bool = false,
    fn parse(s: []const u8) !Dimension {
        const pct = std.mem.endsWith(u8, s, "%");
        const n = std.fmt.parseInt(i32, s[0 .. s.len - @intFromBool(pct)], 10) catch return error.Usage;
        if (n <= 0) return error.Usage;
        return .{ .n = n, .percent = pct };
    }
    fn value(d: Dimension, original: i32) i64 {
        return if (d.percent) @divTrunc(@as(i64, d.n) * original, 100) else d.n;
    }
};

pub fn run(io: Io, a: std.mem.Allocator, argv: []const [:0]const u8, out: *Io.Writer) !u8 {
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
    const file = if (args.len == 0) Io.File.stdin() else try Io.Dir.cwd().openFile(io, args[0], .{});
    defer if (args.len != 0) file.close(io);
    var buf: [8192]u8 = undefined;
    var r = file.readerStreaming(io, &buf);
    var im = try mem.readmemimage(a, &r.interface);
    defer im.deinit();
    const iw = draw.Dx(im.r);
    const ih = draw.Dy(im.r);
    var w = x.value(iw);
    var h = y.value(ih);
    if (w > std.math.maxInt(i32) or h > std.math.maxInt(i32)) return error.DimensionOverflow;
    if (h == 0) h = @divTrunc(w * ih, iw);
    if (w == 0) w = @divTrunc(h * iw, ih);
    var dest = try resize(im, std.math.cast(i32, w) orelse return error.DimensionOverflow, std.math.cast(i32, h) orelse return error.DimensionOverflow);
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
