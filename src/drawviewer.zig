const std = @import("std");
const Io = std.Io;
const d = @import("draw.zig");
const mem = @import("memdraw.zig");
const window = @import("window.zig");
const Menu = @import("viewmenu.zig").Menu;
const Font = @import("font.zig").Font;
pub fn run(io: Io, a: std.mem.Allocator, env: *const std.process.Environ.Map, title: []const u8, comptime interval: ?i32, app: anytype) !u8 {
    const dims = try window.initialSize(io, a, env);
    var win: window.Window = undefined;
    try win.openResizable(io, a, env, title, dims.w, dims.h);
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
        if (interval != null and now >= tick) {
            tick = now + interval.?;
            dirty = true;
        }
        if (dirty) {
            try app.draw(screen, &font);
            if (menu) |popup| try popup.draw(screen, &font, 0);
            try win.present(screen);
            dirty = false;
        }
        if (interval != null and !try win.waitEvent(@intCast(tick - now))) continue;
        switch (try win.event()) {
            .close => return 0,
            .expose => try win.present(screen),
            .ignored => if (win.takeResize()) |s| {
                const next = try mem.Image.init(a, d.Rect(0, 0, s.w, s.h), d.XRGB32);
                screen.deinit();
                screen = next;
                if (@hasDecl(@TypeOf(app.*), "resize")) app.resize();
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
                } else if (@hasDecl(@TypeOf(app.*), "mouse")) {
                    dirty = app.mouse(screen.r, p, m.buttons);
                }
            },
            else => {},
        }
    }
}
