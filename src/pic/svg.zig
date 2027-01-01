const std = @import("std");
const layout = @import("layout.zig");
const device = @import("device.zig");
const Device = device.Device;
const fixed = device.fixed;
const P = layout.P;
const Object = layout.Object;
const Str = []const u8;
fn style(d: Device, o: Object, shade: bool, dashes: bool) !void {
    const out = d.out;
    try out.writeAll("\" fill=\"");
    if (shade and o.fill != null) {
        const n: u8 = @intFromFloat(@min(1, @max(0, o.fill.?)) * 255);
        try out.print("#{x:0>2}{x:0>2}{x:0>2}", .{ n, n, n });
    } else try out.writeAll("transparent");
    try out.print("\" stroke=\"{s}\"", .{if (shade and o.invis) "transparent" else "black"});
    if (dashes and o.dash > 0) {
        const gap = o.dash * d.sx;
        if (o.dot) try out.print(" stroke-dasharray=\"1, {f}\"", .{fixed(gap)}) else try out.print(" stroke-dasharray=\"{f}, {f}\"", .{ fixed(gap), fixed(gap) });
    }
    try out.writeAll("/>\n");
}
fn arrow(d: Device, o: Object, end: bool) !void {
    const a = device.Arrow.from(o, end) orelse return;
    const first = d.point(a.wing(o.head_size, 1));
    const tip = d.point(a.tip);
    const last = d.point(a.wing(o.head_size, 0));
    try d.out.print("<path d=\"M {f} {f} L {f} {f} L {f} {f}{s}\" fill=\"{s}\" stroke=\"black\"/>\n", .{ fixed(first.x), fixed(first.y), fixed(tip.x), fixed(tip.y), fixed(last.x), fixed(last.y), if (o.head_count > 2) " Z" else "", if (o.head_count > 3) "black" else if (o.head_count == 3) "white" else "transparent" });
}
fn escaped(out: *std.Io.Writer, s: Str) !void {
    for (s) |ch| switch (ch) {
        '&' => try out.writeAll("&amp;"),
        '<' => try out.writeAll("&lt;"),
        '>' => try out.writeAll("&gt;"),
        else => try out.writeByte(ch),
    };
}
fn primitive(d: Device, o: Object) !void {
    const out = d.out;
    const c = d.point(o.center);
    const rx = o.size.x * d.sx / 2;
    const ry = o.size.y * d.sy / 2;
    if (o.kind == .move) return;
    if (o.kind == .troff) {
        try out.print("{s}\n", .{o.labels[0].value});
        return;
    }
    try arrow(d, o, false);
    if (!o.invis or o.fill != null) switch (o.kind) {
        .box => {
            const a = d.point(o.center.sub(o.size.mul(0.5)));
            const b = d.point(o.center.add(o.size.mul(0.5)));
            try out.print("<path d=\"M {f} {f} V {f} H {f} V {f} Z", .{ fixed(a.x), fixed(a.y), fixed(b.y), fixed(b.x), fixed(a.y) });
            try style(d, o, false, true);
        },
        .circle => {
            try out.print("<circle cx=\"{f}\" cy=\"{f}\" r=\"{f}", .{ fixed(c.x), fixed(c.y), fixed(rx) });
            try style(d, o, true, false);
        },
        .ellipse => {
            try out.print("<ellipse cx=\"{f}\" cy=\"{f}\" rx=\"{f}\" ry=\"{f}", .{ fixed(c.x), fixed(c.y), fixed(rx), fixed(ry) });
            try style(d, o, true, false);
        },
        .arc => {
            const a = d.point(o.path[0]);
            const b = d.point(o.path[1]);
            try out.print("<path d=\"M {f} {f} A {f} {f} 0 0 0 {f} {f}", .{ fixed(a.x), fixed(a.y), fixed(o.arc_radius * d.sx), fixed(o.arc_radius * d.sy), fixed(b.x), fixed(b.y) });
            try style(d, o, true, false);
        },
        .line, .arrow => for (o.path[1..], 0..) |p, i| {
            const a = d.point(o.path[i]);
            const b = d.point(p);
            try out.print("<path d=\"M {f} {f} L {f} {f}", .{ fixed(a.x), fixed(a.y), fixed(b.x), fixed(b.y) });
            try style(d, o, false, true);
        },
        .spline => {
            const a = d.point(o.path[0]);
            try out.print("<path d=\"M {f} {f}", .{ fixed(a.x), fixed(a.y) });
            for (o.path[1..], 0..) |pt, i| {
                const p = d.point(o.path[i]);
                const mid = d.point(o.path[i].midpoint(pt));
                if (i == 0) try out.writeAll(" L") else try out.print(" Q {f} {f}", .{ fixed(p.x), fixed(p.y) });
                try out.print(" {f} {f}", .{ fixed(mid.x), fixed(mid.y) });
            }
            const b = d.point(o.path[o.path.len - 1]);
            try out.print(" L {f} {f}", .{ fixed(b.x), fixed(b.y) });
            try style(d, o, true, true);
        },
        else => {},
    };
    try arrow(d, o, true);
    if (o.kind == .text and o.invis) return;
    for (o.labels, 0..) |t, i| {
        if (t.missing) continue;
        const half = device.real(o.labels.len) - 1 - 2 * device.real(i) + device.real(t.offset);
        try out.print("<text x=\"{f}\" y=\"{f}\"", .{ fixed(c.x), fixed(c.y - (half - 0.4) * 12) });
        if (t.just != .left) try out.print(" text-anchor=\"{s}\"", .{if (t.just == .right) "end" else "middle"});
        try out.writeByte('>');
        try escaped(out, t.value);
        try out.writeAll("</text>\n");
    }
}
pub fn render(d: Device, objects: []const Object) !void {
    try d.out.print("<svg height=\"{f}\" width=\"{f}\"\n     xmlns=\"http://www.w3.org/2000/svg\">\n<g transform=\"translate(5 5)\">\n", .{ fixed(d.height + 10), fixed(d.width + 10) });
    for (objects) |o| try primitive(d, o);
    try d.out.writeAll("</g>\n</svg>\n");
}
