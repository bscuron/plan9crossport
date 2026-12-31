// tpic specials carry coordinates in thousandths of an inch relative
// to the DVI cursor. Draw in device space where positive y is down.
const std = @import("std");
const plot = @import("plot/canvas.zig");
const stroke = @import("pdf/stroke.zig");
const Raster = @import("raster.zig").Raster;
const XY = plot.XY;
const Tpic = @This();
const Str = []const u8;
const Args = std.mem.TokenIterator(u8, .any);

points: std.ArrayList(XY) = .empty,
pen: f64 = 8,
fill: ?u32 = null,
mag: f64 = 1,

fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}
fn real(x: anytype) f64 {
    return @floatFromInt(x);
}
fn argument(it: *Args) ?f64 {
    const v = std.fmt.parseFloat(f64, it.next() orelse return null) catch return null;
    return if (std.math.isFinite(v) and @abs(v) < 1e8) v else null;
}
pub fn clear(t: *Tpic) void {
    t.points.clearRetainingCapacity();
    t.fill = null;
}
fn draw(t: *Tpic, r: *Raster, path: []const XY, style: ?stroke.Style) !void {
    if (path.len < 2) return;
    const ends = [_]usize{path.len};
    if (t.fill) |shade| {
        var canvas = plot.Canvas.paths(r.image, .{}, 1);
        canvas.state.fg = shade;
        try canvas.fill(path, &ends);
    }
    const identity = struct { a: f64 = 1, b: f64 = 0, c: f64 = 0, d: f64 = 1 }{};
    if (style) |pen| try stroke.drawPath(r.image, null, r.ink, pen, identity, 1, path, &ends, null);
}
fn spline(t: *Tpic, r: *Raster, pen: stroke.Style) !void {
    const pts = t.points.items;
    if (pts.len < 3) return t.draw(r, pts, pen);
    var curve: std.ArrayList(XY) = .empty;
    const a = r.image.a;
    defer curve.deinit(a);
    try curve.append(a, pts[0]);
    for (1..pts.len - 1) |i| {
        const from = pts[i - 1].midpoint(pts[i]);
        const to = pts[i].midpoint(pts[i + 1]);
        if (i == 1) try curve.append(a, from);
        for (1..17) |step| {
            const v = real(step) / 16;
            const u = 1 - v;
            try curve.append(a, from.mul(u * u).add(pts[i].mul(2 * u * v)).add(to.mul(v * v)));
        }
    }
    try curve.append(a, pts[pts.len - 1]);
    try t.draw(r, curve.items, pen);
}

pub fn apply(t: *Tpic, r: *Raster, x: i32, y: i32, data: Str) !void {
    var args = std.mem.tokenizeAny(u8, data, " \t\r\n");
    const op = args.next() orelse return;
    const scale = t.mag * real(r.dpi) / 1000;
    const origin = XY{ .x = real(x), .y = real(y) };
    var style = stroke.Style{ .width = @max(1, t.pen * scale), .join = 1 };
    if (eq(op, "pn")) {
        t.pen = std.math.clamp(argument(&args) orelse return, 0, 10000);
    } else if (eq(op, "pa")) {
        const dx = argument(&args) orelse return;
        const dy = argument(&args) orelse return;
        if (t.points.items.len >= 8192) return error.PathTooComplex;
        try t.points.append(r.image.a, origin.add(.{ .x = dx * scale, .y = dy * scale }));
    } else if (eq(op, "bk")) {
        t.fill = 0;
    } else if (eq(op, "wh")) {
        t.fill = 255;
    } else if (eq(op, "sh")) {
        const shade = std.math.clamp(argument(&args) orelse 0.5, 0, 1);
        t.fill = @intFromFloat(@round((1 - shade) * 255));
    } else if (eq(op, "fp") or eq(op, "ip") or eq(op, "sp") or eq(op, "da") or eq(op, "dt")) {
        defer t.clear();
        if (eq(op, "sp")) return t.spline(r, style);
        var pattern: [2]f64 = undefined;
        if (eq(op, "da") or eq(op, "dt")) {
            const gap = @max(1, (argument(&args) orelse return) * scale * 1000);
            const dot = eq(op, "dt");
            pattern = .{ if (dot) 0 else gap, gap };
            style.pattern = &pattern;
            if (dot) style.cap = 1;
        }
        try t.draw(r, t.points.items, if (eq(op, "ip")) null else style);
    } else if (eq(op, "ar") or eq(op, "ia")) {
        defer t.clear();
        const cx = argument(&args) orelse return;
        const cy = argument(&args) orelse return;
        const rx = @abs(argument(&args) orelse return) * scale;
        const ry = @abs(argument(&args) orelse return) * scale;
        const start = argument(&args) orelse return;
        const end = argument(&args) orelse return;
        const tau = std.math.pi * 2;
        const full = @abs(end - start) >= tau - 0.001;
        const sweep = if (full) tau else @mod(end - start, tau);
        const segments: usize = @intFromFloat(std.math.clamp(@ceil(sweep * @sqrt(@max(rx, ry))), 8, 4096));
        t.points.clearRetainingCapacity();
        const center = origin.add(.{ .x = cx * scale, .y = cy * scale });
        for (0..segments + 1) |i| {
            const angle = start + sweep * real(i) / real(segments);
            const pt = center.add(.{ .x = rx * @cos(angle), .y = ry * @sin(angle) });
            try t.points.append(r.image.a, if (full and i == segments) t.points.items[0] else pt);
        }
        try t.draw(r, t.points.items, if (eq(op, "ia")) null else style);
    }
}
