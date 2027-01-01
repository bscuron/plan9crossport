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
    legacy_masks: bool = false,
    runs: ?[]const u16 = null,
    // The indexed and 24-bit loaders read one byte at a time and
    // cast Bgetc's EOF to uchar. The 16/32-bit loaders use Bread.
    fn byteAt(p: Pixels, offset: usize) u8 {
        return if (offset < p.bytes.len) p.bytes[offset] else 255;
    }
    pub fn pixel(p: Pixels, x: usize, y: usize) ![3]i32 {
        const start = (if (p.bottom_up) p.height - y - 1 else y) * p.stride;
        if (p.depth <= 8) {
            const index: usize = if (p.runs) |runs| runs[start + x] else blk: {
                const shift: u3 = @intCast(8 - p.depth - x * p.depth % 8);
                break :blk (p.byteAt(start + x * p.depth / 8) >> shift) & @as(u8, @intCast((@as(u16, 1) << @intCast(p.depth)) - 1));
            };
            if (index == skipped) return @splat(0);
            const off = index * p.entry;
            if (off + 3 > p.palette.len) return error.BadPalette;
            return .{ p.palette[off + 2], p.palette[off + 1], p.palette[off] };
        }
        const off = x * (p.depth / 8);
        if (p.depth == 24) return .{ p.byteAt(start + off + 2), p.byteAt(start + off + 1), p.byteAt(start + off) };
        const row = p.bytes[start..][0..p.stride];
        var v: u32 = if (p.depth == 16) le(u16, row, off) else le(u32, row, off);
        // load_32 uses c[1] for both the second and high bytes.
        if (p.legacy_masks and p.depth == 32) v = (v & 0xffffff) | (@as(u32, row[off + 1]) << 24);
        var rgb: [3]i32 = undefined;
        for (p.masks, 0..) |mask, i| {
            if (mask == 0) {
                if (!p.legacy_masks) return error.BadMask;
                rgb[i] = 0;
                continue;
            }
            rgb[i] = @intCast(((v & mask) << @intCast(@clz(mask))) >> 24);
        }
        return rgb;
    }
};
// RLE skips leave the calloc'd RGB buffer black, independently of
// palette entry zero. Reserve an index outside the 8-bit palette.
const skipped = 256;
fn unroll(a: std.mem.Allocator, src: Str, width: usize, height: usize, depth: u16) ![]u16 {
    const dst = try a.alloc(u16, try std.math.mul(usize, width, height));
    errdefer a.free(dst);
    @memset(dst, skipped);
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
    return decode(a, bytes, opt, .library);
}
pub fn readCommand(a: std.mem.Allocator, bytes: Str, opt: ppm.Options) !mem.Image {
    return decode(a, bytes, opt, .file);
}
pub fn readPipe(a: std.mem.Allocator, bytes: Str, opt: ppm.Options) !mem.Image {
    return decode(a, bytes, opt, .pipe);
}
fn decode(a: std.mem.Allocator, bytes: Str, opt: ppm.Options, input: enum { library, file, pipe }) !mem.Image {
    const legacy = input != .library;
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
        else => {
            if (!legacy) return error.BadDepth;
            // ReadBMP leaves its calloc'd RGB buffer untouched when
            // there is no loader for this bit depth.
            if (@as(u64, width) * height > 64 * 1024 * 1024) return error.ImageTooLarge;
            const Black = struct {
                pub fn pixel(_: @This(), _: usize, _: usize) ![3]i32 {
                    return @splat(0);
                }
            };
            return ppm.convert(a, width, height, false, opt, Black{});
        },
    }
    const mode = if (old) 0 else le(u32, bytes, 30);
    var p = Pixels{ .bytes = bytes[offset..], .palette = bytes[14 + size .. offset], .entry = if (old) 3 else 4, .depth = depth, .height = height, .stride = (@as(usize, width) * depth + 31) / 32 * 4, .bottom_up = h > 0, .masks = if (depth == 16) .{ 0x7c00, 0x3e0, 31 } else .{ 0xff0000, 0xff00, 255 } };
    // The pinned LP64 reader seeks to sizeof(Infohdr) + DIB size for
    // indexed colors. Preserve its offset and EOF fill without out-of-bounds reads.
    var colors: [1024]u8 = @splat(255);
    const bitfields = mode == 3 and (depth == 16 or depth == 32);
    // For very short bitfield files C seeks past EOF and uses an
    // uninitialized pixel buffer. Keep the conventional masks there.
    const legacy_masks = legacy and bitfields and bytes.len >= size + 104 + 12;
    if (depth < 16 or legacy_masks) {
        const start = @min(bytes.len, size + 104);
        const n = @min(colors.len, bytes.len - start);
        @memcpy(colors[0..n], bytes[start..][0..n]);
        p.palette = &colors;
        p.entry = 4;
        if (input == .pipe and depth <= 8 and mode == 0) {
            // Bgetc alternates Bracteof and Bractive on repeated EOF.
            // After an odd number of missing palette bytes Bseek drops
            // the buffer, then fails to rewind the pipe to the pixels.
            const important = if (old) 0 else le(u32, bytes, 50);
            const entries = if (important == 0) @as(usize, 1) << @intCast(depth) else @min(important, 256);
            if ((entries * 4 -| n) % 2 != 0) p.bytes = "";
        }
    }
    if (depth == 16) p.stride = @as(usize, width) * 2;
    defer if (p.runs) |buf| a.free(buf);
    if ((mode == 1 and depth == 8) or (mode == 2 and depth == 4)) {
        p.runs = try unroll(a, p.bytes, width, height, depth);
        p.stride = width;
    } else if (legacy_masks) {
        // The pinned LP64 reader loads masks as B,G,R palette entries.
        p.legacy_masks = true;
        for (&p.masks, 0..) |*mask, i| {
            const at = 4 * (2 - i);
            mask.* = if (depth == 16) le(u16, &colors, at) else le(u32, &colors, at);
        }
    } else if (bitfields) {
        if (offset < 66) return error.BadMask;
        for (&p.masks, 0..) |*mask, i| mask.* = le(u32, bytes, 54 + 4 * i);
    } else if (!legacy and mode != 0) return error.BadCompression;
    if (p.runs == null and p.stride > p.bytes.len / height) {
        if (!legacy or depth == 16 or depth == 32) return error.Truncated;
        // Do not let a short header trigger an unbounded EOF fill.
        if (@as(u64, width) * height > 64 * 1024 * 1024) return error.ImageTooLarge;
    }
    return ppm.convert(a, width, height, false, opt, p);
}
test "RLE4 absolute, alternating and row padding" {
    const a = std.testing.allocator;
    const raw = try unroll(a, &.{ 0, 5, 0x12, 0x34, 0x50, 0, 0, 0, 5, 0x67, 0, 1 }, 5, 2, 4);
    defer a.free(raw);
    try std.testing.expectEqualSlices(u16, &.{ 1, 2, 3, 4, 5, 6, 7, 6, 7, 6 }, raw);
}

test "BMP skips leave black rather than palette entry zero" {
    const a = std.testing.allocator;
    const raw = try unroll(a, &.{ 1, 0, 0, 2, 1, 0, 1, 255, 0, 1 }, 4, 1, 8);
    defer a.free(raw);
    try std.testing.expectEqualSlices(u16, &.{ 0, skipped, 255, skipped }, raw);
}

test "BMP short bitfields keep standard masks" {
    const a = std.testing.allocator;
    var bytes: [70]u8 = @splat(0);
    @memcpy(bytes[0..2], "BM");
    bytes[10] = 66;
    bytes[14] = 40;
    bytes[18] = 1;
    bytes[22] = 1;
    bytes[26] = 1;
    bytes[28] = 32;
    bytes[30] = 3;
    bytes[56] = 255;
    bytes[59] = 255;
    bytes[62] = 255;
    @memcpy(bytes[66..70], "abcd");
    var im = try readCommand(a, &bytes, .{ .chan = @import("draw.zig").RGB24 });
    defer im.deinit();
    try std.testing.expectEqualSlices(u8, "abc", im.data);
}

test "only the BMP command fills missing bytes and unhandled depths" {
    const t = std.testing;
    var bytes: [56]u8 = @splat(0);
    @memcpy(bytes[0..2], "BM");
    bytes[10] = 54;
    bytes[14] = 40;
    bytes[18] = 1;
    bytes[22] = 1;
    bytes[26] = 1;
    bytes[28] = 24;
    @memcpy(bytes[54..], "ab");
    const opt = ppm.Options{ .chan = @import("draw.zig").RGB24 };
    try t.expectError(error.Truncated, read(t.allocator, &bytes, opt));
    var padded = try readCommand(t.allocator, &bytes, opt);
    defer padded.deinit();
    try t.expectEqualSlices(u8, "ab\xff", padded.data);
    bytes[28] = 2;
    try t.expectError(error.BadDepth, read(t.allocator, &bytes, opt));
    var blank = try readCommand(t.allocator, &bytes, opt);
    defer blank.deinit();
    try t.expectEqualSlices(u8, &.{ 0, 0, 0 }, blank.data);
}
