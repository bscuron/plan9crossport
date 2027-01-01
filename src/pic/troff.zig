const std = @import("std");
const layout = @import("layout.zig");
const device = @import("device.zig");
const Device = device.Device;
const fixed = device.fixed;
const P = layout.P;
const Object = layout.Object;
const Str = []const u8;
const Writer = std.Io.Writer;
fn number(out: *Writer, v: f64) !void {
    var buf: [600]u8 = undefined;
    if (std.math.signbit(v)) try out.writeByte('-');
    try out.writeAll(try (@import("../floatfmt.zig").Format{ .printf = true }).render(&buf, @abs(v)));
}
fn move(d: Device, p: P) !void {
    const q = d.point(p);
    if (@abs(q.x) >= 0.0005) try d.out.print("\\h'{f}i'", .{fixed(q.x)});
    if (@abs(q.y) >= 0.0005) try d.out.print("\\v'{f}i'", .{fixed(q.y)});
}
fn line(d: Device, a: P, b: P) !void {
    try move(d, a);
    const delta = d.point(b).sub(d.point(a));
    try d.out.print("\\D'l{f}i {f}i'\n.sp -1\n", .{ fixed(delta.x), fixed(delta.y) });
}
fn segment(d: Device, o: Object, a: P, b: P) !void {
    const step = b.sub(a);
    const dist = @sqrt(step.x * step.x + step.y * step.y);
    if (o.dash <= 0 or (!o.dot and dist <= 2 * o.dash)) return line(d, a, b);
    if (o.dot) {
        const n: usize = @intFromFloat(@min(100000, dist / o.dash + 0.5));
        if (n == 0) return;
        for (0..n + 1) |i| {
            try move(d, a.add(step.mul(device.real(i) / device.real(n))));
            try d.out.writeAll("\\&\\f1\\h'-.1m'\\v'.03m'\\s-3.\\s+3\\fP\n.sp -1\n");
        }
    } else {
        const n: usize = @intFromFloat(@min(100000, dist / (2 * o.dash) + 1));
        const space = (dist - device.real(n) * o.dash) / device.real(n - 1);
        for (0..n) |i| {
            const x = device.real(i) * (o.dash + space);
            try line(d, a.add(step.mul(x / dist)), if (i == n - 1) b else a.add(step.mul((x + o.dash) / dist)));
        }
    }
}
fn arrow(d: Device, o: Object, end: bool) !void {
    const a = device.Arrow.from(o, end) orelse return;
    var i = o.head_count;
    while (i > 0) {
        i -= 1;
        try line(d, a.wing(o.head_size, device.real(i) / device.real(o.head_count - 1)), a.tip);
    }
}
fn primitive(d: Device, o: Object, previous: P) !void {
    const out = d.out;
    if (o.kind == .move) return;
    if (o.kind == .troff) return out.print("{s}\n", .{o.labels[0].value});
    const a = o.center.sub(o.size.mul(0.5));
    const b = o.center.add(o.size.mul(0.5));
    const left = P{ .x = a.x, .y = o.center.y };
    const initial = switch (o.kind) {
        .box => a,
        .circle, .ellipse => left,
        .arc => o.center,
        .line, .spline, .arrow => o.path[0],
        else => o.center,
    };
    if (o.fill) |shade| {
        try move(d, if (o.kind == .box or o.kind == .arc) initial else previous);
        try out.writeAll("\\X'BeginObject ");
        try number(out, shade);
        try out.writeAll(" setgray'\n.sp -1\n");
    }
    try arrow(d, o, false);
    if (!o.invis or o.fill != null) switch (o.kind) {
        .box => {
            const corners = [_]P{ a, .{ .x = a.x, .y = b.y }, b, .{ .x = b.x, .y = a.y } };
            for (0..4) |i| {
                const k = if (o.dash > 0) 4 - i else i;
                try segment(d, o, corners[k % 4], corners[(if (o.dash > 0) k - 1 else k + 1) % 4]);
            }
        },
        .circle, .ellipse => {
            try move(d, left);
            if (o.kind == .circle) try out.print("\\D'c{f}i'\n.sp -1\n", .{fixed(o.size.x * d.sx)}) else try out.print("\\D'e{f}i {f}i'\n.sp -1\n", .{ fixed(o.size.x * d.sx), fixed(o.size.y * d.sy) });
        },
        .arc => {
            try move(d, o.path[0]);
            const p = o.center.sub(o.path[0]);
            const q = o.path[1].sub(o.center);
            try out.print("\\D'a{f}i {f}i {f}i {f}i'\n.sp -1\n", .{ fixed(p.x * d.sx), fixed(-p.y * d.sy), fixed(q.x * d.sx), fixed(-q.y * d.sy) });
        },
        .line, .arrow => for (o.path[1..], 0..) |pt, i| try segment(d, o, o.path[i], pt),
        .spline => {
            try move(d, o.path[0]);
            try out.writeAll("\\D'~");
            for (o.path[1..], 0..) |p, i| {
                const v = p.sub(o.path[i]);
                try out.print(" {f}i {f}i", .{ fixed(v.x * d.sx), fixed(-v.y * d.sy) });
            }
            try out.writeAll("'\n.sp -1\n");
        },
        else => {},
    };
    try arrow(d, o, true);
    if (o.fill) |shade| {
        try move(d, initial);
        try out.writeAll("\\X'EndObject gsave eofill grestore ");
        try number(out, if (o.invis) shade else 0);
        try out.print(" setgray {s}'\n.sp -1\n", .{if (o.invis) "" else "stroke"});
    }
    if (o.kind == .text and o.invis) return;
    for (o.labels, 0..) |t, i| {
        if (t.missing) continue;
        const half = @as(i64, @intCast(o.labels.len)) - 1 - 2 * @as(i64, @intCast(i)) + t.offset;
        try move(d, o.center);
        try out.writeAll("\\v'.2m'");
        if (half != 0) {
            try out.print("\\v'{s}{d}u*\\n(.vu/2u'", .{ if (half > 0) "-" else "", @abs(half) });
        }
        if (t.just != .left) {
            const delim: Str = if (std.mem.findScalar(u8, t.value, '\'') != null) "\\(ts" else "'";
            try out.print("\\h{s}-\\w{s}{s}{s}u{s}{s}", .{ delim, delim, t.value, delim, if (t.just == .right) "" else "/2u", delim });
        }
        try out.print("{s}\n.sp -1\n", .{t.value});
    }
}
pub fn render(d: Device, drawing: *layout.Layout, params: Str, ending: Str, n: usize) !void {
    const out = d.out;
    const b = drawing.bounds;
    try out.writeAll("...");
    for ([_]f64{ b.lo.x, b.lo.y, b.hi.x, b.hi.y }) |v| {
        try out.writeByte(' ');
        try number(out, v);
    }
    try out.print("\n... {f}i {f}i {f}i {f}i\n.nr 00 \\n(.u\n.nf\n.PS {f}i {f}i {s}\n.lf {d}\n", .{ fixed(d.point(b.lo).x), fixed(d.height), fixed(d.width), fixed(d.point(b.hi).y), fixed(d.height), fixed(d.width), params, n });
    var previous = d.origin;
    for (drawing.objects.items) |o| {
        try primitive(d, o, previous);
        previous = switch (o.kind) {
            .box, .block, .move => o.exit,
            .circle, .ellipse => .{ .x = o.size.x / 2, .y = o.center.y },
            else => o.center,
        };
    }
    if (std.mem.findScalar(u8, ending, 'F') == null) try out.print(".sp 1+{f}i\n", .{fixed(d.height)});
    try out.print("{s}\n.if \\n(00 .fi\n", .{ending});
}
