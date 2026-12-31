// TeX specials backend for the common pic layout engine.
const std = @import("std");
const layout = @import("layout.zig");
const device = @import("device.zig");
const Device = device.Device;
const P = layout.P;
const Object = layout.Object;
const Writer = std.Io.Writer;
fn integer(v: f64) !i32 {
    if (!std.math.isFinite(v) or v > 2147483647 or v < -2147483648) return error.CoordinateOutOfRange;
    return @intFromFloat(v);
}
fn fixed(out: *Writer, v: f64, comptime decimals: usize) !void {
    var buf: [128]u8 = undefined;
    const str = try std.fmt.bufPrint(&buf, if (decimals == 3) "{d:.3}" else "{d:.2}", .{v});
    for (str.len..@max(str.len, decimals + 3)) |_| try out.writeByte(' ');
    try out.writeAll(str);
}
fn point(d: Device, p: P) !void {
    const q = d.point(p);
    try d.out.print("\\special{{pa {d} {d}}}", .{ try integer(1000 * q.x), try integer(1000 * q.y) });
}
fn line(d: Device, a: P, b: P) !void {
    try d.out.writeAll("    ");
    try point(d, a);
    try point(d, b);
    try d.out.writeAll("\\special{fp}%\n");
}
fn segment(d: Device, o: Object, a: P, b: P) !void {
    const delta = b.sub(a);
    const dist = @sqrt(delta.x * delta.x + delta.y * delta.y);
    if (o.dash <= 0 or dist <= o.dash * 2) return line(d, a, b);
    if (o.dot) {
        const n: usize = @intFromFloat(std.math.clamp(@round(dist / o.dash), 1, 100000));
        for (0..n + 1) |i| {
            const p = a.add(delta.mul(device.real(i) / device.real(n)));
            try line(d, p, p);
        }
    } else {
        const count: usize = @intFromFloat(std.math.clamp(dist / (2 * o.dash) + 1, 2, 100000));
        const step = (dist - o.dash) / device.real(count - 1);
        for (0..count) |i| {
            const x = device.real(i) * step;
            try line(d, a.add(delta.mul(x / dist)), a.add(delta.mul((x + o.dash) / dist)));
        }
    }
}
fn head(d: Device, o: Object, end: bool) !void {
    const arrow = device.Arrow.from(o, end) orelse return;
    var i = o.head_count;
    while (i != 0) {
        i -= 1;
        const delta = arrow.wing(o.head_size, device.real(i) / device.real(o.head_count - 1)).sub(arrow.tip);
        const tip = arrow.tip.add(.{ .x = @as(f32, @floatCast(delta.x)), .y = @as(f32, @floatCast(delta.y)) });
        try line(d, tip, arrow.tip);
    }
}
fn labels(d: Device, o: Object) !void {
    const out = d.out;
    for (o.labels, 0..) |t, i| {
        const half = device.real(o.labels.len) - 1 - 2 * device.real(i) + device.real(t.offset);
        const center = d.point(o.center);
        try out.writeAll("    \\rlap{\\kern ");
        try fixed(out, center.x, 3);
        try out.writeAll("in\\lower");
        try fixed(out, center.y, 3);
        try out.writeAll("in\\hbox{\\lower");
        try fixed(out, 0.2 - half * 0.6, 2);
        try out.writeAll("em\\hbox to 0pt{");
        if (t.just != .left) try out.writeAll("\\hss ");
        try out.writeAll(t.value);
        if (t.just != .right) try out.writeAll("\\hss");
        try out.writeAll("}}}%\n");
    }
}
fn shape(d: Device, o: Object) !void {
    const out = d.out;
    const center = d.point(o.center);
    const path = o.kind == .line or o.kind == .spline or o.kind == .arrow;
    if (path) try labels(d, o);
    if (o.fill) |v| try out.writeAll(if (v < 0.05) "    \\special{bk}%\n" else if (v > 0.95) "    \\special{wh}%\n" else "    \\special{sh}%\n");
    try head(d, o, false);
    if (!o.invis or o.fill != null) switch (o.kind) {
        .box => {
            const a = o.center.sub(o.size.mul(0.5));
            const b = o.center.add(o.size.mul(0.5));
            const corners = [_]P{ a, .{ .x = b.x, .y = a.y }, b, .{ .x = a.x, .y = b.y }, a };
            if (o.dash > 0) {
                for (corners[1..], 0..) |p, i| try segment(d, o, corners[i], p);
            } else {
                try out.writeAll("    ");
                for (corners) |p| try point(d, p);
                try out.writeAll("\\special{fp}%\n");
            }
        },
        .circle, .ellipse => {
            const rx = try integer(o.size.x * d.sx * 500 + 0.5);
            const ry = if (o.kind == .circle) rx else -(try integer(0.5 - o.size.y * d.sy * 500));
            try out.print("    \\special{{ar {d} {d} {d} {d} 0.0 6.2832}}%\n", .{ try integer(center.x * 1000), try integer(center.y * 1000), rx, ry });
        },
        .arc => {
            const a = o.path[0].sub(o.center);
            const b = o.path[1].sub(o.center);
            const radius = try integer(1000 * d.sx * @sqrt(a.x * a.x + a.y * a.y) + 0.5);
            try out.print("    \\special{{ar {d} {d} {d} {d} ", .{ try integer(center.x * 1000), try integer(center.y * 1000), radius, radius });
            try fixed(out, -std.math.atan2(b.y, b.x), 3);
            try out.writeByte(' ');
            try fixed(out, -std.math.atan2(a.y, a.x), 3);
            try out.writeAll("}%\n");
        },
        .arrow, .line => for (o.path[1..], 0..) |p, i| try segment(d, o, o.path[i], p),
        .spline => {
            for (o.path) |p| {
                try out.writeAll("    ");
                try point(d, p);
                try out.writeAll("%\n");
            }
            try out.writeAll("    \\special{sp}%\n");
        },
        else => {},
    };
    try head(d, o, true);
    if (!path and !(o.kind == .text and o.invis)) try labels(d, o);
}
pub fn render(d: Device, objects: []const Object) !void {
    const out = d.out;
    try out.writeAll(
        \\\catcode`@=11
        \\\expandafter\ifx\csname graph\endcsname\relax \alloc@4\box\chardef\insc@unt\graph\fi
        \\\catcode`@=12
        \\\setbox\graph=\vtop{%
        \\  \baselineskip=0pt \lineskip=0pt \lineskiplimit=0pt
        \\  \vbox to0pt{\hbox{%
        \\    \special{pn 9}%
        \\
    );
    for (objects) |o| try shape(d, o);
    try out.writeAll("    \\kern ");
    try fixed(out, d.width, 3);
    try out.writeAll("in\n  }\\vss}%\n  \\kern ");
    try fixed(out, d.height, 3);
    try out.writeAll("in\n}\n");
}
