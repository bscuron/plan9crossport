// Rubber-band feedback and corner/edge arithmetic for rio.
const std = @import("std");
const X = @import("xclient.zig");
const Point = @import("draw.zig").Point;
const Window = @import("xwindow.zig");
const Rect = X.Rect;
const Drag = @This();
const cursors = @import("riocursors.zig");
const corner = 25;
button: u8,
from: Point,
original: ?Rect = null,
pulled: bool = false,
left: bool = false,
right: bool = false,
top: bool = false,
bottom: bool = false,
last: ?Rect = null,
hints: Hints = .{},
border: i32 = 4,

pub const Hints = struct {
    terminal: bool = false,
    min: Point = .{ .x = 0, .y = 0 },
    max: Point = .{ .x = 65535, .y = 65535 },
    step: Point = .{ .x = 1, .y = 1 },

    fn pair(data: []const u8, offset: usize) Point {
        return .{ .x = std.math.clamp(@as(i32, @bitCast(X.word(data, offset))), 0, 65535), .y = std.math.clamp(@as(i32, @bitCast(X.word(data, offset + 4))), 0, 65535) };
    }
    pub fn normalFlags(data: []const u8) u32 {
        // XGetWMNormalHints treats a partial extension as the old
        // 15-word layout, without PBaseSize and PWinGravity.
        if (data.len < 15 * 4) return 0;
        const flags = X.word(data, 0);
        return if (data.len < 18 * 4) flags & 0xff else flags;
    }
    pub fn parse(data: []const u8) Hints {
        var h = Hints{};
        const flags = normalFlags(data);
        // rio uses PBaseSize in preference to PMinSize for both
        // the minimum and the origin of the resize grid.
        if (flags & 256 != 0) h.min = pair(data, 60) else if (flags & 16 != 0) h.min = pair(data, 20);
        if (flags & 32 != 0) h.max = pair(data, 28);
        if (flags & 64 != 0) h.step = pair(data, 36);
        return h;
    }
    pub fn updated(h: Hints, normal: []const u8) Hints {
        // event.c refreshes the increments and maximum, but manage.c
        // sets the minimum and terminal mode once, even across remaps.
        var next = parse(normal);
        next.min = h.min;
        next.terminal = h.terminal;
        return next;
    }
    fn snap(h: Hints, length: i32, min: i32, max: i32, step: i32, padding: i32) i32 {
        // Terminals allow a below-minimum outline. Round toward zero
        // on either side of the base and reject small sizes on release.
        const delta = length - padding - min;
        const n = if (h.terminal) delta else @max(0, delta);
        return @min(max, min + n - @rem(n, @max(1, step))) + padding;
    }
    fn apply(h: Hints, r: *Rect, left: bool, top: bool, padding: i32) void {
        const width = h.snap(r.width, h.min.x, h.max.x, h.step.x, padding);
        const height = h.snap(r.height, h.min.y, h.max.y, h.step.y, padding);
        if (left) r.x += r.width - width;
        if (top) r.y += r.height - height;
        r.width = width;
        r.height = height;
    }
};

pub fn begin(button: u8, from: Point, g: X.Message) Drag {
    const border: i32 = X.half(&g, 20);
    const original = Rect{ .x = X.signed(&g, 12), .y = X.signed(&g, 14), .width = X.half(&g, 16) + 2 * border, .height = X.half(&g, 18) + 2 * border };
    const direction = orientation(original, from, border);
    return .{ .border = border, .button = button, .from = from, .original = original, .left = direction == .nw or direction == .w or direction == .sw, .right = direction == .ne or direction == .e or direction == .se, .top = direction == .nw or direction == .n or direction == .ne, .bottom = direction == .sw or direction == .s or direction == .se };
}
// event.c checks the left corner strip before the right edge. On
// narrow clients the two can overlap, even between the top and bottom.
fn verticalSide(x: i32, width: i32, border: i32) bool {
    return x <= border or (x > corner and x >= width - border);
}
fn orientation(r: Rect, p: Point, border: i32) ?cursors.Direction {
    const x = p.x - r.x;
    const y = p.y - r.y;
    if (verticalSide(x, r.width, border)) return cursors.direction(x, y, r.width, r.height, corner);
    // A horizontal strip uses the actual border for its vertical
    // threshold, even if the entire client fits inside CORNER.
    if (y <= border) return if (x <= corner) .nw else if (x >= r.width - corner) .ne else .n;
    if (y >= r.height - border) return if (x <= corner) .sw else if (x >= r.width - corner) .se else .s;
    return null;
}
pub fn borderCursor(w: *Window, r: Rect, p: Point, border: i32) u32 {
    const direction = orientation(r, p, border) orelse return 0;
    return w.id + 18 + @as(u32, @backingInt(direction));
}
pub fn cursor(d: Drag, w: *Window) u32 {
    return if (d.button == 3 or d.original == null) w.id + 14 else borderCursor(w, d.original.?, d.from, d.border);
}
pub fn onBorder(d: Drag, inactive: bool) bool {
    if (!d.left and !d.right and !d.top and !d.bottom) return false;
    const r = d.original.?;
    const border = d.border;
    const x = d.from.x - r.x - border;
    const y = d.from.y - r.y - border;
    // The inactive parent grab reaches borderorient at x or y equal
    // to BORDER. Active clients own those first interior pixels.
    const inset: i32 = @intFromBool(inactive and border != 0);
    return x < inset or y < inset or x >= r.width - 2 * border or y >= r.height - 2 * border;
}
// pullcalc compensates for the initial offset until the pointer first
// leaves the pressed strip. At a corner, the strip extends along that side.
pub fn stationary(d: Drag, p: Point) bool {
    const r = d.original orelse return false;
    if (d.button == 3) return p.x == d.from.x and p.y == d.from.y;
    if (d.pulled) return false;
    const x = if (d.left) p.x - r.x else if (d.right) r.x + r.width - p.x else 0;
    const y = if (d.top) p.y - r.y else if (d.bottom) r.y + r.height - p.y else 0;
    const vertical = verticalSide(d.from.x - r.x, r.width, d.border);
    return x >= 0 and x <= (if (vertical) d.border else corner) and
        y >= 0 and y <= (if (vertical) corner else d.border);
}
pub fn rect(d: Drag, p: Point) Rect {
    var r = d.original orelse {
        var sweep = Rect{ .x = @min(d.from.x, p.x), .y = @min(d.from.y, p.y), .width = @intCast(@abs(d.from.x - p.x)), .height = @intCast(@abs(d.from.y - p.y)) };
        d.hints.apply(&sweep, p.x < d.from.x, p.y < d.from.y, 2 * d.border);
        return sweep;
    };
    // pullcalc updates the client rectangle on every motion. An edge
    // pull carries forward the other dimension, which can snap again
    // if a new maximum clipped the initial outline between increments.
    if (d.button != 3 and (p.x != d.from.x or p.y != d.from.y or d.pulled)) {
        if (d.last) |last| {
            if (!d.left and !d.right) r.width = last.width;
            if (!d.top and !d.bottom) r.height = last.height;
        }
    }
    if (d.stationary(p)) {
        // pullcalc compensates the press offset before enforcing hints.
        // Off-grid clients still snap on a click, but moves keep their size.
        if (d.button != 3) d.hints.apply(&r, d.left, d.top, 2 * d.border);
        return r;
    }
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
        // A pull may cross its fixed corner. Normalize each axis
        // before applying hints so the fixed edge stays in place.
        const flipped_x = r.width < 0;
        const flipped_y = r.height < 0;
        if (flipped_x) {
            r.x += r.width;
            r.width = -r.width;
        }
        if (flipped_y) {
            r.y += r.height;
            r.height = -r.height;
        }
        d.hints.apply(&r, d.left != flipped_x, d.top != flipped_y, 2 * d.border);
    }
    return r;
}
fn createCursors(w: *Window, comptime blit: bool) !void {
    const shapes = if (blit) [_]cursors.Blit{ cursors.blittarget, cursors.blitsweep, cursors.blitsweep, cursors.blitarrow } else [_]cursors.Shape{ cursors.target, cursors.aim, cursors.box, cursors.arrow };
    const side = if (blit) 18 else 16;
    const stride = (side + 7) / 8;
    const dimensions = side | (side << 16);
    const src = w.id + 15;
    const mask = w.id + 16;
    const gc = w.id + 17;
    for ([_]u32{ src, mask }) |id| try w.request(53, 1, &.{ id, w.root, dimensions }, "");
    try w.request(55, 0, &.{ gc, src, 0 }, "");
    for (shapes, 0..) |shape, index| {
        for ([_]u32{ src, mask }, [_][stride * side]u8{ shape.fore, shape.mask }) |id, image| {
            var bits: [4 * side]u8 = @splat(0);
            for (image, 0..) |byte, k| bits[(k / stride) * 4 + k % stride] = if (w.bitmap_msb) @bitReverse(byte) else byte;
            try w.request(72, 2, &.{ id, gc, dimensions, 0, 1 << 8 }, &bits);
        }
        const cursor_id = if (index == 3) w.id + 33 else w.id + 12 + @as(u32, @intCast(index));
        const offset: u32 = if (index == 3) 0 else 7;
        const hotspot = (offset + @as(u32, @intFromBool(blit))) * 0x10001;
        try w.request(93, 0, &.{ cursor_id, src, mask, 0, 0xffff0000, 0xffffffff, hotspot }, "");
        if (index == 3) try w.request(2, 0, &.{ w.root, 1 << 14, cursor_id }, "");
    }
    try w.request(60, 0, &.{gc}, "");
    for ([_]u32{ src, mask }) |id| try w.request(54, 0, &.{id}, "");
}
pub fn init(w: *Window, blit: bool) !void {
    if (blit) try createCursors(w, true) else try createCursors(w, false);
    // Use the same core cursor font pairs as rio/cursor.c. In Direction
    // order the even glyph is the foreground and its successor the mask.
    const font = w.id + 15;
    try w.request(45, 0, &.{ font, 6 }, "cursor");
    for ([_]u32{ 138, 136, 96, 14, 16, 12, 70, 134 }, 0..) |glyph, i| {
        try w.request(94, 0, &.{ w.id + 18 + @as(u32, @intCast(i)), font, font, glyph | ((glyph + 1) << 16), 0, 0xffff0000, 0xffffffff }, "");
    }
    try w.request(46, 0, &.{font}, "");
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
    if (d.original != null and d.button != 3 and !d.stationary(p)) d.pulled = true;
    const r = d.rect(p);
    // drawbound skips the first two pixels. At three pixels the full
    // border strips already overlap and project beyond the sweep.
    if (r.width <= 2 or r.height <= 2 or r.width > 65535 or r.height > 65535) return d.erase(w);
    const thickness = @max(1, d.border);
    const strips = [_]Rect{
        .{ .x = r.x, .y = r.y, .width = thickness, .height = r.height },
        .{ .x = r.x + r.width - thickness, .y = r.y, .width = thickness, .height = r.height },
        .{ .x = r.x, .y = r.y, .width = r.width, .height = thickness },
        .{ .x = r.x, .y = r.y + r.height - thickness, .width = r.width, .height = thickness },
    };
    for (strips, 0..) |strip, i| {
        const id = w.id + 8 + @as(u32, @intCast(i));
        try strip.configure(w, id);
        try w.request(12, 0, &.{ id, 64, 0 }, "");
        if (d.last == null) try w.request(8, 0, &.{id}, "");
    }
    d.last = r;
}
test "base size requires the full WM_NORMAL_HINTS extension" {
    var data: [18 * 4]u8 = @splat(0);
    std.mem.writeInt(u32, data[0..4], 16 | 256 | 512, .little);
    data[5 * 4] = 100;
    data[15 * 4] = 75;
    try std.testing.expectEqual(0, Hints.parse(data[0 .. 14 * 4]).min.x);
    for (15..18) |words| {
        const legacy = data[0 .. words * 4];
        try std.testing.expectEqual(16, Hints.normalFlags(legacy));
        try std.testing.expectEqual(100, Hints.parse(legacy).min.x);
    }
    try std.testing.expectEqual(75, Hints.parse(&data).min.x);
}

test "northwest resize keeps opposite corner and right button moves" {
    const d = Drag{ .button = 1, .from = .{ .x = 10, .y = 10 }, .original = .{ .x = 10, .y = 10, .width = 100, .height = 50 }, .left = true, .top = true };
    try std.testing.expectEqual(Rect{ .x = 20, .y = 0, .width = 90, .height = 60 }, d.rect(.{ .x = 20, .y = 0 }));
    try std.testing.expectEqual(Rect{ .x = 110, .y = 60, .width = 90, .height = 40 }, d.rect(.{ .x = 200, .y = 100 }));
    var moved = d;
    moved.button = 3;
    try std.testing.expectEqual(Rect{ .x = 20, .y = 0, .width = 100, .height = 50 }, moved.rect(.{ .x = 20, .y = 0 }));
}

test "border pulls retain the orientation at the initial press" {
    var g: X.Message = @splat(0);
    g[12] = 10;
    g[14] = 20;
    g[16] = 192;
    g[18] = 92;
    g[20] = 4;
    const corner_drag = Drag.begin(2, .{ .x = 35, .y = 22 }, g);
    const edge_drag = Drag.begin(1, .{ .x = 36, .y = 22 }, g);
    try std.testing.expect(corner_drag.left and corner_drag.top);
    try std.testing.expect(!edge_drag.left and edge_drag.top);
    try std.testing.expectEqual(Rect{ .x = 70, .y = 40, .width = 140, .height = 80 }, corner_drag.rect(.{ .x = 70, .y = 40 }));
    try std.testing.expectEqual(Rect{ .x = 10, .y = 40, .width = 200, .height = 80 }, edge_drag.rect(.{ .x = 70, .y = 40 }));
}

test "corner pulls tolerate movement only along the pressed side until the first pull" {
    var d = Drag{ .button = 1, .from = .{ .x = 12, .y = 30 }, .original = .{ .x = 10, .y = 10, .width = 100, .height = 50 }, .left = true, .top = true };
    try std.testing.expect(d.stationary(.{ .x = 14, .y = 35 }));
    try std.testing.expect(!d.stationary(.{ .x = 15, .y = 30 }));
    d.from = .{ .x = 30, .y = 12 };
    try std.testing.expect(d.stationary(.{ .x = 35, .y = 14 }));
    try std.testing.expect(!d.stationary(.{ .x = 30, .y = 15 }));
    d.pulled = true;
    try std.testing.expectEqual(Rect{ .x = 30, .y = 12, .width = 80, .height = 48 }, d.rect(d.from));
}

test "terminal sweeps snap toward the base even below the minimum" {
    var h = Hints{ .terminal = true, .min = .{ .x = 74, .y = 45 }, .step = .{ .x = 12, .y = 8 } };
    var r = Rect{ .x = 0, .y = 0, .width = 65, .height = 50 };
    h.apply(&r, true, true, 8);
    try std.testing.expectEqual(Rect{ .x = -5, .y = -3, .width = 70, .height = 53 }, r);
    h.terminal = false;
    h.apply(&r, true, true, 8);
    try std.testing.expectEqual(Rect{ .x = -17, .y = -3, .width = 82, .height = 53 }, r);
}

test "edge motion snaps the untouched size after the maximum clips it" {
    var d = Drag{
        .button = 1,
        .from = .{ .x = 462, .y = 215 },
        .original = .{ .x = 216, .y = 166, .width = 248, .height = 158 },
        .right = true,
        .hints = .{ .min = .{ .x = 100, .y = 60 }, .max = .{ .x = 325, .y = 136 }, .step = .{ .x = 30, .y = 20 } },
    };
    d.last = d.rect(d.from);
    try std.testing.expectEqual(144, d.rect(d.from).height);
    try std.testing.expectEqual(128, d.rect(.{ .x = 587, .y = 215 }).height);
}

test "stationary pulls snap off-grid clients while moves retain their size" {
    var d = Drag{
        .button = 1,
        .from = .{ .x = 398, .y = 350 },
        .original = .{ .x = 396, .y = 296, .width = 248, .height = 158 },
        .left = true,
        .hints = .{ .min = .{ .x = 74, .y = 45 }, .step = .{ .x = 12, .y = 8 } },
    };
    try std.testing.expectEqual(Rect{ .x = 406, .y = 296, .width = 238, .height = 157 }, d.rect(d.from));
    d.button = 3;
    try std.testing.expectEqual(d.original.?, d.rect(d.from));
}
