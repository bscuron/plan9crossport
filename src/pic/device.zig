const std = @import("std");
const layout = @import("layout.zig");
const P = layout.P;
const Object = layout.Object;
const Str = []const u8;
pub fn real(n: anytype) f64 {
    return @floatFromInt(n);
}
const Fixed = struct {
    value: f64,
    pub fn format(v: Fixed, out: *std.Io.Writer) !void {
        var buf: [600]u8 = undefined;
        const fmt: @import("../floatfmt.zig").Format = .{ .printf = true, .verb = 'f', .precision = 3 };
        try out.writeAll(fmt.render(&buf, v.value) catch return error.WriteFailed);
    }
};
pub fn fixed(v: f64) Fixed {
    return .{ .value = v };
}
pub const Device = struct {
    out: *std.Io.Writer,
    origin: P,
    sx: f64,
    sy: f64,
    width: f64,
    height: f64,
    pub fn init(out: *std.Io.Writer, d: *layout.Layout, opts: Str, svg: bool) Device {
        const b = d.bounds;
        const delta = b.hi.sub(b.lo);
        const scale = d.vars.get("scale");
        var width = delta.x / scale;
        var height = delta.y / scale;
        var options = std.mem.tokenizeAny(u8, opts, " \t");
        if (options.next()) |s| {
            width = std.fmt.parseFloat(f64, s) catch width;
            if (delta.x != 0) height = width * delta.y / delta.x;
            if (options.next()) |t| height = std.fmt.parseFloat(f64, t) catch height;
        }
        const maxw = d.vars.get("maxpswid");
        const maxh = d.vars.get("maxpsht");
        const shrink = @min(1, @min(maxw / width, maxh / height));
        if (shrink < 1) {
            width *= shrink;
            height *= shrink;
        }
        const unit: f64 = if (svg) 144 else 1;
        const sx = unit * (if (delta.x == 0 or width == 0) 1 else width / delta.x);
        const sy = unit * (if (delta.y == 0 or height == 0) 1 else height / delta.y);
        return .{ .out = out, .origin = .{ .x = b.lo.x, .y = b.hi.y }, .sx = sx, .sy = sy, .width = delta.x * sx, .height = delta.y * sy };
    }
    pub fn point(d: Device, p: P) P {
        return .{ .x = (p.x - d.origin.x) * d.sx, .y = (d.origin.y - p.y) * d.sy };
    }
};
pub const Arrow = struct {
    base: P,
    tip: P,
    angle: f64 = 0,
    pub fn wing(a: Arrow, size: P, fraction: f64) P {
        const delta = a.tip.sub(a.base);
        const alpha = std.math.atan2(delta.y, delta.x) + a.angle;
        const rot = std.math.atan2(size.x / 2, size.y);
        const hyp = @sqrt(size.x * size.x / 4 + size.y * size.y);
        const t = alpha + std.math.pi - rot + 2 * rot * fraction;
        return a.tip.add(.{ .x = hyp * @cos(t), .y = hyp * @sin(t) });
    }
    pub fn from(o: Object, end: bool) ?Arrow {
        if (o.invis or o.path.len < 2 or o.heads & @as(u2, if (end) 2 else 1) == 0) return null;
        const last = o.path.len - 1;
        const tip = o.path[if (end) last else 0];
        if (o.kind == .arc) {
            const r = tip.sub(o.center);
            const sign: f64 = if (end) -1 else 1;
            return .{ .tip = tip, .base = tip.add(.{ .x = -sign * r.y, .y = sign * r.x }), .angle = if (o.arc_radius == 0) 0 else sign * o.head_size.y / o.arc_radius / 2 };
        }
        return .{ .base = o.path[if (end) last - 1 else 1], .tip = tip };
    }
};
