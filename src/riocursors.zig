// Copyright (c) 1994-1996 David Hogan. See LICENSE.rio.
// Plan9port rio/cursor.c bitmaps, least significant bit at the left.
// The root arrow has a hotspot at (0, 0). The drag cursors use (7, 7).
pub const Shape = struct {
    mask: [32]u8,
    fore: [32]u8,
};
pub const arrow = Shape{
    .mask = .{
        0xff, 0xff, 0xff, 0xff, 0xff, 0x7f, 0xff, 0x3f,
        0xff, 0x0f, 0xff, 0x0f, 0xff, 0x1f, 0xff, 0x3f,
        0xff, 0x7f, 0xff, 0xff, 0xff, 0x7f, 0xff, 0x3f,
        0xcf, 0x1f, 0x8f, 0x0f, 0x07, 0x07, 0x03, 0x02,
    },
    .fore = .{
        0x00, 0x00, 0xfe, 0x7f, 0xfe, 0x3f, 0xfe, 0x0f,
        0xfe, 0x07, 0xfe, 0x07, 0xfe, 0x0f, 0xfe, 0x1f,
        0xfe, 0x3f, 0xfe, 0x7f, 0xfe, 0x3f, 0xce, 0x1f,
        0x86, 0x0f, 0x06, 0x07, 0x02, 0x02, 0x00, 0x00,
    },
};
pub const target = Shape{
    .mask = .{
        0xF8,
        0x1F,
        0xFC,
        0x3F,
        0xFE,
        0x7F,
        0xDF,
        0xFB,
        0xCF,
        0xF3,
        0xC7,
        0xE3,
        0xFF,
        0xFF,
        0xFF,
        0xFF,
        0xFF,
        0xFF,
        0xFF,
        0xFF,
        0xC7,
        0xE3,
        0xCF,
        0xF3,
        0xDF,
        0x7B,
        0xFE,
        0x7F,
        0xFC,
        0x3F,
        0xF8,
        0x1F,
    },
    .fore = .{
        0x00,
        0x00,
        0xF0,
        0x0F,
        0x8C,
        0x31,
        0x84,
        0x21,
        0x82,
        0x41,
        0x82,
        0x41,
        0x82,
        0x41,
        0xFE,
        0x7F,
        0xFE,
        0x7F,
        0x82,
        0x41,
        0x82,
        0x41,
        0x82,
        0x41,
        0x84,
        0x21,
        0x8C,
        0x31,
        0xF0,
        0x0F,
        0x00,
        0x00,
    },
};
pub const aim = Shape{
    .mask = .{
        0xC0,
        0x03,
        0xC0,
        0x03,
        0xC0,
        0x03,
        0xC0,
        0x03,
        0xC0,
        0x03,
        0xC0,
        0x03,
        0xFF,
        0xFF,
        0xFF,
        0xFF,
        0xFF,
        0xFF,
        0xFF,
        0xFF,
        0xC0,
        0x03,
        0xC0,
        0x03,
        0xC0,
        0x03,
        0xC0,
        0x03,
        0xC0,
        0x03,
        0xC0,
        0x03,
    },
    .fore = .{
        0x00,
        0x00,
        0x80,
        0x01,
        0x80,
        0x01,
        0x80,
        0x01,
        0x80,
        0x01,
        0x80,
        0x01,
        0x80,
        0x01,
        0xFE,
        0x7F,
        0xFE,
        0x7F,
        0x80,
        0x01,
        0x80,
        0x01,
        0x80,
        0x01,
        0x80,
        0x01,
        0x80,
        0x01,
        0x80,
        0x01,
        0x00,
        0x00,
    },
};
pub const box = Shape{
    .mask = .{
        0xFF,
        0xFF,
        0xFF,
        0xFF,
        0xFF,
        0xFF,
        0xFF,
        0xFF,
        0xFF,
        0xFF,
        0x1F,
        0xF8,
        0x1F,
        0xF8,
        0x1F,
        0xF8,
        0x1F,
        0xF8,
        0x1F,
        0xF8,
        0x1F,
        0xF8,
        0xFF,
        0xFF,
        0xFF,
        0xFF,
        0xFF,
        0xFF,
        0xFF,
        0xFF,
        0xFF,
        0xFF,
    },
    .fore = .{
        0x00,
        0x00,
        0xFE,
        0x7F,
        0xFE,
        0x7F,
        0xFE,
        0x7F,
        0x0E,
        0x70,
        0x0E,
        0x70,
        0x0E,
        0x70,
        0x0E,
        0x70,
        0x0E,
        0x70,
        0x0E,
        0x70,
        0x0E,
        0x70,
        0x0E,
        0x70,
        0xFE,
        0x7F,
        0xFE,
        0x7F,
        0xFE,
        0x7F,
        0x00,
        0x00,
    },
};

// rio uses the X cursor font for border motion. Reconstruct its edge
// and corner marks in local coordinates relative to their hotspots.
const std = @import("std");
const win = std.os.windows;
const Handle = win.HANDLE;
extern "user32" fn CreateCursor(?win.HINSTANCE, i32, i32, i32, i32, *const anyopaque, *const anyopaque) callconv(.winapi) ?Handle;
extern "user32" fn SetCursor(?Handle) callconv(.winapi) ?Handle;
extern "user32" fn DestroyCursor(Handle) callconv(.winapi) i32;

pub const Direction = enum { n, ne, e, se, s, sw, w, nw };
pub fn direction(x: i32, y: i32, w: i32, h: i32, corner: i32) Direction {
    if (x <= corner) {
        if (y <= corner) return .nw;
        if (y >= h - corner) return .sw;
        return .w;
    }
    if (x >= w - corner) {
        if (y <= corner) return .ne;
        if (y >= h - corner) return .se;
        return .e;
    }
    return if (y <= corner) .n else .s;
}
const Pixel = enum { clear, white, black };
fn north(x: i32, y: i32) Pixel {
    const d: i32 = @intCast(@abs(x));
    if (y <= 2) return if (y >= 0 and y <= 1 and d <= 6) .black else .white;
    if (d == 0 and y <= 13) return .black;
    if (y <= 7 and d == y - 3) return .black;
    if (d <= 1 or (y <= 8 and d <= 5 and @abs(d - (y - 3)) <= 1)) return .white;
    return .clear;
}
fn northwest(x: i32, y: i32) Pixel {
    const a = @min(x, y);
    const b = @max(x, y);
    if (a <= 2) return if (a >= 0 and a <= 1 and b <= 13) .black else .white;
    if (a == 5 and b <= 11 or a == b and a >= 6 and b <= 11) return .black;
    if (a >= 4 and b <= 12 and (a <= 6 or b - a <= 1)) return .white;
    return .clear;
}

const Pointer = struct {
    x: i32,
    y: i32,
    mask: [128]u8 = @splat(255),
    invert: [128]u8 = @splat(0),
    fn make(dir: Direction) Pointer {
        var out = Pointer{
            .x = switch (dir) {
                .n, .s => 7,
                .ne, .e, .se => 14,
                else => 1,
            },
            .y = switch (dir) {
                .w, .e => 7,
                .sw, .s, .se => 14,
                else => 1,
            },
        };
        for (0..16) |row| for (0..16) |col| {
            const x = @as(i32, @intCast(col)) - out.x;
            const y = @as(i32, @intCast(row)) - out.y;
            const pixel = switch (dir) {
                .n, .s => if (x > 7) Pixel.clear else north(x, if (dir == .n) y else -y),
                .w, .e => if (y > 7) Pixel.clear else north(y, if (dir == .w) x else -x),
                else => northwest(if (out.x == 1) x else -x, if (out.y == 1) y else -y),
            };
            if (pixel == .clear) continue;
            const i = row * 4 + col / 8;
            const bit = @as(u8, 128) >> @intCast(col % 8);
            out.mask[i] &= ~bit;
            if (pixel == .white) out.invert[i] |= bit;
        };
        return out;
    }
};
threadlocal var borders: [8]?Handle = @splat(null);
pub fn hover(x: i32, y: i32, width: i32, height: i32, corner: i32) void {
    const dir = direction(x, y, width, height, corner);
    const slot = &borders[@backingInt(dir)];
    if (slot.* == null) {
        const image = Pointer.make(dir);
        slot.* = CreateCursor(null, image.x, image.y, 32, 32, &image.mask, &image.invert);
    }
    if (slot.*) |cursor| _ = SetCursor(cursor);
}
pub fn releaseBorders() void {
    for (&borders) |*slot| {
        if (slot.*) |cursor| _ = DestroyCursor(cursor);
        slot.* = null;
    }
}

test "rio cursor corners include the 25th pixel along either edge" {
    const t = std.testing;
    try t.expectEqual(Direction.nw, direction(25, 2, 570, 410, 25));
    try t.expectEqual(Direction.n, direction(26, 2, 570, 410, 25));
    try t.expectEqual(Direction.se, direction(568, 385, 570, 410, 25));
    try t.expectEqual(Direction.e, direction(568, 384, 570, 410, 25));
    for ([_]Direction{ .n, .ne, .e, .se, .s, .sw, .w, .nw }, 0..) |dir, i| {
        const image = Pointer.make(dir);
        var visible: usize = 0;
        var white: usize = 0;
        for (image.mask, image.invert) |a, b| {
            visible += @popCount(~a);
            white += @popCount(b);
        }
        try t.expectEqual(@as(usize, if (i % 2 == 0) 118 else 173), visible);
        try t.expectEqual(@as(usize, if (i % 2 == 0) 73 else 102), white);
    }
}
