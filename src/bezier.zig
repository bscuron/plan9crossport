// Integer subdivision and spline interpolation from libdraw/bezier.c.
const std = @import("std");
const draw = @import("draw.zig");
const Point = draw.Point;
const Pt = draw.Pt;
const div = draw.divpt;
const Allocator = std.mem.Allocator;
const List = std.ArrayList(Point);

// libdraw uses 32-bit Point arithmetic, including for dot products.
fn add(a: Point, b: Point) Point {
    return Pt(a.x +% b.x, a.y +% b.y);
}
fn sub(a: Point, b: Point) Point {
    return Pt(a.x -% b.x, a.y -% b.y);
}
fn mul(a: Point, n: i32) Point {
    return Pt(a.x *% n, a.y *% n);
}
fn dot(a: Point, b: Point) i32 {
    return a.x *% b.x +% a.y *% b.y;
}
fn distanceSquared(control: Point, start: Point, end: Point) i32 {
    const p = sub(control, start);
    const line = sub(end, start);
    const num = dot(p, line);
    if (num <= 0) return dot(p, p);
    const den = dot(line, line);
    const delta = sub(if (num >= den) line else div(mul(line, num), den), p);
    return dot(delta, delta);
}

// Leave the last vertex for the next segment. A flat piece contributes
// both intermediate controls, even when integer rounding repeats a point.
fn subdivide(a: Allocator, out: *List, controls: [4]Point, scale: i32) Allocator.Error!void {
    var q: [4]Point = undefined;
    for (controls, 0..) |point, i| q[i] = div(point, scale);
    if (distanceSquared(q[1], q[0], q[3]) <= 1 and distanceSquared(q[2], q[0], q[3]) <= 1) {
        try out.appendSlice(a, q[0..3]);
        return;
    }
    // Keep fractional precision through four subdivisions before rounding.
    const reset = scale > 1 << 12;
    const p = if (reset) q else controls;
    const next = if (reset) 8 else scale * 8;
    const ab = add(p[0], p[1]);
    const bc = add(p[1], p[2]);
    const cd = add(p[2], p[3]);
    const abc = add(ab, bc);
    const bcd = add(bc, cd);
    const mid = add(abc, bcd);
    try subdivide(a, out, .{ mul(p[0], 8), mul(ab, 4), mul(abc, 2), mid }, next);
    try subdivide(a, out, .{ mid, mul(bcd, 2), mul(cd, 4), mul(p[3], 8) }, next);
}

pub fn bezierpts(a: Allocator, controls: [4]Point) ![]Point {
    var out: List = .empty;
    errdefer out.deinit(a);
    try subdivide(a, &out, controls, 1);
    try out.append(a, controls[3]);
    return out.toOwnedSlice(a);
}

fn midpoint(p: Point, q: Point) Point {
    return div(add(p, q), 2);
}
fn near(center: Point, neighbor: Point, endpoint: bool) Point {
    const weight: i32 = if (endpoint) 2 else 5;
    return div(add(mul(center, weight), neighbor), weight + 1);
}

pub fn bezsplinepts(a: Allocator, points: []const Point) ![]Point {
    var out: List = .empty;
    errdefer out.deinit(a);
    if (points.len < 3) return &.{};
    const last = points.len - 1;
    const periodic = draw.eqpt(points[0], points[last]);
    // Periodic curves begin half way along the closing edge.
    var start = if (periodic) midpoint(points[last - 1], points[0]) else points[0];
    for (@as(usize, if (periodic) 0 else 1)..last) |i| {
        const prev = points[if (i == 0) last - 1 else i - 1];
        const p = points[i];
        const next = points[i + 1];
        const final = !periodic and i + 1 == last;
        const end = if (final) next else midpoint(p, next);
        try subdivide(a, &out, .{ start, near(p, prev, !periodic and i == 1), near(p, next, final), end }, 1);
        start = end;
    }
    try out.append(a, start);
    return out.toOwnedSlice(a);
}

test "libdraw spline vertices at open, periodic and rescaled boundaries" {
    const t = std.testing;
    // FNV over successive x and y coordinates from pinned bezsplinepts.
    const cases = [_]struct { count: usize, hash: u32 }{
        .{ .count = 0, .hash = 0x811c9dc5 },   .{ .count = 13, .hash = 0x1964395c },
        .{ .count = 34, .hash = 0x64a290a4 },  .{ .count = 34, .hash = 0x2fc51133 },
        .{ .count = 178, .hash = 0x5a0b896c }, .{ .count = 25, .hash = 0x6768b814 },
    };
    for (cases, 0..) |case, j| {
        var points: [10]Point = undefined;
        const n: usize = switch (j) {
            0 => 2,
            1 => 3,
            5 => 10,
            else => 5,
        };
        for (points[0..n], 0..) |*p, index| {
            const i: i32 = @intCast(index);
            p.* = Pt(@mod(i * i * 79 + 17, 137) - 31, @mod(i * 109 + 2, 147) - 25);
            if (j == 4) p.* = mul(p.*, 27);
            if (j == 5) p.* = Pt(i * i - 41, -55);
        }
        if (j == 2) points[n - 1] = points[0];
        const vertices = try bezsplinepts(t.allocator, points[0..n]);
        defer t.allocator.free(vertices);
        try t.expectEqual(case.count, vertices.len);
        var hash: u32 = 2166136261;
        for (vertices) |p| {
            hash = (hash ^ @as(u32, @bitCast(p.x))) *% 16777619;
            hash = (hash ^ @as(u32, @bitCast(p.y))) *% 16777619;
        }
        try t.expectEqual(case.hash, hash);
    }
}
