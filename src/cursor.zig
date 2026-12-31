// Plan 9 cursor masks have the leftmost pixel in the high bit.
const Point = @import("draw.zig").Point;
const std = @import("std");

pub const Cursor = struct { offset: Point, clr: [32]u8, set: [32]u8 };
pub const Cursor2 = struct { offset: Point, clr: [128]u8, set: [128]u8 };

fn expand(mask: [32]u8) [128]u8 {
    var result: [128]u8 = undefined;
    for (mask, 0..) |byte, i| {
        var wide: u16 = 0;
        for (0..8) |bit| {
            wide = (wide << 2) | (if (byte & (@as(u8, 128) >> @intCast(bit)) != 0) @as(u16, 3) else 0);
        }
        const start = i / 2 * 8 + i % 2 * 2;
        std.mem.writeInt(u16, result[start..][0..2], wide, .big);
        @memcpy(result[start + 4 ..][0..2], result[start..][0..2]);
    }
    return result;
}

pub fn scalecursor(c: Cursor) Cursor2 {
    return .{ .offset = .{ .x = c.offset.x * 2, .y = c.offset.y * 2 }, .clr = expand(c.clr), .set = expand(c.set) };
}

test "double each cursor pixel and preserve independent masks" {
    var c: Cursor = .{ .offset = .{ .x = -2, .y = -3 }, .clr = @splat(0), .set = @splat(0) };
    c.clr[0] = 0x81;
    c.set[31] = 0x55;
    const result = scalecursor(c);
    try std.testing.expectEqual(Point{ .x = -4, .y = -6 }, result.offset);
    try std.testing.expectEqualSlices(u8, &.{ 0xc0, 3, 0, 0, 0xc0, 3, 0, 0 }, result.clr[0..8]);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0x33, 0x33, 0, 0, 0x33, 0x33 }, result.set[120..]);
}
