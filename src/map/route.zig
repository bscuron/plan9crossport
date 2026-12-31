const std = @import("std");
const coord = @import("coordinates.zig");
const Orientation = coord.Orientation;
const Place = coord.Place;
const rad = coord.rad;

pub fn run(argv: []const [:0]const u8, out: *std.Io.Writer) !u8 {
    var args = argv;
    var track = false;
    var direction: f64 = -90;
    while (args.len > 0 and args[0].len >= 2 and args[0][0] == '-') {
        const flag = args[0];
        args = args[1..];
        if (std.mem.eql(u8, flag, "--")) break;
        for (flag[1..]) |c| switch (c) {
            'i' => direction = 90,
            't' => track = true,
            else => return 1,
        };
    }
    if (args.len < 4) {
        try out.writeAll("use route [-t] [-i] lat lon lat lon\n");
        return 1;
    }
    var values: [4]f64 = undefined;
    for (&values, args[0..4]) |*v, s| {
        v.* = @import("../atof.zig").atof(s);
        if (!std.math.isFinite(v.*)) return 1;
    }
    const a = Place.degrees(values[0], values[1]);
    const b = Place.degrees(values[2], values[3]);
    // Make the first point the pole, rotate the second onto the meridian,
    // then recover the pole of the great circle through both points.
    const lon = Orientation.init(values[0], values[1], 0).rotate(b).lon.angle / rad;
    const pole = Orientation.init(values[0], values[1], lon).inverse().rotate(.degrees(0, direction));
    const pn = pole.lat.angle / rad;
    const pw = pole.lon.angle / rad;
    var orientation = Orientation.init(pn, pw, 0);
    var theta = (orientation.rotate(a).lon.angle / rad + orientation.rotate(b).lon.angle / rad) / 2;
    orientation = Orientation.init(pn, pw, theta);
    if (@abs(orientation.rotate(a).lon.angle - orientation.rotate(b).lon.angle) > std.math.pi) {
        theta += if (theta < 0) @as(f64, 180) else -180;
        orientation = Orientation.init(pn, pw, theta);
    }
    const from = orientation.rotate(a).lon.angle / rad;
    const to = orientation.rotate(b).lon.angle / rad;
    const distance = @abs(to - from);
    if (track) {
        const n: usize = @intFromFloat(1 + distance / 0.2);
        const inverse = orientation.inverse();
        for (0..n + 1) |i| {
            const x = from + @as(f64, @floatFromInt(i)) * (to - from) / @as(f64, @floatFromInt(n));
            const p = inverse.rotate(.degrees(0, x));
            try out.print("{d:.6} {d:.6}\n", .{ p.lat.angle / rad, p.lon.angle / rad });
        }
        try out.writeAll("\"\n");
    } else {
        const margin = 0.3 * distance;
        try out.print("-o {d:.4} {d:.4} {d:.4} -w {d:.2} {d:.2} {d:.2} {d:.2} \n", .{ pn, pw, theta, -margin, margin, -2 * margin, 2 * margin });
    }
    // The Plan 9 main wrapper exits 1 even on success.
    return 1;
}

test "route orientation and short track" {
    var buf: [256]u8 = undefined;
    var out = std.Io.Writer.fixed(&buf);
    try std.testing.expectEqual(1, try run(&.{ "40", "74", "35", "118" }, &out));
    try std.testing.expectEqualStrings("-o -49.6173 83.4108 169.7420 -w -10.47 10.47 -20.94 20.94 \n", out.buffered());
    out.end = 0;
    try std.testing.expectEqual(1, try run(&.{ "40N", "74W", "35N", "118W" }, &out));
    try std.testing.expectEqualStrings("-o -49.6173 83.4108 169.7420 -w -10.47 10.47 -20.94 20.94 \n", out.buffered());
    out.end = 0;
    try std.testing.expectEqual(1, try run(&.{ "-t", "40", "74", "40.1", "74.1" }, &out));
    try std.testing.expectEqualStrings("40.000000 74.000000\n40.100000 74.100000\n\"\n", out.buffered());
}
