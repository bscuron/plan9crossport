// rio uses X core fonts for its pop-up menus.
const std = @import("std");
const Window = @import("xwindow.zig");
const X = @import("xclient.zig");
const Str = []const u8;
const desktops = [_]Str{ "One", "Two", "Three", "Four", "Five", "Six", "Seven", "Eight", "Nine", "Ten", "Eleven", "Twelve" };
const hidden = @import("riohidden.zig");
const operations = [_]Str{ "New", "Reshape", "Move", "Delete", "Hide" };
pub const Action = enum { new, reshape, move, delete, hide, restore, desktop, version };
// WM_CLASS instances may use the entire XGetClassHint response.
pub const label_limit = 4096;
const text_limit = label_limit + 2 * ((label_limit + 253) / 254);
const Item = struct { label: Str, action: Action, id: u32 };
const defaults = [_]Str{ "lucm.latin1.9", "blit", "*-lucidatypewriter-bold-*-14-*-75-*", "*-lucidatypewriter-medium-*-12-*-75-*", "9x15bold", "fixed", "*" };

fn choose(q: X.Query, preferred: *?Str) !Str {
    for (0..defaults.len + 1) |i| {
        const pattern = if (i == 0) preferred.* orelse continue else defaults[i - 1];
        if (pattern.len > 1024) return error.BadFont;
        const r = try q.ask(49, &.{1 | (@as(u32, @intCast(pattern.len)) << 16)}, pattern);
        if (X.half(&r.msg, 8) == 0) {
            if (i == 0) {
                std.debug.print("rio: warning: can't load font {s}\n", .{pattern});
                preferred.* = null;
            }
            continue;
        }
        if (r.data.len == 0 or r.data[0] >= r.data.len) return error.BadFont;
        return r.data[1..][0..r.data[0]];
    }
    return error.BadFont;
}
// XTextWidth uses the default glyph for absent characters. An all-zero
// metric record (excluding attributes) marks a missing glyph, distinct
// from a glyph with ink but zero advance.
const Metrics = struct {
    first: u16,
    last: u16,
    fixed: u16,
    chars: Str,

    fn advance(m: Metrics, ch: usize) ?u16 {
        if (ch < m.first or ch > m.last) return null;
        if (m.chars.len == 0) return m.fixed;
        const offset = (ch - m.first) * 12;
        if (offset >= m.chars.len) return null;
        const glyph = m.chars[offset..][0..12];
        if (std.mem.allEqual(u8, glyph[0..10], 0)) return null;
        return @intCast(@max(0, X.signed(glyph, 4)));
    }
};

pub const Menu = struct {
    w: *Window,
    items: [operations.len + hidden.capacity]Item = undefined,
    n: usize = 0,
    selected: ?usize = null,
    draining: bool = false,
    drawn: bool = false,
    x: i32 = 0,
    y: i32 = 0,
    button: u8 = 0,
    width: u32 = 0,
    row: u32,
    ascent: u32,
    widths: [256]u16,
    last: *[2]usize,

    pub fn init(w: *Window, a: std.mem.Allocator, preferred: *?Str, last: *[2]usize) !Menu {
        const q = X.Query{ .w = w, .a = a };
        const name = try choose(q, preferred);
        try w.request(45, 0, &.{ w.id + 2, @intCast(name.len) }, name);
        const r = try q.ask(47, &.{w.id + 2}, "");
        if (r.data.len < 28) return error.BadFont;
        const ascent = X.signed(r.data, 20);
        const row = ascent + X.signed(r.data, 22) + 1;
        if (row < 2 or row > 1024 or ascent < 0) return error.BadFont;
        // QueryFont contains two bounding boxes, a property list, then
        // optional per-character metrics for proportional fonts.
        const metrics = 28 + @as(usize, X.half(r.data, 14)) * 8;
        const count = X.word(r.data, 24);
        if (metrics > r.data.len or count > (r.data.len - metrics) / 12) return error.BadFont;
        const font = Metrics{
            .first = X.half(r.data, 8),
            .last = X.half(r.data, 10),
            .fixed = X.half(&r.msg, 12),
            .chars = r.data[metrics..][0 .. count * 12],
        };
        const fallback = font.advance(X.half(r.data, 12)) orelse 0;
        var menu = Menu{ .w = w, .last = last, .ascent = @intCast(ascent), .row = @intCast(row), .widths = undefined };
        for (&menu.widths, 0..) |*advance, i| advance.* = font.advance(i) orelse fallback;
        try w.request(2, 0, &.{ w.id, 522 | (1 << 11), 0xe9ffe9, 0x88cc88, 1, 1 << 15 }, "");
        try w.request(12, 0, &.{ w.id, 16, 2 }, "");
        try w.request(55, 0, &.{ w.id + 1, w.id, 0x400c, 0, 0xe9ffe9, w.id + 2 }, "");
        try q.sync();
        return menu;
    }
    fn measure(menu: *Menu, item: *const Item) u32 {
        var total: u32 = 0;
        for (item.label) |ch| total += menu.widths[ch];
        return total;
    }
    pub fn add(menu: *Menu, label: Str, action: Action, id: u32) void {
        if (menu.n == menu.items.len or (menu.n + 1) * menu.row > 65535) return;
        const item = &menu.items[menu.n];
        // Labels are literals or snapshots kept until the menu closes.
        std.debug.assert(label.len <= label_limit);
        item.* = .{ .action = action, .id = id, .label = label };
        const width = menu.measure(item) + 4;
        if (width > 65535) return;
        menu.width = @max(menu.width, width);
        menu.n += 1;
    }
    pub fn start(menu: *Menu, button: u8, count: u8) void {
        menu.n = 0;
        menu.width = 0;
        menu.button = button;
        menu.selected = null;
        if (button == 2) {
            for (desktops[0..count], 0..) |label, id| menu.add(label, .desktop, @intCast(id));
        } else {
            for (operations, 0..) |label, i| menu.add(label, @fromBackingInt(@intCast(i)), 0);
        }
    }
    pub fn open(menu: *Menu, x: i32, y: i32) !void {
        if (menu.n == 0) return;
        const w = menu.w;
        const height: i32 = @intCast(menu.row * menu.n);
        const width: i32 = @intCast(menu.width);
        const index = @min(menu.last[menu.button - 2], menu.n - 1);
        const offset: i32 = @intCast(index * menu.row + menu.row / 2);
        const half = @divTrunc(width, 2);
        // menuhit fits the contents, excluding the window border.
        // The right and bottom edges take precedence for oversized menus.
        menu.x = @min(@max(0, x - half), @as(i32, w.root_width) - width);
        menu.y = @min(@max(0, y - offset), @as(i32, w.root_height) - height);
        if (menu.x + half != x or menu.y + offset != y) {
            const point = @as(u32, @intCast(@max(0, menu.x + half))) | (@as(u32, @intCast(@max(0, menu.y + offset))) << 16);
            try w.request(41, 0, &.{ 0, w.root, 0, 0, point }, "");
        }
        try w.request(12, 0, &.{ w.id, 79, @bitCast(menu.x), @bitCast(menu.y), menu.width, @intCast(height), 0 }, "");
        menu.selected = index;
        menu.drawn = false;
        try w.request(8, 0, &.{w.id}, "");
        // menuhit grabs the menu itself. An implicit client grab would
        // disappear if the client withdrew before the final release.
        try w.request(26, 0, &.{ w.id, 0x0101200c, 0, 0, 0 }, "");
    }
    pub fn expose(menu: *Menu) !void {
        if (menu.n == 0 or menu.draining) return;
        // menuhit draws on Expose, including the first one after mapping.
        // Keep the captured labels until the current grab ends.
        for (0..menu.n) |i| try menu.paint(i, menu.selected == i);
        menu.drawn = true;
    }
    fn paint(menu: *Menu, i: usize, highlight: bool) !void {
        const w = menu.w;
        const item = &menu.items[i];
        const fg: u32 = if (highlight) 0x448844 else 0xe9ffe9;
        const bg: u32 = if (highlight) 0xe9ffe9 else 0;
        const y: u32 = @intCast(menu.row * i);
        try w.request(56, 0, &.{ w.id + 1, 4, fg }, "");
        try w.request(70, 0, &.{ w.id, w.id + 1, y << 16, menu.width | (menu.row << 16) }, "");
        try w.request(56, 0, &.{ w.id + 1, 12, bg, fg }, "");
        var text: [text_limit]u8 = undefined;
        const data = polyText(&text, item.label);
        if (data.len > 0) try w.request(74, 0, &.{ w.id, w.id + 1, (menu.width - menu.measure(item)) / 2 | ((y + menu.ascent + 1) << 16) }, data);
    }
    fn polyText(text: []u8, bytes: Str) Str {
        // XDrawString uses PolyText8. Each run starts with a character
        // count (255 is reserved for font changes) and a signed delta.
        var used: usize = 0;
        var label = bytes;
        while (label.len != 0) {
            const n: usize = @min(label.len, 254);
            text[used] = @intCast(n);
            text[used + 1] = 0;
            @memcpy(text[used + 2 ..][0..n], label[0..n]);
            used += n + 2;
            label = label[n..];
        }
        return text[0..used];
    }
    pub fn hit(menu: *Menu, x: i32, y: i32) ?usize {
        const dx = x - menu.x - 2;
        const dy = y - menu.y - 2;
        if (dx < 0 or dx > @as(i32, @intCast(menu.width)) or dy < -3) return null;
        // Keep the current row until the pointer crosses three pixels
        // into its neighbor, in either direction and also at release.
        if (menu.selected) |i| {
            const row_y: i32 = @intCast(i * menu.row);
            if (dy >= row_y - 3 and dy < row_y + @as(i32, @intCast(menu.row)) + 3) return i;
        }
        const i: usize = @as(usize, @intCast(@max(0, dy))) / menu.row;
        return if (i < menu.n) i else null;
    }
    pub fn motion(menu: *Menu, x: i32, y: i32) !void {
        // menuhit ignores motion from the opening warp until Expose.
        if (!menu.drawn or menu.draining) return;
        const candidate = menu.hit(x, y);
        if (candidate == menu.selected) return;
        if (menu.selected) |i| try menu.paint(i, false);
        if (candidate) |i| try menu.paint(i, true);
        menu.selected = candidate;
    }
    pub fn release(menu: *Menu, button: u8, x: i32, y: i32, more: bool) !?Item {
        var choice: ?Item = null;
        if (!menu.draining) {
            if (button != menu.button) return null;
            if (menu.hit(x, y)) |i| {
                choice = menu.items[i];
                if (menu.items[i].action != .version) menu.last[button - 2] = i;
            }
        }
        // menuhit records the row before canceling a chord. ungrab then
        // waits for the final release with the original menu still up.
        if (more) {
            menu.draining = true;
            return null;
        }
        try menu.close();
        return choice;
    }
    pub fn close(menu: *Menu) !void {
        // Unmapping the grab window also releases its pointer grab.
        try menu.w.request(10, 0, &.{menu.w.id}, "");
        menu.n = 0;
        menu.draining = false;
    }
};
test "menu release outside or below cancels" {
    var w: Window = undefined;
    w.root_height = 600;
    var last = [2]usize{ 0, 0 };
    var menu = Menu{ .w = &w, .last = &last, .row = 16, .ascent = 12, .widths = @splat(9) };
    menu.start(3, 1);
    try std.testing.expectEqual(5, menu.n);
    try std.testing.expectEqual(67, menu.width);
    try std.testing.expect(menu.hit(1, 73) == null);
    try std.testing.expectEqual(4, menu.hit(69, 73).?);
    try std.testing.expect(menu.hit(70, 73) == null);
    try std.testing.expectEqual(4, menu.hit(8, 73).?);
    try std.testing.expect(menu.hit(4, 82) == null);
    menu.start(2, 3);
    try std.testing.expectEqual(Action.desktop, menu.items[1].action);
    try std.testing.expectEqual(3, menu.n);
}

test "desktop menu retains every row on a short screen" {
    var w: Window = undefined;
    w.root_height = 96;
    var last = [2]usize{ 0, 0 };
    var menu = Menu{ .w = &w, .last = &last, .row = 16, .ascent = 12, .widths = @splat(9) };
    menu.start(2, 8);
    try std.testing.expectEqual(8, menu.n);
    menu.y = -32;
    try std.testing.expectEqual(7, menu.hit(20, 92).?);
}

test "PolyText8 splits a full label before the reserved font marker" {
    var text: [text_limit]u8 = undefined;
    const label: [label_limit]u8 = @splat('x');
    const data = Menu.polyText(&text, &label);
    try std.testing.expectEqual(text_limit, data.len);
    try std.testing.expectEqualSlices(u8, &.{ 254, 0 }, data[0..2]);
    try std.testing.expectEqualSlices(u8, &.{ 32, 0 }, data[4096..4098]);
    try std.testing.expectEqualSlices(u8, label[4064..], data[4098..]);
}

test "font metrics distinguish absent glyphs from zero-width ink" {
    var chars: [36]u8 = @splat(0);
    chars[4] = 9;
    chars[12 + 10] = 1; // Attributes alone are not ink.
    chars[24 + 2] = 2;
    const metrics = Metrics{ .first = 32, .last = 34, .fixed = 8, .chars = &chars };
    try std.testing.expectEqual(9, metrics.advance(32).?);
    try std.testing.expect(metrics.advance(33) == null);
    try std.testing.expectEqual(0, metrics.advance(34).?);
    try std.testing.expect(metrics.advance(35) == null);
}
