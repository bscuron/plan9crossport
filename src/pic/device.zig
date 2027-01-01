const std = @import("std");
const layout = @import("layout.zig");
const P = layout.P;
const Object = layout.Object;
const Str = []const u8;
pub fn real(n: anytype) f64 {
    return @floatFromInt(n);
}
pub fn nonfinite(value: f64) Str {
    if (std.math.isNan(value)) return "-nan";
    return if (value < 0) "-inf" else "inf";
}
const Number = struct {
    general: bool = false,
    value: f64,
    pub fn format(v: Number, out: *std.Io.Writer) !void {
        var buf: [600]u8 = undefined;
        if (!std.math.isFinite(v.value)) return out.writeAll(nonfinite(v.value));
        const fmt: @import("../floatfmt.zig").Format = if (v.general) .{ .printf = true } else .{ .printf = true, .verb = 'f', .precision = 3 };
        try out.writeAll(fmt.render(&buf, v.value) catch return error.WriteFailed);
    }
};
pub fn fixed(v: f64) Number {
    return .{ .value = v };
}
fn general(v: f64) Number {
    return .{ .value = v, .general = true };
}

fn scanLength(rest: *Str) ?f64 {
    const s = std.mem.trimStart(u8, rest.*, &std.ascii.whitespace);
    const part = @import("../atof.zig").prefix(s, false);
    const length = std.fmt.parseFloat(f64, part) catch return null;
    rest.* = s[part.len..];
    return length;
}

// The original checks for a literal space after .PS before scanning two
// numeric prefixes. With only one length it preserves the aspect ratio.
pub fn pictureSize(d: *const layout.Layout, opts: Str) P {
    const delta = d.bounds.hi.sub(d.bounds.lo);
    const scale = d.vars.get("scale");
    var size = P{ .x = delta.x / scale, .y = delta.y / scale };
    if (opts.len > 0 and opts[0] == ' ') {
        var rest = opts[1..];
        if (scanLength(&rest)) |width| {
            size.x = width;
            size.y = scanLength(&rest) orelse width * delta.y / delta.x;
        } else size.y = size.x * delta.y / delta.x;
    }
    return size;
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
        const original = pictureSize(d, opts);
        var size = original;
        const maxw = d.vars.get("maxpswid");
        const maxh = d.vars.get("maxpsht");
        // Apply both limits in device order, including the rounding of
        // the intermediate height before checking the vertical limit.
        var ratio: f64 = 1;
        if (size.x > maxw) {
            ratio = maxw / size.x;
            size = size.mul(ratio);
        }
        if (size.y > maxh) {
            ratio = maxh / size.y;
            size = size.mul(ratio);
        }
        if (ratio != 1) std.debug.print("pic: {f} X {f} picture shrunk to {f} X {f}\n", .{ general(original.x), general(original.y), general(size.x), general(size.y) });
        const unit: f64 = if (svg) 144 else 1;
        const sx = unit * (if (size.x == 0) 1 else size.x / delta.x);
        const sy = unit * (if (size.y == 0) 1 else size.y / delta.y);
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
