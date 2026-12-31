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
    const border: i32 = X.half(&g, 20);
    const original = Rect{ .x = X.signed(&g, 12), .y = X.signed(&g, 14), .width = X.half(&g, 16) + 2 * border, .height = X.half(&g, 18) + 2 * border };
    const x = from.x - original.x;
    const y = from.y - original.y;
    return .{ .button = button, .from = from, .original = original, .left = x < 10, .right = x >= original.width - 10, .top = y < 10, .bottom = y >= original.height - 10 };
}
pub fn onBorder(d: Drag, border: i32) bool {
    const r = d.original.?;
    const x = d.from.x - r.x - border;
    const y = d.from.y - r.y - border;
    return x < 0 or y < 0 or x >= r.width - 2 * border or y >= r.height - 2 * border;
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
            r.width += r.x - p.x;
            r.x = p.x;
        } else if (d.right) r.width = p.x - r.x;
        if (d.top) {
            r.height += r.y - p.y;
            r.y = p.y;
        } else if (d.bottom) r.height = p.y - r.y;
    }
    return r;
}
pub fn init(w: *Window) !void {
    const shapes = @import("riocursors.zig");
    const src = w.id + 15;
    const mask = w.id + 16;
    const gc = w.id + 17;
    for ([_]u32{ src, mask }) |id| try w.request(53, 1, &.{ id, w.root, 16 | (16 << 16) }, "");
    try w.request(55, 0, &.{ gc, src, 0 }, "");
    for ([_]shapes.Shape{ shapes.target, shapes.aim, shapes.box }, 0..) |shape, index| {
        for ([_]u32{ src, mask }, [_][32]u8{ shape.fore, shape.mask }) |id, image| {
            var bits: [64]u8 = @splat(0);
            for (image, 0..) |byte, k| bits[(k / 2) * 4 + k % 2] = if (w.bitmap_msb) @bitReverse(byte) else byte;
            try w.request(72, 2, &.{ id, gc, 16 | (16 << 16), 0, 1 << 8 }, &bits);
        }
        try w.request(93, 0, &.{ w.id + 12 + @as(u32, @intCast(index)), src, mask, 0, 0xffff0000, 0xffffffff, 7 | (7 << 16) }, "");
    }
    try w.request(60, 0, &.{gc}, "");
    for ([_]u32{ src, mask }) |id| try w.request(54, 0, &.{id}, "");
    // Override-redirect strips keep the red outline opaque over any client.
    for (0..4) |i| {
        const id = w.id + 8 + @as(u32, @intCast(i));
        try w.request(1, 0, &.{ id, w.root, 0, 0x10001, 0x10000, 0, 514, 0xdd0000, 1 }, "");
    }
}
pub fn erase(d: *Drag, w: *Window) !void {
    if (d.last == null) return;
    for (0..4) |i| try w.request(10, 0, &.{w.id + 8 + @as(u32, @intCast(i))}, "");
    d.last = null;
}
pub fn motion(d: *Drag, w: *Window, p: Point) !void {
    const r = d.rect(p);
    if (r.width < 1 or r.height < 1 or r.width > 65535 or r.height > 65535) return d.erase(w);
    const dx = @min(4, r.width);
    const dy = @min(4, r.height);
    const strips = [_]Rect{
        .{ .x = r.x, .y = r.y, .width = dx, .height = r.height },
        .{ .x = r.x + r.width - dx, .y = r.y, .width = dx, .height = r.height },
        .{ .x = r.x, .y = r.y, .width = r.width, .height = dy },
        .{ .x = r.x, .y = r.y + r.height - dy, .width = r.width, .height = dy },
    };
    for (strips, 0..) |strip, i| {
        const id = w.id + 8 + @as(u32, @intCast(i));
        try strip.configure(w, id);
        try w.request(12, 0, &.{ id, 64, 0 }, "");
        if (d.last == null) try w.request(8, 0, &.{id}, "");
    }
    d.last = r;
}
test "northwest resize keeps opposite corner and right button moves" {
    const d = Drag{ .button = 1, .from = .{ .x = 10, .y = 10 }, .original = .{ .x = 10, .y = 10, .width = 100, .height = 50 }, .left = true, .top = true };
    try std.testing.expectEqual(Rect{ .x = 20, .y = 0, .width = 90, .height = 60 }, d.rect(.{ .x = 20, .y = 0 }));
    var moved = d;
    moved.button = 3;
    try std.testing.expectEqual(Rect{ .x = 20, .y = 0, .width = 100, .height = 50 }, moved.rect(.{ .x = 20, .y = 0 }));
}
