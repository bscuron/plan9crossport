// Popup menus for the tagged libdraw client. See libdraw/menuhit.c.
const std = @import("std");
const Display = @import("drawclient.zig");
const Image = Display.Image;
const draw = @import("draw.zig");
const Rect = draw.Rect;
const Pt = draw.Pt;
const R = draw.Rectangle;
const Menu = @This();
const Str = []const u8;

items: []const Str = &.{},
generator: ?struct { context: *anyopaque, get: *const fn (*anyopaque, usize) ?Str } = null,
last: usize = 0,

fn label(m: Menu, i: usize) ?Str {
    if (m.generator) |g| return g.get(g.context, i);
    return if (i < m.items.len) m.items[i] else null;
}

const margin = 4;
const border = 2;
pub const Layout = struct {
    box: R,
    text: R,
    track: R,
    row: i32,
    count: i32,
    shown: i32,
    offset: i32,

    pub fn init(bounds: R, at: draw.Point, height: i32, max_width: i32, count: i32, last: i32) Layout {
        const row = height + 2;
        const fit = @max(1, @divTrunc(draw.Dy(bounds) - 10, row));
        const scrolling = count > 25 or count > fit;
        const shown = if (scrolling) @min(20, fit) else count;
        const offset = std.math.clamp(last - @divTrunc(shown, 2), 0, count - shown);
        const width = max_width + @as(i32, if (scrolling) 18 else 0);
        const origin = draw.subpt(at, Pt(@divTrunc(width, 2), (last - offset) * row + @divTrunc(height, 2)));
        const r = draw.rectaddpt(draw.insetrect(Rect(0, 0, width, shown * row), -margin), origin);
        var delta = Pt(@min(0, bounds.max.x - r.max.x), @min(0, bounds.max.y - r.max.y));
        if (r.min.x < bounds.min.x) delta.x = bounds.min.x - r.min.x;
        if (r.min.y < bounds.min.y) delta.y = bounds.min.y - r.min.y;
        const box = draw.rectaddpt(r, delta);
        var text = draw.insetrect(box, margin);
        text.min.x = text.max.x - max_width;
        var track = draw.ZR;
        if (scrolling) {
            track = draw.insetrect(box, border);
            track.max.x = track.min.x + 14;
        }
        return .{ .box = box, .text = text, .track = track, .row = row, .count = count, .shown = shown, .offset = offset };
    }
    pub fn item(l: Layout, i: i32) R {
        var r = l.text;
        r.min.y += i * l.row;
        r.max.y = r.min.y + l.row;
        return draw.insetrect(r, border - margin);
    }
    pub fn select(l: Layout, p: draw.Point) ?i32 {
        // menusel insets the text rectangle again, even at the ends.
        const inner = draw.insetrect(l.text, margin);
        if (!draw.ptinrect(p, inner)) return null;
        return @divTrunc(p.y - inner.min.y, l.row);
    }
    fn scale(l: Layout, n: i32, den: i32) i32 {
        return @intCast(@divTrunc(@as(i64, draw.Dy(l.track)) * n, den));
    }
    pub fn thumb(l: Layout) R {
        var r = l.track;
        r.min.y += l.scale(l.offset, l.count);
        r.max.y = @max(r.min.y + 2, l.track.min.y + l.scale(l.offset + l.shown, l.count));
        return r;
    }
    pub fn scroll(l: *Layout, p: draw.Point) bool {
        if (!draw.ptinrect(p, l.track)) return false;
        const index: i32 = @intCast(@divTrunc(@as(i64, p.y - l.track.min.y) * l.count, draw.Dy(l.track)));
        const off = std.math.clamp(index - @divTrunc(l.shown, 2), 0, l.count - l.shown);
        if (off == l.offset) return false;
        l.offset = off;
        return true;
    }
};

const Colors = struct {
    background: Image,
    highlight: Image,
    edge: Image,
    owned: bool = true,

    fn green(d: *Display, chan: u32) !Colors {
        const back = try d.allocImageMix(chan, 0xaaffaaff, 0xffffffff);
        errdefer back.free() catch {};
        const high = try d.allocImage(Rect(0, 0, 1, 1), chan, true, 0x448844ff);
        errdefer high.free() catch {};
        const edge = try d.allocImage(Rect(0, 0, 1, 1), chan, true, 0x88cc88ff);
        return .{ .background = back, .highlight = high, .edge = edge };
    }
    fn deinit(c: Colors) void {
        if (!c.owned) return;
        c.edge.free() catch {};
        c.highlight.free() catch {};
        c.background.free() catch {};
    }
};

const Popup = struct {
    menu: *Menu,
    layout: Layout,
    dst: Image,
    font: *Display.TextFont,
    colors: Colors,
    ink: Image,
    save: Image,

    fn paintItem(p: *Popup, i: i32, selected: bool) !void {
        const l = p.layout;
        const area = l.item(i);
        if (selected) try p.save.genDraw(p.save.r, p.dst, area.min, null, draw.ZP, .SoverD);
        const s = p.menu.label(@intCast(l.offset + i)) orelse return error.MissingMenuItem;
        const width = (try p.font.measure(.{ .utf8 = s }, Display.TextFont.all)).x;
        const at = Pt(@divTrunc(l.text.min.x + l.text.max.x - width, 2), l.text.min.y + i * l.row);
        try p.dst.genDraw(area, if (selected) p.colors.highlight else p.colors.background, at, null, draw.ZP, .SoverD);
        _ = try p.font.string(p.dst, at, p.dst.clipr, s, .{ .image = if (selected) p.colors.background else p.ink, .point = at }, null, .SoverD);
    }
    fn paint(p: *Popup) !void {
        const l = p.layout;
        try p.dst.genDraw(draw.insetrect(l.text, border - margin), p.colors.background, draw.ZP, null, draw.ZP, .SoverD);
        for (0..@intCast(l.shown)) |i| try p.paintItem(@intCast(i), false);
        if (l.shown == l.count) return;
        try p.dst.genDraw(l.track, p.colors.background, draw.ZP, null, draw.ZP, .SoverD);
        const thumb = l.thumb();
        try p.dst.border(thumb, 1, p.colors.edge, draw.ZP, .SoverD);
        try p.dst.genDraw(draw.insetrect(thumb, 1), p.colors.highlight, draw.ZP, null, draw.ZP, .SoverD);
    }
    fn read(p: *Popup, current: *Display.Mouse) !void {
        try p.dst.display.flush();
        current.* = try p.dst.display.mouse();
    }
    fn track(p: *Popup, mask: u32, current: *Display.Mouse) !?i32 {
        const l = &p.layout;
        var selected: ?i32 = @as(i32, @intCast(p.menu.last)) - l.offset;
        try p.paintItem(selected.?, true);
        while (true) {
            try p.read(current);
            if (current.buttons & mask == 0) return selected;
            const next = l.select(current.xy);
            if (next != null and next == selected) continue;
            if (selected) |i| try p.dst.genDraw(l.item(i), p.save, p.save.r.min, null, draw.ZP, .SoverD);
            selected = next;
            if (next) |i| {
                try p.paintItem(i, true);
                continue;
            }
            while (!draw.ptinrect(current.xy, l.text) and current.buttons & mask != 0) {
                if (l.scroll(current.xy)) try p.paint();
                try p.read(current);
            }
            if (current.buttons & mask == 0) return null;
        }
    }
};

// Pass a screen to use a temporary layer. Otherwise save and restore
// the covered part of the destination. Cancellation keeps the last hit.
pub fn hit(m: *Menu, button: u2, current: *Display.Mouse, screen: *Image, font: *Display.TextFont, stack: ?Display.Screen) !?usize {
    if (button == 0) return error.BadButton;
    const d = screen.display;
    if (font.display != d or (stack != null and stack.?.display != d)) return error.DifferentDisplays;
    var width: i32 = 0;
    var count: usize = 0;
    while (m.label(count)) |s| : (count += 1) width = @max(width, (try font.measure(.{ .utf8 = s }, Display.TextFont.all)).x);
    if (count == 0) return null;
    if (m.last >= count) m.last = 0;
    const mask = @as(u32, 1) << (button - 1);
    if (current.buttons & mask == 0) return m.last;
    const l = Layout.init(screen.r, current.xy, font.font.height, width, std.math.cast(i32, count) orelse return error.TooLarge, @intCast(m.last));
    const clip = screen.clipr;
    try screen.replClipr(false, screen.r);
    defer {
        screen.replClipr(false, clip) catch {};
        d.flush() catch {};
    }
    const black = try d.constant(false);
    const colors = Colors.green(d, screen.chan) catch |err| switch (err) {
        error.ServerError => Colors{ .background = try d.constant(true), .highlight = black, .edge = black, .owned = false },
        else => return err,
    };
    defer colors.deinit();
    const save = try d.allocImage(l.item(0), screen.chan, false, 0);
    defer save.free() catch {};
    const overlay = if (stack) |s| s.allocWindow(l.box, .backup, 0xffffffff) catch |err| switch (err) {
        error.ServerError => null,
        else => return err,
    } else null;
    defer if (overlay) |im| im.free() catch {};
    const backup = if (overlay == null) try d.allocImage(l.box, screen.chan, false, 0) else null;
    defer if (backup) |im| im.free() catch {};
    if (backup) |im| try im.genDraw(l.box, screen.*, l.box.min, null, draw.ZP, .SoverD);
    defer if (backup) |im| screen.genDraw(l.box, im, l.box.min, null, draw.ZP, .SoverD) catch {};
    const dst = overlay orelse screen.*;
    var popup = Popup{
        .menu = m,
        .layout = l,
        .dst = dst,
        .font = font,
        .colors = colors,
        .ink = black,
        .save = save,
    };
    try dst.genDraw(l.box, colors.background, draw.ZP, null, draw.ZP, .SoverD);
    try dst.border(l.box, border, colors.edge, draw.ZP, .SoverD);
    const r = l.item(@as(i32, @intCast(m.last)) - l.offset);
    try d.moveTo(draw.divpt(draw.addpt(r.min, r.max), 2));
    try popup.paint();
    const row = try popup.track(mask, current) orelse return null;
    m.last = @intCast(popup.layout.offset + row);
    return m.last;
}

test "libdraw menu placement, inset hit testing and scroll limits" {
    const t = std.testing;
    const plain = Layout.init(Rect(0, 0, 210, 190), Pt(105, 90), 15, 45, 3, 1);
    try t.expectEqual(Rect(79, 62, 132, 121), plain.box);
    try t.expectEqual(draw.ZR, plain.track);
    try t.expectEqual(@as(?i32, null), plain.select(Pt(105, 69)));
    try t.expectEqual(@as(?i32, 0), plain.select(Pt(105, 70)));
    try t.expectEqual(@as(?i32, 2), plain.select(Pt(105, 108)));
    const large = Rect(-50, -20, 640, 600);
    try t.expectEqual(@as(i32, 25), Layout.init(large, draw.ZP, 15, 70, 25, 0).shown);
    var scrolled = Layout.init(large, Pt(639, 599), 15, 70, 26, 25);
    try t.expectEqual(@as(i32, 20), scrolled.shown);
    try t.expectEqual(@as(i32, 6), scrolled.offset);
    try t.expectEqual(large.max, scrolled.box.max);
    try t.expect(scrolled.scroll(scrolled.track.min));
    try t.expectEqual(@as(i32, 0), scrolled.offset);
    try t.expect(!scrolled.scroll(scrolled.track.max));
    const tiny = Layout.init(Rect(0, 0, 100, 80), draw.ZP, 15, 45, 1000, 0);
    try t.expectEqual(@as(i32, 2), draw.Dy(tiny.thumb()));
}
