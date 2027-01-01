// X11 clients own their cursors. While hovering over a border, place
// one InputOnly strip over that edge. The client keeps its own pointer
// and no active grab is needed until the user actually presses a button.
const X = @import("xclient.zig");
const Window = @import("xwindow.zig");
const Point = @import("draw.zig").Point;
const Drag = @import("riodrag.zig");
const Frame = @This();

thickness: u16 = 4,
client: u32 = 0,
outer: X.Rect = undefined,
cursor: u32 = 0,

fn strip(w: *Window) u32 {
    return w.id + 26;
}
pub fn init(w: *Window) !void {
    // InputOnly, override-redirect, select button, crossing and motion events.
    try w.request(1, 0, &.{ strip(w), w.root, 0, 0x10001, 2 << 16, 0, (1 << 9) | (1 << 11), 1, 0x7c }, "");
    try w.request(12, 0, &.{ strip(w), 64, 1 }, "");
}
pub fn owner(f: Frame, w: *Window, id: u32) u32 {
    return if (id == strip(w)) f.client else id;
}
pub fn hide(f: *Frame, w: *Window) !void {
    if (f.client == 0) return;
    try w.request(10, 0, &.{strip(w)}, "");
    try w.request(12, 0, &.{ strip(w), 64, 1 }, "");
    f.client = 0;
}
pub fn leave(f: *Frame, w: *Window, id: u32) !void {
    if (id == strip(w)) try f.hide(w);
}
fn edge(r: X.Rect, p: Point, b: i32) ?X.Rect {
    const x = p.x - r.x;
    const y = p.y - r.y;
    if (x < 0 or x >= r.width or y < 0 or y >= r.height) return null;
    if (y < b or y >= r.height - b) return .{ .x = r.x, .y = if (y < b) r.y else r.y + r.height - b, .width = r.width, .height = b };
    if (x < b or x >= r.width - b) return .{ .x = if (x < b) r.x else r.x + r.width - b, .y = r.y + b, .width = b, .height = r.height - 2 * b };
    return null;
}
pub fn motion(f: *Frame, w: *Window, id: u32, r: X.Rect, p: Point, frame_point: Point) !void {
    if (id != strip(w)) {
        const rect = edge(r, p, f.thickness) orelse return;
        f.outer = r;
        f.client = id;
        try w.request(12, 0, &.{ strip(w), 0x6f, @bitCast(rect.x), @bitCast(rect.y), @intCast(@min(65535, rect.width)), @intCast(@min(65535, rect.height)), id, 0 }, "");
    } else if (f.client == 0) return;
    const value = Drag.borderCursor(w, f.outer, frame_point, f.thickness);
    if (f.cursor != value) {
        try w.request(2, 0, &.{ strip(w), 1 << 14, value }, "");
        f.cursor = value;
    }
    if (id != strip(w)) try w.request(8, 0, &.{strip(w)}, "");
}

test "edge input strips cover only the native border" {
    const t = @import("std").testing;
    const r = X.Rect{ .x = 40, .y = 90, .width = 570, .height = 410 };
    try t.expect(edge(r, .{ .x = 44, .y = 94 }, 4) == null);
    try t.expect(edge(r, .{ .x = 610, .y = 430 }, 4) == null);
    try t.expectEqual(X.Rect{ .x = 40, .y = 90, .width = 570, .height = 4 }, edge(r, .{ .x = 42, .y = 92 }, 4).?);
    try t.expectEqual(X.Rect{ .x = 606, .y = 94, .width = 4, .height = 402 }, edge(r, .{ .x = 607, .y = 434 }, 4).?);
}
