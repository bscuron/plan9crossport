const std = @import("std");
const Io = std.Io;
const d = @import("draw.zig");
const mem = @import("memdraw.zig");
const window = @import("window.zig");
const Font = @import("font.zig").Font;

// Both programs use libdraw's emenuhit with a single "exit" item.
const ExitMenu = struct {
    text: d.Rectangle,
    selected: bool = true,

    fn open(win: *window.Window, r: d.Rectangle, p: d.Point, font: *Font) !ExitMenu {
        const width = try font.stringWidth("exit");
        const height = font.height + 2;
        const x = std.math.clamp(p.x - @divTrunc(width, 2), 4, @max(4, r.max.x - 4 - width));
        const y = std.math.clamp(p.y - @divTrunc(font.height, 2), 4, @max(4, r.max.y - 4 - height));
        const text = d.Rect(x, y, x + width, y + height);
        win.warp(d.divpt(d.addpt(text.min, text.max), 2));
        return .{ .text = text };
    }

    fn draw(m: ExitMenu, screen: mem.Image, font: *Font) !void {
        const back = mem.composite(0xaaffaaff, 0xffffffff, 0x3f, .SoverD);
        const item = d.insetrect(m.text, -2);
        var border = d.insetrect(m.text, -4);
        if (!d.rectclip(&border, screen.r)) return;
        var y = border.min.y;
        while (y < border.max.y) : (y += 1) {
            var x = border.min.x;
            while (x < border.max.x) : (x += 1) {
                const p = d.Pt(x, y);
                screen.put(p, if (!d.ptinrect(p, item)) 0x88cc88 else if (m.selected) 0x448844 else back >> 8);
            }
        }
        var p = m.text.min;
        for ("exit") |c| {
            const g = try font.glyph(c) orelse continue;
            g.render(screen, p, screen.r, if (m.selected) back else 0xff);
            p.x += g.advance;
        }
    }
};

pub fn run(io: Io, a: std.mem.Allocator, env: *const std.process.Environ.Map, title: []const u8, comptime interval: ?i32, app: anytype) !u8 {
    const dims = try window.initialSize(io, a, env);
    var win: window.Window = undefined;
    try win.openResizable(io, a, env, title, dims.w, dims.h);
    defer win.close();
    var screen = try mem.Image.init(a, d.Rect(0, 0, dims.w, dims.h), d.XRGB32);
    defer screen.deinit();
    var font = try Font.open(io, a, "*default*");
    defer font.deinit();
    var menu: ?ExitMenu = null;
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
            if (menu) |popup| try popup.draw(screen, &font);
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
                    popup.selected = d.ptinrect(p, d.insetrect(popup.text, 4));
                    dirty = old != popup.selected;
                    if (m.buttons & 4 == 0) {
                        if (m.buttons == 0 and popup.selected) return 0;
                        menu = null;
                        dirty = true;
                    }
                } else if (m.buttons & 4 != 0) {
                    menu = try ExitMenu.open(&win, screen.r, p, &font);
                    dirty = true;
                } else if (@hasDecl(@TypeOf(app.*), "mouse")) {
                    dirty = app.mouse(screen.r, p, m.buttons);
                }
            },
            else => {},
        }
    }
}
