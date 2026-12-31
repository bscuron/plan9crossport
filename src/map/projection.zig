const std = @import("std");
const conformal = @import("conformal.zig");
const coords = @import("coordinates.zig");
const Place = coords.Place;
const Coord = coords.Coordinate;
const rad = coords.rad;
const pi: f64 = std.math.pi;

pub const Kind = enum {
    aitoff,
    albers,
    azequalarea,
    azequidistant,
    bicentric,
    bonne,
    conic,
    cylequalarea,
    cylindrical,
    elliptic,
    fisheye,
    gall,
    gilbert,
    globular,
    gnomonic,
    guyou,
    hex,
    harrison,
    homing,
    lagrange,
    lambert,
    laue,
    lune,
    mecca,
    mercator,
    mollweide,
    newyorker,
    orthographic,
    perspective,
    polyconic,
    rectangular,
    simpleconic,
    sinusoidal,
    sp_albers,
    sp_mercator,
    square,
    stereographic,
    tetra,
    vandergrinten,
    trapezoidal,

    pub fn params(kind: Kind) usize {
        return switch (kind) {
            .bicentric, .bonne, .conic, .cylequalarea, .elliptic, .fisheye, .gall, .homing, .mecca, .newyorker, .perspective, .rectangular => 1,
            .albers, .sp_albers, .harrison, .lune, .lambert, .simpleconic, .trapezoidal => 2,
            else => 0,
        };
    }

    pub fn cut(kind: Kind) bool {
        return switch (kind) {
            .guyou, .hex, .tetra, .azequalarea, .azequidistant, .bicentric, .fisheye, .gnomonic, .harrison, .homing, .lune, .laue, .newyorker, .orthographic, .perspective, .stereographic => false,
            else => true,
        };
    }
    pub fn poles(kind: Kind) u2 {
        return switch (kind) {
            .azequalarea, .azequidistant => 1,
            .albers, .sp_albers, .homing, .mecca, .cylequalarea, .gall, .mercator, .rectangular, .simpleconic, .sp_mercator, .trapezoidal => 3,
            else => 0,
        };
    }
};

pub const Point = struct {
    x: f64,
    y: f64,
    back: bool = false,

    fn polar(r: f64, t: Coord) Point {
        return .{ .x = -r * t.sin, .y = -r * t.cos };
    }
};

pub const Projection = struct {
    kind: Kind,
    p: f64 = 0,
    q: f64 = 0,
    a: Coord = .degrees(0),
    b: Coord = .degrees(0),

    pub fn init(kind: Kind, p: f64, q: f64) !Projection {
        const proj = Projection{ .kind = kind, .p = p, .q = q, .a = .degrees(p), .b = .degrees(q) };
        switch (kind) {
            .albers, .sp_albers => {
                if (p > q) return init(kind, q, p);
                if (q - p < 1) {
                    if (p > 89) return init(.azequalarea, 0, 0);
                    return error.InvalidProjection;
                }
                if (@abs(p + q) < 1) return init(.cylequalarea, p, 0);
            },
            .harrison => if (p < 1.001 or 1 + p * proj.b.cos < @sqrt(p * p - 1)) return error.InvalidProjection,
            .homing, .mecca => if (@abs(p) > 80) return error.InvalidProjection,
            .bicentric, .elliptic => if (@abs(p) > 89) return error.InvalidProjection,
            .fisheye => if (p < 0.1) return error.InvalidProjection,
            .cylequalarea => if (p > 89) return error.InvalidProjection,
            .gall => if (@abs(p) > 80) return error.InvalidProjection,
            .rectangular => if (proj.a.cos < 0.1) return error.InvalidProjection,
            .perspective => if (@abs(p - 1) < 0.0001) return error.InvalidProjection,
            .lambert => {
                if (@abs(p) > @abs(q)) return init(kind, q, p);
                if (@abs(p + q) < 0.1) return init(.mercator, 0, 0);
                if (@abs(p - q) < 0.1) return init(.stereographic, 0, 0);
                if (@abs(p) > 89.5 or @abs(q) > 89.5) return error.InvalidProjection;
            },
            .simpleconic => if (@abs(proj.a.angle + proj.b.angle) < 0.01) return init(.rectangular, p, 0),
            .trapezoidal => if (@abs(@abs(p) - @abs(q)) < 0.1) return init(.rectangular, p, 0),
            else => {},
        }
        return proj;
    }

    pub fn limb(self: Projection) ?f64 {
        return switch (self.kind) {
            .orthographic, .gnomonic, .harrison, .homing, .mecca => 0,
            .perspective => if (self.p >= 1000 or @abs(self.p) < 0.01) 0 else std.math.asin(if (@abs(self.p) <= 1) self.p else 1 / self.p) / rad,
            else => null,
        };
    }

    pub fn project(self: Projection, g: Place) ?Point {
        const lat = g.lat.angle;
        const lon = g.lon.angle;
        const s = g.lat.sin;
        const c = g.lat.cos;
        const a = self.a;
        const b = self.b;
        const p = self.p;
        switch (self.kind) {
            .guyou, .square => return conformal.square(g, self.kind == .guyou),
            .hex => return conformal.hex(g),
            .tetra => return conformal.tetra(g),
            .albers, .sp_albers => {
                const e2: f64 = if (self.kind == .albers) 0 else 0.006768657997;
                const s1 = a.sin * albersNum(a.sin, e2);
                const s2 = b.sin * albersNum(b.sin, e2);
                const n = (a.cos * a.cos / (1 - e2 * a.sin * a.sin) - b.cos * b.cos / (1 - e2 * b.sin * b.sin)) / (2 * (1 - e2) * (s2 - s1));
                const r1 = a.cos / (n * @sqrt(1 - e2 * a.sin * a.sin));
                const radius = @sqrt(r1 * r1 + 2 * (1 - e2) * (s1 - s * albersNum(s, e2)) / n);
                return .polar(if (a.angle < 0 and b.cos > a.cos) -radius else radius, .radians(n * lon));
            },
            .globular => return twoCircles(-2 * lon / pi, 2 * lat / pi, c, s),
            .vandergrinten => {
                const t = 2 * lat / pi;
                const v = if (@abs(t) >= 1) 1 else @abs(t) / (1 + @sqrt(1 - t * t));
                const z = 2 * v / (1 + v);
                var pt = twoCircles(-lon / pi, v, @sqrt(1 - z * z), z);
                if (t < 0) pt.y = -pt.y;
                return pt;
            },
            .harrison => {
                const y = -c * g.lon.cos;
                const d = p * b.cos + b.sin * y - b.cos * s;
                if (d < 0.01 or p * s < 1) return null;
                const t = (1 + p * b.cos) / d;
                const x = -t * c * g.lon.sin;
                const yy = t * y * b.cos + (p - t * (p - s)) * b.sin;
                if (x * x + yy * yy > 16) return null;
                return .{ .x = x, .y = yy, .back = t < 0 };
            },
            .homing, .mecca => {
                var az: Coord = undefined;
                var distance: Coord = undefined;
                if (c < 0.0001) {
                    az = .radians(pi / 2 + lat - lon);
                    distance = .radians(@abs(reduceAngle(lat - a.angle)));
                } else {
                    const cos = std.math.clamp(a.sin * s + a.cos * c * g.lon.cos, -1, 1);
                    const sin = @sqrt(1 - cos * cos);
                    distance = .{ .sin = sin, .cos = cos, .angle = std.math.atan2(sin, cos) };
                    az = if (@abs(sin) < 0.001) .degrees(0) else .{ .sin = std.math.clamp(a.cos * g.lon.sin / sin, -1, 1), .cos = std.math.clamp((a.sin - cos * s) / (sin * c), -1, 1), .angle = 0 };
                }
                if (self.kind == .homing) return .{ .x = -distance.angle * az.sin, .y = -distance.angle * az.cos, .back = g.lon.cos < 0 };
                const y = if (@abs(az.sin) < 0.02) -az.cos * distance.sin / a.cos else -lon * az.cos / az.sin;
                if (@abs(y) > 2) return null;
                return .{ .x = -lon, .y = y, .back = distance.cos < 0 };
            },
            .lagrange => {
                const r = @sqrt(c / (1 + @abs(s)));
                const x = r * @cos(lon / 2);
                const y = -r * @sin(lon / 2);
                const z = divide(x - 1, y, x + 1, y);
                return .{ .x = z.y, .y = if (lat < 0) z.x else -z.x };
            },
            .lune => {
                if (lat < a.angle - 0.0001) return null;
                const z = Point.polar(c * (1 + a.sin) / ((1 + s) * a.cos), g.lon);
                const w1 = complexPower(1 + z.x, z.y, self.q / 180);
                const w2 = complexPower(1 - z.x, -z.y, self.q / 180);
                return divide(w1.x - w2.x, w1.y - w2.y, w1.x + w2.x, w1.y + w2.y);
            },
            .rectangular => return .{ .x = -a.cos * lon, .y = lat },
            .cylequalarea => return .{ .x = -a.cos * a.cos * lon, .y = s },
            .cylindrical => return if (@abs(lat) > 80 * rad) null else .{ .x = -lon, .y = s / c },
            .sinusoidal => return .{ .x = -lon * c, .y = lat },
            .mercator, .sp_mercator => {
                if (@abs(lat) > 80 * rad) return null;
                const ecc = 0.08227185422;
                var y = 0.5 * @log((1 + s) / (1 - s));
                if (self.kind == .sp_mercator) y += 0.5 * ecc * @log((1 - ecc * s) / (1 + ecc * s));
                return .{ .x = -lon, .y = y };
            },
            .azequalarea => return .polar(@sqrt(1 - s), g.lon),
            .azequidistant => return .polar(pi / 2 - lat, g.lon),
            .orthographic => return .{ .x = -c * g.lon.sin, .y = -c * g.lon.cos, .back = lat < 0 },
            .gnomonic, .stereographic, .perspective => {
                const v: f64 = switch (self.kind) {
                    .gnomonic => 0,
                    .stereographic => -1,
                    else => p,
                };
                if (v >= 1000) return (Projection{ .kind = .orthographic }).project(g);
                if (v <= 1.0001 and @abs(s) <= v + 0.01) return null;
                const r = c * (v - 1) / (v - s);
                if (r > 4) return null;
                var point = Point.polar(r, g.lon);
                point.back = s < if (@abs(v) > 1) 1 / v else v;
                return point;
            },
            .aitoff => {
                const half = Place{ .lat = g.lat, .lon = .radians(lon / 2) };
                const t = coords.Orientation.init(0, 0, 0).rotate(half);
                var pt = Point.polar(@sqrt(1 - t.lat.sin), t.lon);
                pt.x *= 2;
                return pt;
            },
            .gilbert => {
                const y = std.math.clamp(@tan(lat / 2), -1, 1);
                return .{ .x = -@sin(lon / 2) * @sqrt(1 - y * y), .y = y };
            },
            .mollweide => {
                var z = lat;
                if (@abs(z) < 89.9 * rad) for (0..50) |_| {
                    const w = (2 * z + @sin(2 * z) - pi * s) / (2 + 2 * @cos(2 * z));
                    z -= w;
                    if (@abs(w) < 0.00001) break;
                };
                return .{ .x = -(2 / pi) * @cos(z) * lon, .y = @sin(z) };
            },
            .gall => {
                const h = @cos(a.angle / 2);
                return .{ .x = -a.cos / (2 * h * h) * lon, .y = if (@abs(s) < 0.1) @tan(lat / 2) else (1 - c) / s };
            },
            .newyorker => {
                const r = pi / 2 - lat;
                if (r >= 0.001 and r < a.angle) return null;
                return .polar(if (r < 0.001) 0 else @log(r / a.angle), g.lon);
            },
            .fisheye => {
                const u = @sin(pi / 4 - lat / 2) / p;
                if (@abs(u) > 0.97) return null;
                return .polar(@tan(std.math.asin(u)), g.lon);
            },
            .laue => {
                if (lat < pi / 4 + 0.0001) return null;
                const r = @tan(pi - 2 * lat);
                return if (r > 3) null else .polar(r, g.lon);
            },
            .bicentric => {
                if (g.lon.cos <= 0.01 or c <= 0.01) return null;
                const x = -a.cos * g.lon.sin / g.lon.cos;
                const y = s / (c * g.lon.cos);
                return .{ .x = x, .y = y, .back = x * x + y * y > 9 };
            },
            .elliptic => {
                if (@abs(p) < 1) return .polar(pi / 2 - lat, g.lon);
                const r1 = std.math.acos(c * (g.lon.cos * a.cos - g.lon.sin * a.sin));
                const r2 = std.math.acos(c * (g.lon.cos * a.cos + g.lon.sin * a.sin));
                const x = -(r1 * r1 - r2 * r2) / (4 * a.angle);
                const y = @sqrt(@max(0, (r1 * r1 + r2 * r2) / 2 - a.angle * a.angle - x * x));
                return .{ .x = x, .y = if (lat < 0) -y else y };
            },
            .bonne => {
                if (@abs(a.angle) < 0.01) return .{ .x = -lon * c, .y = lat };
                const r = a.cos / a.sin + a.angle - lat;
                const alpha = if (r >= 0.001) lon * c / r else if (@abs(a.cos) < 1e-10) lon else if (c == 0) 0 else lon / (1 + a.cos * a.cos * a.cos / c / 3);
                return .polar(r, .radians(alpha));
            },
            .polyconic => {
                if (@abs(lat) > 0.01) return .{ .x = -c / s * @sin(lon * s), .y = lat + c / s * (1 - @cos(lon * s)) };
                const l2 = lon * lon;
                const t2 = lat * lat;
                return .{ .x = -lon * (1 - t2 * (3 + l2) / 6), .y = lat * (1 + l2 / 2 * (1 - (8 + l2) * t2 / 12)) };
            },
            .conic => {
                if (@abs(p) < 0.1) return (Projection{ .kind = .cylindrical }).project(g);
                if (@abs(lat - a.angle) > 80 * rad) return null;
                const r = a.cos / a.sin - @tan(lat - a.angle);
                var point = Point.polar(r, .radians(lon * a.sin));
                point.back = r > 3;
                return point;
            },
            .simpleconic => {
                const close = @abs(a.angle - b.angle) < 0.01;
                const factor = if (close) a.sin / a.angle else (b.cos - a.cos) / (a.angle - b.angle);
                const r = if (close) a.cos / a.sin + a.angle else ((a.cos + b.cos) / factor + b.angle + a.angle) / 2;
                return .polar(r - lat, .radians(factor * lon));
            },
            .trapezoidal => {
                const k = (b.cos - a.cos) / (a.angle - b.angle);
                const y = -b.angle - b.cos / k + lat;
                return .{ .x = y * k * lon, .y = y };
            },
            .lambert => {
                if (lat < -80 * rad) return null;
                const k = 2 * @log(b.cos / a.cos) / @log((1 + a.sin) * (1 - b.sin) / ((1 - a.sin) * (1 + b.sin)));
                const r = if (lat > 89 * rad) 0 else a.cos * @exp(0.5 * k * @log((1 + a.sin) * (1 - s) / ((1 - a.sin) * (1 + s))));
                return .polar(if (b.angle < 0) -r else r, .radians(k * lon));
            },
        }
    }
};

test "map projections handle the central meridian and visible hemispheres" {
    const merc = try Projection.init(.mercator, 0, 0);
    const point = merc.project(.degrees(45, 0)).?;
    try std.testing.expectApproxEqAbs(@as(f64, 0.881373587019543), point.y, 1e-12);
    try std.testing.expect(merc.project(.degrees(81, 0)) == null);
    const ortho = try Projection.init(.orthographic, 0, 0);
    try std.testing.expect(ortho.project(.degrees(-10, 20)).?.back);
    try std.testing.expect(!ortho.project(.degrees(10, 20)).?.back);
}

fn reduceAngle(x: f64) f64 {
    return if (x > pi) x - 2 * pi else if (x < -pi) x + 2 * pi else x;
}

fn complexPower(x: f64, y: f64, p: f64) Point {
    const t = p * std.math.atan2(y, x);
    const r = std.math.pow(f64, std.math.hypot(x, y), p);
    return .{ .x = r * @cos(t), .y = r * @sin(t) };
}

fn divide(x: f64, y: f64, u: f64, v: f64) Point {
    if (@abs(u) < @abs(v)) return divide(y, -x, v, -u);
    const ratio = v / u;
    const den = u + ratio * v;
    return .{ .x = (x + ratio * y) / den, .y = (y - ratio * x) / den };
}

fn albersNum(s: f64, e2: f64) f64 {
    const t = e2 * s * s;
    return 1 + t * (2.0 / 3.0 + t * (3.0 / 5.0 + t * (4.0 / 7.0 + t * 5 / 9)));
}

// Intersect a circular meridian centered on the x-axis with a parallel
// centered on the y-axis. Use the local expansion near either axis.
fn twoCircles(m: f64, p: f64, u: f64, v: f64) Point {
    if (m > 0) {
        var z = twoCircles(-m, p, u, v);
        z.x = -z.x;
        return z;
    }
    if (p < 0) {
        var z = twoCircles(m, -p, u, -v);
        z.y = -z.y;
        return z;
    }
    if (p < 0.01) return .{ .x = m, .y = p + (v - p) * (m / u) * (m / u) };
    if (m > -0.01) return .{ .x = m - m * p * p, .y = p };
    const b = if (p >= 1) 1 else if (p > 0.99) 0.5 * (p + 1 + u * u / (1 - p)) else 0.5 * (p * p - u * u - v * v) / (p - v);
    const a = 0.5 * (m - 1 / m);
    const t = m * m - p * p + 2 * (b * p - a * m);
    const bb = b * b;
    const aa = 1 + a * a / bb;
    const ab = -2 * a + a * t / bb;
    const ac = t * t / (4 * bb) - m * m + 2 * a * m;
    const disc = ab * ab - 4 * aa * ac;
    const x = if (disc < 0) 0 else (-ab - @sqrt(disc)) / (2 * aa);
    return .{ .x = x, .y = (x * a + t / 2) / b };
}
