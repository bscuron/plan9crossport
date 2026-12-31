// rio uses X core fonts for its pop-up menus.
const std = @import("std");
const Window = @import("xwindow.zig");
const X = @import("xclient.zig");
const Str = []const u8;
const desktops = [_]Str{ "One", "Two", "Three", "Four", "Five", "Six", "Seven", "Eight", "Nine", "Ten", "Eleven", "Twelve" };
const operations = [_]Str{ "New", "Reshape", "Move", "Delete", "Hide" };
pub const Action = enum { new, reshape, move, delete, hide, restore, desktop };
const Item = struct { label: [30]u8 = undefined, len: u8, action: Action, id: u32 };
const row = 18;
const width = 190;
pub const Menu = struct {
    w: *Window,
    items: [128]Item = undefined,
    n: usize = 0,
    selected: ?usize = null,
    x: i32 = 0,
    y: i32 = 0,
    button: u8 = 0,
    pub fn init(w: *Window, name: Str) !Menu {
        if (name.len > 1024) return error.BadFont;
        try w.request(45, 0, &.{ w.id + 2, @intCast(name.len) }, name);
        // Explicit override-redirect prevents other managers claiming the menu.
        try w.request(2, 0, &.{ w.id, 522, 0xeaffff, 0, 1 }, "");
        try w.request(12, 0, &.{ w.id, 16, 1 }, "");
        try w.request(55, 0, &.{ w.id + 1, w.id, 0x400c, 0, 0xeaffff, w.id + 2 }, "");
        (X.Query{ .w = w, .a = std.heap.page_allocator }).sync() catch return error.BadFont;
        return .{ .w = w };
    }
    pub fn add(menu: *Menu, label: Str, action: Action, id: u32) void {
        if (menu.n == menu.items.len or (menu.n + 1) * row > menu.w.root_height) return;
        const item = &menu.items[menu.n];
        const len = @min(label.len, 30);
        item.* = .{ .action = action, .id = id, .len = @intCast(len) };
        @memcpy(item.label[0..len], label[0..len]);
        menu.n += 1;
    }
    pub fn start(menu: *Menu, button: u8, count: u8) void {
        menu.n = 0;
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
        const height: i32 = @intCast(row * menu.n);
        menu.x = std.math.clamp(x - width / 2, 0, @max(0, @as(i32, w.root_width) - width - 2));
        menu.y = std.math.clamp(y - row / 2, 0, @max(0, @as(i32, w.root_height) - height - 2));
        try w.request(12, 0, &.{ w.id, 79, @intCast(menu.x), @intCast(menu.y), width, @intCast(height), 0 }, "");
        try w.request(8, 0, &.{w.id}, "");
        try w.request(61, 0, &.{ w.id, 0, 0 }, "");
        for (0..menu.n) |i| try menu.paint(i, false);
        try menu.motion(x, y);
    }
    fn paint(menu: *Menu, i: usize, highlight: bool) !void {
        const w = menu.w;
        const item = &menu.items[i];
        const fg: u32 = if (highlight) 0x003366 else 0xeaffff;
        const bg: u32 = if (highlight) 0xffffff else 0;
        const y: u32 = @intCast(row * i);
        try w.request(56, 0, &.{ w.id + 1, 4, fg }, "");
        try w.request(70, 0, &.{ w.id, w.id + 1, y << 16, width | (row << 16) }, "");
        try w.request(56, 0, &.{ w.id + 1, 12, bg, fg }, "");
        try w.request(76, item.len, &.{ w.id, w.id + 1, 5 | ((y + 13) << 16) }, item.label[0..item.len]);
    }
    pub fn hit(menu: *Menu, x: i32, y: i32) ?usize {
        if (x <= menu.x or y <= menu.y or x > menu.x + width) return null;
        const i: usize = @intCast(@divTrunc(y - menu.y - 1, row));
        return if (i < menu.n) i else null;
    }
    pub fn motion(menu: *Menu, x: i32, y: i32) !void {
        const candidate = menu.hit(x, y);
        if (candidate == menu.selected) return;
        if (menu.selected) |i| try menu.paint(i, false);
        if (candidate) |i| try menu.paint(i, true);
        menu.selected = candidate;
    }
    pub fn release(menu: *Menu, button: u8, x: i32, y: i32) !?Item {
        try menu.w.request(10, 0, &.{menu.w.id}, "");
        defer menu.n = 0;
        if (button != menu.button) return null;
        const i = menu.hit(x, y) orelse return null;
        return menu.items[i];
    }
};
test "menu release outside or below cancels" {
    var w: Window = undefined;
    w.root_height = 600;
    var menu = Menu{ .w = &w };
    menu.start(3, 1);
    try std.testing.expectEqual(5, menu.n);
    try std.testing.expectEqual(4, menu.hit(8, 73).?);
    try std.testing.expect(menu.hit(4, 91) == null);
    menu.start(2, 3);
    try std.testing.expectEqual(Action.desktop, menu.items[1].action);
    try std.testing.expectEqual(3, menu.n);
}
