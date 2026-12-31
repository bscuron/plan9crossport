// Win32 reports monitor work areas in signed screen coordinates. The menu
// and rubber-band selection use coordinates relative to rio's background.
const std = @import("std");

pub const Rect = extern struct {
    left: i32,
    top: i32,
    right: i32,
    bottom: i32,

    pub fn relative(r: Rect, origin: Rect) Rect {
        return .{ .left = r.left - origin.left, .top = r.top - origin.top, .right = r.right - origin.left, .bottom = r.bottom - origin.top };
    }

    pub fn contains(r: Rect, x: i32, y: i32) bool {
        return x >= r.left and x < r.right and y >= r.top and y < r.bottom;
    }

    pub fn tile(r: Rect, n: i32, i: i32) ?Rect {
        var cols: i32 = 1;
        while (cols * cols < n) cols += 1;
        const rows = @divTrunc(n + cols - 1, cols);
        const dx = @divTrunc(r.right - r.left, cols);
        const dy = @divTrunc(r.bottom - r.top, rows);
        if (dx < 66 or dy < 50) return null;
        const x = r.left + @mod(i, cols) * dx;
        const y = r.top + @divTrunc(i, cols) * dy;
        return .{ .left = x + 1, .top = y + 1, .right = x + dx - 1, .bottom = y + dy - 1 };
    }
};

pub fn bounds(areas: []const Rect) Rect {
    var r = areas[0];
    for (areas[1..]) |a| {
        r.left = @min(r.left, a.left);
        r.top = @min(r.top, a.top);
        r.right = @max(r.right, a.right);
        r.bottom = @max(r.bottom, a.bottom);
    }
    return r;
}

// Choose the display with the largest intersection. A window completely
// outside all work areas (e.g. after unplugging a monitor) goes to the nearest.
pub fn nearest(areas: []const Rect, rect: Rect) usize {
    var index: usize = 0;
    var distance: i64 = std.math.maxInt(i64);
    for (areas, 0..) |a, i| {
        const dx: i64 = @min(a.right, rect.right) - @max(a.left, rect.left);
        const dy: i64 = @min(a.bottom, rect.bottom) - @max(a.top, rect.top);
        const score = if (dx > 0 and dy > 0) -dx * dy else @min(dx, 0) * @min(dx, 0) + @min(dy, 0) * @min(dy, 0);
        if (score < distance) {
            index = i;
            distance = score;
        }
    }
    return index;
}

test "rio virtual coordinates include left and upper screens and exclude taskbars" {
    const areas = [_]Rect{
        .{ .left = 0, .top = 0, .right = 1920, .bottom = 1040 },
        .{ .left = -1600, .top = 140, .right = 0, .bottom = 1000 },
        .{ .left = 100, .top = -1024, .right = 1380, .bottom = -40 },
    };
    const host = bounds(&areas);
    try std.testing.expectEqual(Rect{ .left = -1600, .top = -1024, .right = 1920, .bottom = 1040 }, host);
    try std.testing.expectEqual(Rect{ .left = 0, .top = 1164, .right = 1600, .bottom = 2024 }, areas[1].relative(host));
    try std.testing.expect(!areas[0].contains(32, 1060));
    try std.testing.expectEqual(1, nearest(&areas, .{ .left = -400, .top = 300, .right = 90, .bottom = 650 }));
    try std.testing.expectEqual(2, nearest(&areas, .{ .left = 300, .top = -1900, .right = 450, .bottom = -1400 }));
    try std.testing.expectEqual(Rect{ .left = -799, .top = 141, .right = -1, .bottom = 999 }, areas[1].tile(2, 1).?);
}
