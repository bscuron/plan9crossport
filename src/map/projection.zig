const std = @import("std");
const coords = @import("coordinates.zig");
const Place = coords.Place;
const Coord = coords.Coordinate;
const rad = coords.rad;
const pi: f64 = std.math.pi;

pub const Kind = enum {
    aitoff,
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
    gnomonic,
    lambert,
    laue,
    mercator,
    mollweide,
    newyorker,
    orthographic,
    perspective,
    polyconic,
    rectangular,
    simpleconic,
    sinusoidal,
    sp_mercator,
    stereographic,
    trapezoidal,

    pub fn params(kind: Kind) usize {
        return switch (kind) {
            .bicentric, .bonne, .conic, .cylequalarea, .elliptic, .fisheye, .gall, .newyorker, .perspective, .rectangular => 1,
            .lambert, .simpleconic, .trapezoidal => 2,
            else => 0,
        };
    }

    pub fn cut(kind: Kind) bool {
        return switch (kind) {
            .azequalarea, .azequidistant, .bicentric, .fisheye, .gnomonic, .laue, .newyorker, .orthographic, .perspective, .stereographic => false,
            else => true,
        };
    }
    pub fn poles(kind: Kind) u2 {
        return switch (kind) {
            .azequalarea, .azequidistant, .newyorker => 1,
            .cylequalarea, .gall, .mercator, .rectangular, .simpleconic, .sp_mercator, .trapezoidal => 3,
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
    a: Coord = .degrees(0),
    b: Coord = .degrees(0),

    pub fn init(kind: Kind, p: f64, q: f64) !Projection {
        const proj = Projection{ .kind = kind, .p = p, .a = .degrees(p), .b = .degrees(q) };
        switch (kind) {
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
            .orthographic, .gnomonic => 0,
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
