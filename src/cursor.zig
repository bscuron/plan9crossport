// Plan 9 cursor masks have the leftmost pixel in the high bit.
const Point = @import("draw.zig").Point;
const std = @import("std");

pub const Cursor = struct { offset: Point, clr: [32]u8, set: [32]u8 };
pub const Cursor2 = struct { offset: Point, clr: [128]u8, set: [128]u8 };

// devdraw's bigarrow has the same visible mask as rio's root cursor
// but its hotspot is one pixel inside the image on each axis.
pub const bigarrow: Cursor2 = blk: {
    const arrow = @import("riocursors.zig").arrow;
    var c = Cursor2{ .offset = .{ .x = -1, .y = -1 }, .clr = @splat(0), .set = @splat(0) };
    for (arrow.mask, arrow.fore, 0..) |mask, black, i| {
        const j = i / 2 * 4 + i % 2;
        c.clr[j] = @bitReverse(mask & ~black);
        c.set[j] = @bitReverse(black);
    }
    break :blk c;
};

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
    return .{ .offset = .{ .x = c.offset.x *| 2, .y = c.offset.y *| 2 }, .clr = expand(c.clr), .set = expand(c.set) };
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

pub fn encode(c: ?Cursor, large: ?Cursor2) [337]u8 {
    var data: [337]u8 = @splat(0);
    if (c) |small| {
        const big = large orelse scalecursor(small);
        std.mem.writeInt(i32, data[0..4], small.offset.x, .big);
        std.mem.writeInt(i32, data[4..8], small.offset.y, .big);
        @memcpy(data[8..40], &small.clr);
        @memcpy(data[40..72], &small.set);
        std.mem.writeInt(i32, data[72..76], big.offset.x, .big);
        std.mem.writeInt(i32, data[76..80], big.offset.y, .big);
        @memcpy(data[80..208], &big.clr);
        @memcpy(data[208..336], &big.set);
    } else data[336] = 1;
    return data;
}

// X11 devdraw always uses the first 16x16 cursor. Pad each row to
// four bytes for the X11 bitmap stride without scaling the hotspot.
pub fn decodeX11(data: []const u8) !?Cursor2 {
    if (data.len != 73 and data.len != 337) return error.InvalidCursor;
    if (data[data.len - 1] != 0) return null;
    var c = Cursor2{
        .offset = .{ .x = std.mem.readInt(i32, data[0..4], .big), .y = std.mem.readInt(i32, data[4..8], .big) },
        .clr = @splat(0),
        .set = @splat(0),
    };
    for (0..16) |row| {
        @memcpy(c.clr[4 * row ..][0..2], data[8 + 2 * row ..][0..2]);
        @memcpy(c.set[4 * row ..][0..2], data[40 + 2 * row ..][0..2]);
    }
    return c;
}

pub fn decode(data: []const u8) !?Cursor2 {
    if (data.len != 73 and data.len != 337) return error.InvalidCursor;
    if (data[data.len - 1] != 0) return null;
    const at: usize = if (data.len == 73) 0 else 72;
    const offset: Point = .{
        .x = std.mem.readInt(i32, data[at..][0..4], .big),
        .y = std.mem.readInt(i32, data[at + 4 ..][0..4], .big),
    };
    if (data.len == 73) return scalecursor(.{ .offset = offset, .clr = data[8..40].*, .set = data[40..72].* });
    return .{ .offset = offset, .clr = data[80..208].*, .set = data[208..336].* };
}

test "old and paired cursor requests agree and arrow resets the pointer" {
    const c: Cursor = .{ .offset = .{ .x = -3, .y = -1 }, .clr = @splat(85), .set = @splat(3) };
    var pair = encode(c, null);
    try std.testing.expectEqualDeep(scalecursor(c), (try decode(&pair)).?);
    pair[72] = 0;
    try std.testing.expectEqualDeep(scalecursor(c), (try decode(pair[0..73])).?);
    try std.testing.expect(try decode(&encode(null, null)) == null);
    try std.testing.expectError(error.InvalidCursor, decode(pair[0..72]));
}

test "X11 keeps the first cursor of the pair with a padded bitmap stride" {
    const c: Cursor = .{ .offset = .{ .x = -3, .y = -1 }, .clr = @splat(85), .set = @splat(3) };
    var pair = encode(c, bigarrow);
    const x11 = (try decodeX11(&pair)).?;
    try std.testing.expectEqual(c.offset, x11.offset);
    try std.testing.expectEqualSlices(u8, &.{ 85, 85, 0, 0, 85, 85 }, x11.clr[0..6]);
    try std.testing.expectEqualSlices(u8, &.{ 3, 3, 0, 0 }, x11.set[60..64]);
    try std.testing.expectEqualDeep(bigarrow, (try decode(&pair)).?);
    pair[72] = 0;
    try std.testing.expectEqualDeep(x11, (try decodeX11(pair[0..73])).?);
    try std.testing.expect(try decodeX11(&encode(null, null)) == null);
}
