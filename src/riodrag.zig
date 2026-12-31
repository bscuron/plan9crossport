// Rubber-band feedback and corner/edge arithmetic for rio.
const std = @import("std");
const X = @import("xclient.zig");
const Point = @import("draw.zig").Point;
const Window = @import("xwindow.zig");
const Rect = X.Rect;
const Drag = @This();
button: u8,
from: Point,
original: ?Rect = null,
left: bool = false,
right: bool = false,
top: bool = false,
bottom: bool = false,
last: ?Rect = null,

pub fn begin(button: u8, from: Point, g: X.Message) Drag {
    const original = Rect{ .x = X.signed(&g, 12), .y = X.signed(&g, 14), .width = X.half(&g, 16), .height = X.half(&g, 18) };
    const x = from.x - original.x - X.half(&g, 20);
    const y = from.y - original.y - X.half(&g, 20);
    return .{ .button = button, .from = from, .original = original, .left = x < 10, .right = x >= original.width - 10, .top = y < 10, .bottom = y >= original.height - 10 };
}
pub fn onBorder(d: Drag, border: i32) bool {
    const r = d.original.?;
    const x = d.from.x - r.x - border;
    const y = d.from.y - r.y - border;
    return x < 0 or y < 0 or x >= r.width or y >= r.height;
}
pub fn rect(d: Drag, p: Point) Rect {
    var r = d.original orelse return .{ .x = @min(d.from.x, p.x), .y = @min(d.from.y, p.y), .width = @intCast(@abs(d.from.x - p.x)), .height = @intCast(@abs(d.from.y - p.y)) };
    const dx = p.x - d.from.x;
    const dy = p.y - d.from.y;
    if (d.button == 3) {
        r.x += dx;
        r.y += dy;
    } else {
        if (d.left) {
            r.x += dx;
            r.width -= dx;
        } else if (d.right) r.width += dx;
        if (d.top) {
            r.y += dy;
            r.height -= dy;
        } else if (d.bottom) r.height += dy;
    }
    return r;
}
pub fn init(w: *Window) !void {
    try w.request(45, 0, &.{ w.id + 3, 6 }, "cursor");
    try w.request(94, 0, &.{ w.id + 4, w.id + 3, w.id + 3, 34 | (35 << 16), 0, 0xffff0000, 0xffffffff }, "");
    // GXxor and IncludeInferiors allow each outline to erase itself.
    try w.request(55, 0, &.{ w.id + 5, w.root, 0x8015, 6, 0xffffff, 2, 1 }, "");
}
fn outline(w: *Window, r: Rect) !void {
    const pos = (@as(u32, @bitCast(r.x)) & 65535) | (@as(u32, @bitCast(r.y)) << 16);
    const size = @as(u32, @intCast(r.width)) | (@as(u32, @intCast(r.height)) << 16);
    try w.request(67, 0, &.{ w.root, w.id + 5, pos, size }, "");
}
pub fn erase(d: *Drag, w: *Window) !void {
    if (d.last) |r| try outline(w, r);
    d.last = null;
}
pub fn motion(d: *Drag, w: *Window, p: Point) !void {
    try d.erase(w);
    const r = d.rect(p);
    if (r.width < 1 or r.height < 1 or r.width > 65535 or r.height > 65535) return;
    try outline(w, r);
    d.last = r;
}
test "northwest resize keeps opposite corner and right button moves" {
    const d = Drag{ .button = 1, .from = .{ .x = 10, .y = 10 }, .original = .{ .x = 10, .y = 10, .width = 100, .height = 50 }, .left = true, .top = true };
    try std.testing.expectEqual(Rect{ .x = 20, .y = 0, .width = 90, .height = 60 }, d.rect(.{ .x = 20, .y = 0 }));
    var moved = d;
    moved.button = 3;
    try std.testing.expectEqual(Rect{ .x = 20, .y = 0, .width = 100, .height = 50 }, moved.rect(.{ .x = 20, .y = 0 }));
}
