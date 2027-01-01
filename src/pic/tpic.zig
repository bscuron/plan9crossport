// TeX specials backend for the common pic layout engine.
const std = @import("std");
const layout = @import("layout.zig");
const device = @import("device.zig");
// The TeX driver scales each axis directly to milliinches, with the
// vertical origin at the bottom. Pic's page-size limits do not apply here.
const Device = struct {
    out: *Writer,
    origin: P,
    sx: f64,
    sy: f64,
    width: f64,
    height: f64,
    pen: *i32,

    fn init(out: *Writer, drawing: *const layout.Layout, opts: []const u8, pen: *i32) Device {
        const b = drawing.bounds;
        const delta = b.hi.sub(b.lo);
        const scale = drawing.vars.get("scale");
        var width = delta.x / scale;
        var height = delta.y / scale;
        var options = std.mem.tokenizeAny(u8, opts, " \t");
        if (options.next()) |s| {
            width = std.fmt.parseFloat(f64, s) catch width;
            if (delta.x != 0) height = width * delta.y / delta.x;
            if (options.next()) |t| height = std.fmt.parseFloat(f64, t) catch height;
        }
        width *= 1000;
        height *= 1000;
        return .{
            .out = out,
            .origin = b.lo,
            .width = width,
            .height = height,
            .pen = pen,
            .sx = width / (if (delta.x < width * 1e-7) 1e-7 else delta.x),
            .sy = -height / (if (delta.y < height * 1e-7) 1e-7 else delta.y),
        };
    }
    fn point(d: Device, p: P) P {
        return .{ .x = (p.x - d.origin.x) * d.sx, .y = (p.y - d.origin.y) * d.sy + d.height };
    }
};
const P = layout.P;
const Object = layout.Object;
const Writer = std.Io.Writer;
fn integer(v: f64) !i32 {
    // The reference emits this coordinate for an axis with zero extent.
    if (std.math.isNan(v)) return std.math.minInt(i32);
    if (!std.math.isFinite(v) or v > 2147483647 or v < -2147483648) return error.CoordinateOutOfRange;
    return @intFromFloat(v);
}
fn fixed(out: *Writer, v: f64, comptime decimals: usize) !void {
    var buf: [600]u8 = undefined;
    const fmt: @import("../floatfmt.zig").Format = .{ .printf = true, .verb = 'f', .precision = decimals };
    const str = if (std.math.isFinite(v)) try fmt.render(&buf, v) else try std.fmt.bufPrint(&buf, "{d}", .{v});
    for (str.len..@max(str.len, decimals + 3)) |_| try out.writeByte(' ');
    try out.writeAll(str);
}
fn point(d: Device, p: P) !void {
    const q = d.point(p);
    try d.out.print("\\special{{pa {d} {d}}}", .{ try integer(q.x), try integer(q.y) });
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
    if (o.dash <= 0 or (!o.dot and dist <= o.dash * 2)) return line(d, a, b);
    if (o.dot) {
        const n: usize = @intFromFloat(@min(@round(dist / o.dash), 100000));
        if (n == 0) return;
        const radius = try integer(@as(f64, @floatFromInt(d.pen.*)) / 9 * (4.3 / d.sx) * d.sx + 0.5);
        for (0..n + 1) |i| {
            const p = d.point(a.add(delta.mul(device.real(i) / device.real(n))));
            try d.out.print("    \\special{{bk}}%\n    \\special{{ar {d} {d} {d} {d} 0.0 6.2832}}%\n", .{ try integer(p.x), try integer(p.y), radius, radius });
        }
    } else {
        const count: usize = @intFromFloat(std.math.clamp(dist / (2 * o.dash) + 1, 2, 100000));
        const space = (dist - device.real(count) * o.dash) / device.real(count - 1);
        var last: f64 = 0;
        for (0..count - 1) |i| {
            const start = device.real(i) * (o.dash + space) / dist;
            const end = start + o.dash / dist;
            try line(d, a.add(delta.mul(start)), a.add(delta.mul(end)));
            last = end + space / dist;
        }
        try line(d, a.add(delta.mul(last)), b);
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
        try fixed(out, center.x / 1000, 3);
        try out.writeAll("in\\lower");
        try fixed(out, center.y / 1000, 3);
        try out.writeAll("in\\hbox{\\lower");
        try fixed(out, 0.2 - half * 0.6, 2);
        try out.writeAll("em\\hbox to 0pt{");
        if (t.just != .left) try out.writeAll("\\hss ");
        try out.writeAll(if (t.missing) "(null)" else t.value);
        if (t.just != .right) try out.writeAll("\\hss");
        try out.writeAll("}}}%\n");
    }
}
fn shape(d: Device, o: Object) !void {
    const out = d.out;
    const center = d.point(o.center);
    if (o.kind == .troff) {
        const command = o.labels[0].value;
        if (!std.mem.startsWith(u8, command, ".ps")) return;
        const arg = std.mem.trimStart(u8, command[3..], " \t");
        var n: usize = if (arg.len > 0 and (arg[0] == '-' or arg[0] == '+')) 1 else 0;
        while (n < arg.len and std.ascii.isDigit(arg[n])) n += 1;
        d.pen.* = std.fmt.parseInt(i32, arg[0..n], 10) catch {
            std.debug.print("Malformed .ps command: {s}\n", .{command});
            return;
        };
        try out.print("    \\special{{pn {d}}}%\n", .{d.pen.*});
        return;
    }
    const path = o.kind == .line or o.kind == .spline or o.kind == .arrow;
    if (path) try labels(d, o);
    if (o.fill) |v| try out.writeAll(if (v < 0.05) "    \\special{bk}%\n" else if (v > 0.95) "    \\special{wh}%\n" else "    \\special{sh}%\n");
    try head(d, o, false);
    if (!o.invis) switch (o.kind) {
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
            const rx = try integer(o.size.x * d.sx / 2 + 0.5);
            const ry = if (o.kind == .circle) rx else 0 -% try integer(0.5 + o.size.y * d.sy / 2);
            try out.print("    \\special{{ar {d} {d} {d} {d} 0.0 6.2832}}%\n", .{ try integer(center.x), try integer(center.y), rx, ry });
        },
        .arc => {
            const a = o.path[0].sub(o.center);
            const b = o.path[1].sub(o.center);
            const radius = try integer(d.sx * @sqrt(a.x * a.x + a.y * a.y) + 0.5);
            try out.print("    \\special{{ar {d} {d} {d} {d} ", .{ try integer(center.x), try integer(center.y), radius, radius });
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
pub fn render(out: *Writer, drawing: *const layout.Layout, opts: []const u8, pen: *i32) !void {
    const d = Device.init(out, drawing, opts, pen);
    try out.writeAll(
        \\\catcode`@=11
        \\\expandafter\ifx\csname graph\endcsname\relax \alloc@4\box\chardef\insc@unt\graph\fi
        \\\catcode`@=12
        \\\setbox\graph=\vtop{%
        \\  \baselineskip=0pt \lineskip=0pt \lineskiplimit=0pt
        \\  \vbox to0pt{\hbox{%
        \\
    );
    try out.print("    \\special{{pn {d}}}%\n", .{pen.*});
    for (drawing.objects.items) |o| try shape(d, o);
    try out.writeAll("    \\kern ");
    try fixed(out, d.width / 1000, 3);
    try out.writeAll("in\n  }\\vss}%\n  \\kern ");
    try fixed(out, d.height / 1000, 3);
    try out.writeAll("in\n}\n");
}
