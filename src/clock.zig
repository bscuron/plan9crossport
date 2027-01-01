const std = @import("std");
const Io = std.Io;
const d = @import("draw.zig");
const mem = @import("memdraw.zig");
const window = @import("window.zig");
const Menu = @import("viewmenu.zig").Menu;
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

pub fn run(io: Io, a: std.mem.Allocator, env: *const std.process.Environ.Map) !u8 {
    const dims = try window.initialSize(io, a, env);
    var win: window.Window = undefined;
    try win.openResizable(io, a, env, "clock", dims.w, dims.h);
    defer win.close();
    var screen = try mem.Image.init(a, d.Rect(0, 0, dims.w, dims.h), d.XRGB32);
    defer screen.deinit();
    var font = try Font.open(io, a, "*default*");
    defer font.deinit();
    var menu: ?Menu = null;
    var dirty = true;
    var tick = Io.Timestamp.now(io, .awake).toMilliseconds();
    while (true) {
        const now = Io.Timestamp.now(io, .awake).toMilliseconds();
        if (now >= tick) {
            tick = now + 30000;
            dirty = true;
        }
        if (dirty) {
            const tm = calendar.localtime(io, env.get("timezone"), Io.Timestamp.now(io, .real).toSeconds());
            try redraw(screen, tm.hour, tm.min);
            if (menu) |popup| try popup.draw(screen, &font, 0);
            try win.present(screen);
            dirty = false;
        }
        if (!try win.waitEvent(@intCast(tick - now))) continue;
        switch (try win.event()) {
            .close => return 0,
            .expose => try win.present(screen),
            .ignored => if (win.takeResize()) |s| {
                const next = try mem.Image.init(a, d.Rect(0, 0, s.w, s.h), d.XRGB32);
                screen.deinit();
                screen = next;
                menu = null;
                dirty = true;
            },
            .mouse => |m| {
                const p = d.Pt(m.x, m.y);
                if (menu) |*popup| {
                    const old = popup.selected;
                    popup.hit(p);
                    dirty = old != popup.selected;
                    if (m.buttons & 4 == 0) {
                        if (m.buttons == 0 and popup.selected != null) return 0;
                        menu = null;
                        dirty = true;
                    }
                } else if (m.buttons & 4 != 0) {
                    menu = Menu.open(screen, p, 4, 0, 0, &.{"exit"}, &font);
                    dirty = true;
                }
            },
            else => {},
        }
    }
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
