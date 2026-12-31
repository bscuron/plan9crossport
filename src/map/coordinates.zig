const std = @import("std");
const pi = std.math.pi;
pub const rad: f64 = pi / 180.0;

fn wrap(degrees: f64) f64 {
    const d = @rem(degrees, 360);
    return if (d >= 180) d - 360 else if (d < -180) d + 360 else d;
}

pub const Coordinate = struct {
    angle: f64,
    sin: f64,
    cos: f64,

    pub fn radians(angle: f64) Coordinate {
        return .{ .angle = angle, .sin = @sin(angle), .cos = @cos(angle) };
    }
    pub fn degrees(d: f64) Coordinate {
        const value = wrap(d);
        if (@abs(value) == 90) return .{ .angle = value * rad, .sin = value / 90, .cos = 0 };
        return radians(value * rad);
    }
};

pub const Place = struct {
    lat: Coordinate,
    lon: Coordinate,

    pub fn degrees(lat: f64, lon: f64) Place {
        const latitude = wrap(lat);
        if (@abs(latitude) > 90)
            return .{ .lat = .degrees(std.math.copysign(@as(f64, 180), latitude) - latitude), .lon = .degrees(lon - 180) };
        return .{ .lat = .degrees(latitude), .lon = .degrees(lon) };
    }
};

pub const Orientation = struct {
    pole: Place,
    twist: f64,

    pub fn init(lat: f64, lon: f64, theta: f64) Orientation {
        const latitude = wrap(lat);
        if (@abs(latitude) > 90) return init(std.math.copysign(@as(f64, 180), latitude) - latitude, lon - 180, theta - 180);
        return .{ .pole = .degrees(latitude, lon), .twist = wrap(theta) * rad };
    }

    pub fn inverse(o: Orientation) Orientation {
        return .{ .pole = .{ .lat = o.pole.lat, .lon = .degrees(180 - o.twist / rad) }, .twist = wrap(180 - o.pole.lon.angle / rad) * rad };
    }

    pub fn rotate(o: Orientation, g: Place) Place {
        var latitude = g.lat;
        var longitude: f64 = undefined;
        if (o.pole.lat.sin == 1) {
            if (o.pole.lon.angle + o.twist == 0) return g;
            longitude = g.lon.angle - (o.pole.lon.angle + o.twist);
        } else {
            const p = o.pole.lat;
            const lon = if (o.pole.lon.angle == 0) g.lon else Coordinate.radians(g.lon.angle - o.pole.lon.angle);
            const s = std.math.clamp(p.sin * g.lat.sin + p.cos * g.lat.cos * lon.cos, -1, 1);
            const c = @sqrt(1 - s * s);
            latitude = .{ .sin = s, .cos = c, .angle = std.math.atan2(s, c) };
            longitude = std.math.atan2(g.lat.cos * lon.sin, -(p.cos * g.lat.sin - p.sin * g.lat.cos * lon.cos)) - o.twist;
        }
        var result = Coordinate.radians(longitude);
        if (longitude > pi) longitude -= 2 * pi else if (longitude < -pi) longitude += 2 * pi;
        result.angle = longitude;
        return .{ .lat = latitude, .lon = result };
    }
};

test "rotating geographic coordinates and inverting the orientation" {
    const o = Orientation.init(40, 74, 35);
    const p = Place.degrees(-15, 20);
    const q = o.inverse().rotate(o.rotate(p));
    try std.testing.expectApproxEqAbs(p.lat.angle, q.lat.angle, 1e-12);
    try std.testing.expectApproxEqAbs(p.lon.angle, q.lon.angle, 1e-12);
}

test "latlon follows the opposite meridian across either pole" {
    try std.testing.expectEqual(Place.degrees(68, -150), Place.degrees(112, 30));
    try std.testing.expectEqual(Place.degrees(-75, 105), Place.degrees(-465, -75));
}
