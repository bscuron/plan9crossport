const std = @import("std");
const ppm = @import("ppm.zig");
const mem = @import("memdraw.zig");
const Str = []const u8;

fn le(comptime T: type, bytes: Str, offset: usize) T {
    return std.mem.readInt(T, bytes[offset..][0..@sizeOf(T)], .little);
}
const Pixels = struct {
    bytes: Str,
    palette: Str,
    entry: usize,
    depth: u16,
    height: usize,
    stride: usize,
    bottom_up: bool,
    masks: [3]u32,
    pub fn pixel(p: Pixels, x: usize, y: usize) ![3]i32 {
        const start = (if (p.bottom_up) p.height - y - 1 else y) * p.stride;
        const row = p.bytes[start..][0..p.stride];
        if (p.depth <= 8) {
            const shift: u3 = @intCast(8 - p.depth - x * p.depth % 8);
            const index = (row[x * p.depth / 8] >> shift) & @as(u8, @intCast((@as(u16, 1) << @intCast(p.depth)) - 1));
            const off = index * p.entry;
            if (off + 3 > p.palette.len) return error.BadPalette;
            return .{ p.palette[off + 2], p.palette[off + 1], p.palette[off] };
        }
        const off = x * (p.depth / 8);
        if (p.depth == 24) return .{ row[off + 2], row[off + 1], row[off] };
        const v: u32 = if (p.depth == 16) le(u16, row, off) else le(u32, row, off);
        var rgb: [3]i32 = undefined;
        for (p.masks, 0..) |mask, i| {
            if (mask == 0) return error.BadMask;
            rgb[i] = @intCast(((v & mask) << @intCast(@clz(mask))) >> 24);
        }
        return rgb;
    }
};
fn unroll(a: std.mem.Allocator, src: Str, width: usize, height: usize, depth: u16) ![]u8 {
    const dst = try a.alloc(u8, try std.math.mul(usize, width, height));
    errdefer a.free(dst);
    @memset(dst, 0);
    var pos: usize = 0;
    var x: usize = 0;
    var y: usize = 0;
    while (pos + 2 <= src.len and y < height) {
        const count = src[pos];
        const code = src[pos + 1];
        pos += 2;
        if (count == 0) switch (code) {
            0 => {
                x = 0;
                y += 1;
                continue;
            },
            1 => return dst,
            2 => {
                if (pos + 2 > src.len) return error.Truncated;
                x += src[pos];
                y += src[pos + 1];
                pos += 2;
                continue;
            },
            else => {},
        };
        const n: usize = if (count == 0) code else count;
        if (x + n > width) return error.BadRun;
        const length = if (count == 0) (n * depth + 7) / 8 else 0;
        if (pos + length > src.len) return error.Truncated;
        for (0..n) |i| {
            const value = if (count != 0) code else src[pos + i * depth / 8];
            dst[y * width + x + i] = if (depth == 8) value else if (i % 2 == 0) value >> 4 else value & 15;
        }
        pos += length + (length & 1);
        x += n;
    }
    if (y != height) return error.Truncated;
    return dst;
}
pub fn read(a: std.mem.Allocator, bytes: Str, opt: ppm.Options) !mem.Image {
    if (!std.mem.startsWith(u8, bytes, "BM")) return error.BadBitmapMagic;
    if (bytes.len < 26) return error.BadBitmap;
    const offset: usize = le(u32, bytes, 10);
    const size: usize = le(u32, bytes, 14);
    const old = size == 12;
    if ((!old and size < 40) or size > bytes.len - 14 or offset < 14 + size or offset > bytes.len) return error.BadHeader;
    const width: u32 = if (old) le(u16, bytes, 18) else le(u32, bytes, 18);
    const h: i32 = if (old) le(u16, bytes, 20) else le(i32, bytes, 22);
    const height = @abs(h);
    if (width == 0 or width > 0x7fffffff or height == 0 or height > 0x7fffffff) return error.BadDimensions;
    const depth = le(u16, bytes, if (old) 24 else 28);
    switch (depth) {
        1, 4, 8, 16, 24, 32 => {},
        else => return error.BadDepth,
    }
    const mode = if (old) 0 else le(u32, bytes, 30);
    var p = Pixels{ .bytes = bytes[offset..], .palette = bytes[14 + size .. offset], .entry = if (old) 3 else 4, .depth = depth, .height = height, .stride = (@as(usize, width) * depth + 31) / 32 * 4, .bottom_up = h > 0, .masks = if (depth == 16) .{ 0x7c00, 0x3e0, 31 } else .{ 0xff0000, 0xff00, 255 } };
    // The pinned LP64 reader seeks to sizeof(Infohdr) + DIB size for
    // indexed colors. Preserve its offset and EOF fill without out-of-bounds reads.
    var colors: [1024]u8 = @splat(255);
    if (depth < 16) {
        const start = @min(bytes.len, size + 104);
        const n = @min(colors.len, bytes.len - start);
        @memcpy(colors[0..n], bytes[start..][0..n]);
        p.palette = &colors;
        p.entry = 4;
    }
    if (depth == 16) p.stride = @as(usize, width) * 2;
    var decoded: ?[]u8 = null;
    defer if (decoded) |buf| a.free(buf);
    switch (mode) {
        0 => {},
        1, 2 => {
            if ((mode == 1 and depth != 8) or (mode == 2 and depth != 4)) return error.BadDepth;
            decoded = try unroll(a, p.bytes, width, height, depth);
            p.bytes = decoded.?;
            p.depth = 8;
            p.stride = width;
        },
        3 => {
            if (offset < 66 or (depth != 16 and depth != 32)) return error.BadMask;
            for (&p.masks, 0..) |*mask, i| mask.* = le(u32, bytes, 54 + 4 * i);
        },
        else => return error.BadCompression,
    }
    if (p.stride > p.bytes.len / height) return error.Truncated;
    return ppm.convert(a, width, height, false, opt, p);
}
test "RLE4 absolute, alternating and row padding" {
    const a = std.testing.allocator;
    const raw = try unroll(a, &.{ 0, 5, 0x12, 0x34, 0x50, 0, 0, 0, 5, 0x67, 0, 1 }, 5, 2, 4);
    defer a.free(raw);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4, 5, 6, 7, 6, 7, 6 }, raw);
}
