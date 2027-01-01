const std = @import("std");
const Io = std.Io;
const d = @import("draw.zig");
const mem = @import("memdraw.zig");
const Font = @import("font.zig").Font;
const calendar = @import("calendar.zig");

fn circle(c: d.Point, radius: i32, degrees: i32) d.Point {
    const angle = @as(f64, @floatFromInt(degrees)) * std.math.pi / 180;
    const r: f64 = @floatFromInt(radius);
    return d.Pt(@intFromFloat(@as(f64, @floatFromInt(c.x)) + @cos(angle) * r), @intFromFloat(@as(f64, @floatFromInt(c.y)) - @sin(angle) * r));
}

fn redraw(screen: mem.Image, hour: i32, minute: i32) !void {
    const c = d.divpt(d.addpt(screen.r.min, screen.r.max), 2);
    const radius = @divTrunc(@min(d.Dx(screen.r), d.Dy(screen.r)), 2) - 8;
    // allocimagemix uses a GREY8 mask for true-colour displays.
    screen.fill(mem.composite(0xaaffffff, 0xffffffff, 0x3f, .SoverD));
    var ink = try mem.Image.init(screen.a, d.Rect(0, 0, 1, 1), d.CMAP8);
    defer ink.deinit();
    ink.repl = true;
    ink.clipr = d.Rect(-0x3fffffff, -0x3fffffff, 0x3fffffff, 0x3fffffff);
    ink.fill(0x0000ffff);
    for (0..12) |i| {
        try mem.memellipse(screen, circle(c, radius, @intCast(i * 30)), 2, 2, -1, ink, d.ZP, .SoverD);
    }
    ink.fill(0x0000bbff);
    try mem.memline(screen, c, circle(c, @divTrunc(radius * 3, 4), 90 - minute * 6), 0, 0, 1, ink, d.ZP, .SoverD);
    ink.fill(0x000055ff);
    const hour_ticks = hour * 5 + @divTrunc(minute, 12);
    try mem.memline(screen, c, circle(c, @divTrunc(radius, 2), 90 - hour_ticks * 6), 0, 0, 1, ink, d.ZP, .SoverD);
}

const Clock = struct {
    io: Io,
    timezone: ?[]const u8,

    pub fn draw(self: Clock, screen: mem.Image, _: *Font) !void {
        const tm = calendar.localtime(self.io, self.timezone, Io.Timestamp.now(self.io, .real).toSeconds());
        try redraw(screen, tm.hour, tm.min);
    }
};

pub fn run(io: Io, a: std.mem.Allocator, env: *const std.process.Environ.Map) !u8 {
    const clock = Clock{ .io = io, .timezone = env.get("timezone") };
    return @import("drawviewer.zig").run(io, a, env, "clock", 30000, &clock);
}

test "clock advances the hour hand every twelve minutes" {
    var im = try mem.Image.init(std.testing.allocator, d.Rect(0, 0, 216, 216), d.XRGB32);
    defer im.deinit();
    try redraw(im, 3, 11);
    try std.testing.expectEqual(@as(u32, 0x000055ff), im.rgba(d.Pt(150, 108)));
    try redraw(im, 3, 12);
    try std.testing.expectEqual(@as(u32, 0x000055ff), im.rgba(d.Pt(150, 112)));
    try std.testing.expectEqual(@as(u32, 0x0000ffff), im.rgba(d.Pt(108, 8)));
    try std.testing.expectEqual(@as(u32, 0xeaffffff), im.rgba(d.Pt(0, 0)));
}
