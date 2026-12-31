// The four polyhedral and square maps share the first-kind complex elliptic
// integral used by libmap/elco2.c (Bulirsch, Numerische Mathematik 7, 1965).
const std = @import("std");
const coord = @import("coordinates.zig");
const Place = coord.Place;
const Coord = coord.Coordinate;
const Orientation = coord.Orientation;
const Point = @import("projection.zig").Point;
const pi: f64 = std.math.pi;
const root3: f64 = @sqrt(3.0);
const root2: f64 = @sqrt(2.0);

const Complex = struct {
    x: f64,
    y: f64,

    fn div(z: Complex, w: Complex) Complex {
        if (@abs(w.x) < @abs(w.y)) {
            const t = w.x / w.y;
            const d = w.y + t * w.x;
            return .{ .x = (z.y + t * z.x) / d, .y = (t * z.y - z.x) / d };
        }
        const t = w.y / w.x;
        const d = w.x + t * w.y;
        return .{ .x = (z.x + t * z.y) / d, .y = (z.y - t * z.x) / d };
    }
    fn square(z: Complex) Complex {
        return .{ .x = z.x * z.x - z.y * z.y, .y = 2 * z.x * z.y };
    }
    fn root(z: Complex) Complex {
        const r = std.math.hypot(z.x, z.y);
        if (r == 0) return .{ .x = 0, .y = 0 };
        const t = @sqrt((r + @abs(z.x)) / 2);
        if (z.x > 0) return .{ .x = t, .y = z.y / (2 * t) };
        const b = if (z.y < 0) -t else t;
        return .{ .x = z.y / (2 * b), .y = b };
    }
    fn rootAbs(z: Complex) Complex {
        const r = @sqrt(z.x * z.x + z.y * z.y);
        if (r == 0) return .{ .x = 0, .y = 0 };
        const a = @sqrt((r + @abs(z.x)) / 2);
        return .{ .x = a, .y = z.y / (2 * a) };
    }
    fn cubert(z: Complex) Complex {
        const angle = std.math.atan2(z.y, z.x) / 3;
        const r = std.math.cbrt(std.math.hypot(z.x, z.y));
        return .{ .x = r * @cos(angle), .y = r * @sin(angle) };
    }
    fn norm(z: Complex) f64 {
        return @min(1e38, z.x * z.x + z.y * z.y);
    }
};

fn integral(z: Complex, complement: f64) Complex {
    const sign: f64 = if (z.y > 0) 1 else if (z.y < 0) -1 else 0;
    var x = z.x;
    var y = @abs(z.y);
    var kc = complement;
    var k = 1 - kc * kc;
    const sq = (Complex{ .x = x, .y = y }).square();
    var denom = Complex{ .x = 1 + sq.x, .y = sq.y };
    const re = (Complex{ .x = 1 + kc * kc * sq.x, .y = kc * kc * sq.y }).div(denom).x;
    var dn = (Complex{ .x = re, .y = -k * x * y * 2 / denom.norm() }).rootAbs();
    if (re < 0) {
        const old = dn;
        dn = .{ .x = -old.y, .y = -old.x };
    }
    var m: f64 = 1;
    var f: f64 = 1;
    var mean: f64 = 1;
    for (0..13) |_| {
        mean = (kc + m) / 2;
        k *= f / (4 * mean * mean);
        denom = .{ .x = 1 + dn.x, .y = dn.y };
        const real = (Complex{ .x = kc + m * dn.x, .y = m * dn.y }).div(denom).x;
        dn = (Complex{ .x = real / mean, .y = k * dn.y * 2 / denom.norm() }).rootAbs();
        const xx = @abs(dn.x * x - dn.y * y);
        y = @abs(dn.x * y + dn.y * x);
        x = xx;
        k *= k;
        if (k <= 1e-6) break;
        kc = @sqrt(m * kc);
        f = mean * mean;
        m = mean;
    }
    x *= mean;
    y *= mean;
    denom = .{ .x = 1 + y, .y = -x };
    const a = (Complex{ .x = 1 - y, .y = x }).div(denom).x;
    const b = 2 * x / denom.norm();
    const theta = std.math.atan2(b, a);
    return .{ .x = (if (theta < 0) theta + pi else theta) / (2 * mean), .y = -@log(a * a + b * b) * sign / (4 * mean) };
}

fn stereo(g: Place) Complex {
    const r = g.lat.cos / (1 + g.lat.sin);
    return .{ .x = -r * g.lon.sin, .y = -r * g.lon.cos };
}

fn north(g: Place) Place {
    var p = g;
    p.lat.angle = @abs(p.lat.angle);
    p.lat.sin = @abs(p.lat.sin);
    return p;
}

fn squareMap(z: Complex, side: f64, kc: f64) Point {
    const den = Complex{ .x = z.x - 1, .y = z.y };
    if (den.norm() <= 1e-6) return .{ .x = side, .y = 0 };
    const w = (Complex{ .x = z.x + 1, .y = z.y }).div(den);
    const a = integral(.{ .x = @max(0, -(1 + root2) * w.x), .y = -(1 + root2) * w.y }, kc);
    return .{ .x = a.x, .y = a.y };
}

pub fn square(g: Place, guyou: bool) Point {
    const kc = 1 / (3 + 2 * root2);
    const side = 2 * integral(.{ .x = 1 + root2, .y = 0 }, kc).x;
    if (guyou) {
        const east = g.lon.angle < 0;
        const p = Orientation.init(0, if (east) -90 else 90, 0).rotate(g);
        var result = squareMap(stereo(p), side, kc);
        if (!east) result.x -= side;
        return result;
    }
    const p = north(g);
    if (p.lat.angle < 0.0001 and @abs(p.lon.angle) > pi - 0.0001) return .{ .x = if (p.lon.angle > 0) 0 else side, .y = -side / 2 };
    const z = stereo(p);
    const r = @sqrt(@sqrt(std.math.hypot(z.x, z.y)));
    const theta = std.math.atan2(z.x, -z.y) / 4;
    var result = squareMap(.{ .x = r * @sin(theta), .y = -r * @cos(theta) }, side, kc);
    if (g.lat.angle < 0) result.y = -side - result.y;
    return result;
}

fn hexMap(g: Place) Point {
    const t = 15 - 8 * root3;
    const kc = t * (1 - @sqrt(1 - 1 / (t * t)));
    const r = @sqrt(root3);
    const z = stereo(Orientation.init(90, 90, 0).rotate(g));
    const a = (Complex{ .x = 1 - z.x, .y = -z.y }).div(.{ .x = 1 + z.x, .y = z.y }).square();
    const b = (Complex{ .x = 1 + 3 * a.x, .y = 3 * a.y }).cubert();
    const c = (Complex{ .x = b.x - 1, .y = b.y }).root();
    const w = (Complex{ .x = r + c.x, .y = c.y }).div(.{ .x = r - c.x, .y = -c.y });
    const pt = integral(.{ .x = @abs(w.x) / @sqrt(kc), .y = w.y / @sqrt(kc) }, kc);
    return .{ .x = if (w.x < 0) 2 * integral(.{ .x = 1e15, .y = 0 }, kc).x - pt.x else pt.x, .y = pt.y };
}

pub fn hex(g: Place) Point {
    var p = north(g);
    const c = hexMap(.degrees(90, 0)).x;
    const d = hexMap(.{ .lat = .radians(0.0001), .lon = .degrees(0) }).x;
    if (p.lat.angle < 0.0001) {
        if (@abs(@abs(p.lon.angle) - pi) < 0.0001) return .{ .x = 3 * c - 2 * d, .y = 0 };
        if (@abs(@abs(p.lon.angle) - pi / 3) < 0.0001) return .{ .x = d, .y = if (p.lon.angle < 0) -(c - d) * root3 else (c - d) * root3 };
        p.lat = .radians(0.0001);
    }
    var pt = hexMap(p);
    if (g.lat.angle < 0) {
        const x: f64 = if (@abs(g.lon.angle) <= pi / 3) -1 else 0.5;
        const y: f64 = if (g.lon.angle < -pi / 3) -root3 / 2 else if (g.lon.angle > pi / 3) root3 / 2 else 0;
        const h = 2 * (x * (c + (c - d) * x - pt.x) + y * ((c - d) * y - pt.y));
        pt.x += h * x;
        pt.y += h * y;
    }
    return pt;
}

const rotations = [4][4][4]f64{
    .{ .{ 0, 0, 0, 0 }, .{ 90, 0, 90, -90 }, .{ 0, 45, -45, 150 }, .{ 0, -45, -135, 30 } },
    .{ .{ 90, 0, -90, 90 }, .{ 0, 0, 0, 0 }, .{ 0, 135, -135, -150 }, .{ 0, -135, -45, -30 } },
    .{ .{ 0, 45, 135, -30 }, .{ 0, 135, 45, -150 }, .{ 0, 0, 0, 0 }, .{ -90, 0, 180, 90 } },
    .{ .{ 0, -45, 45, -150 }, .{ 0, -135, 135, -30 }, .{ -90, 0, 0, 90 }, .{ 0, 0, 0, 0 } },
};

pub fn faces(g: Place) [2]usize {
    var dist: [4]f64 = undefined;
    for ([_]f64{ 0, 180, 90, -90 }, 0..) |lon, i| {
        const l = Coord.degrees(lon);
        const s = if (i < 2) 1 / root3 else -1 / root3;
        dist[i] = g.lat.sin * s + g.lat.cos * @sqrt(1 - s * s) * (g.lon.sin * l.sin + g.lon.cos * l.cos);
    }
    const i = std.mem.findMax(f64, &dist);
    dist[i] = -2;
    return .{ i, std.mem.findMax(f64, &dist) };
}

pub fn tetra(g: Place) Point {
    const pair = faces(g);
    const i = pair[0];
    const data = rotations[i][pair[1]];
    const p = Orientation.init(data[0], data[1], data[2]).rotate(g);
    var z = stereo(p);
    z.x = @max(z.x, 0.00001);
    const z2 = z.square();
    const z4 = z2.square();
    const u = 2 * root3 * z2.x;
    const v = 2 * root3 * z2.y;
    const s = (Complex{ .x = z4.x + u - 1, .y = z4.y + v }).div(.{ .x = z4.x - u - 1, .y = z4.y - v });
    const t = (Complex{ .x = s.x - 1, .y = s.y }).root();
    const scale = 2 * @sqrt(root3);
    const b = (Complex{ .x = scale * t.x, .y = scale * t.y }).div(.{ .x = root3 + 1 - s.x, .y = -s.y });
    const k = @sqrt(0.5 + 0.25 * root3);
    const f0 = integral(.{ .x = scale / (root3 - 1), .y = 0 }, @sqrt(0.5 - 0.25 * root3)).x;
    var pt = integral(.{ .x = @abs(b.x), .y = if (b.x < 0) -b.y else b.y }, k);
    if (b.x < 0) {
        pt.x = 2 * integral(.{ .x = 1e15, .y = 0 }, k).x - pt.x;
        pt.y = -pt.y;
    }
    const x = if (s.y >= 0) f0 - pt.y else f0 + pt.y;
    const y = if (s.y >= 0) pt.x else -pt.x;
    const post = Coord.degrees(data[3]);
    const dx = [_]f64{ 0, 0, -root3, root3 };
    const dy = [_]f64{ 0, 2, -1, -1 };
    return .{ .x = x * post.cos + y * post.sin + dx[i] * f0, .y = y * post.cos - x * post.sin + dy[i] * f0 };
}

test "square and Guyou use the correct branch of the elliptic integral" {
    const point = Place.degrees(10, 20);
    const rect = square(point, false);
    try std.testing.expectApproxEqAbs(@as(f64, 1.4771487376448), rect.x, 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, -1.5292412688469), rect.y, 1e-12);
    const guy = square(point, true);
    try std.testing.expectApproxEqAbs(@as(f64, -0.41859751787476), guy.x, 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, 0.2008098339703), guy.y, 1e-12);
}
