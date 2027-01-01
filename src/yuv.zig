// Abekas A66 PAL and NTSC frames. The optional low bits follow all the
// high bytes, packed in groups of four for Cb Y1 Cr Y2.
const std = @import("std");
const ppm = @import("ppm.zig");
const mem = @import("memdraw.zig");
const width = 720;
const Frame = struct {
    high: []const u8,
    low: []const u8,
    fn sample(f: Frame, i: usize) i32 {
        const main = @as(i32, f.high[i]) << 2;
        if (f.low.len == 0) return main;
        // The pinned reader includes all earlier bits of the group in the OR.
        return main | (f.low[i / 4] >> @intCast(6 - 2 * (i % 4)));
    }
    fn clip(n: i32) i32 {
        return std.math.clamp(n >> 18, 0, 255);
    }
    pub fn pixel(f: Frame, x: usize, y: usize) ![3]i32 {
        const i = (y * width + x) * 2;
        const start = i & ~@as(usize, 3);
        const cb = f.sample(start) - 512;
        const cr = f.sample(start + 2) - 512;
        const luma = (f.sample(i + 1) - 64) * 76310;
        return .{ clip(luma + 104635 * cr), clip(luma - 25690 * cb - 53294 * cr), clip(luma + 132278 * cb) };
    }
};
fn lines(size: u64) ?u32 {
    return switch (size) {
        width * 576 * 2, width * 576 * 5 / 2 => 576,
        width * 486 * 2, width * 486 * 5 / 2 => 486,
        else => null,
    };
}

// Breadyuv selects the frame format from dirfstat before consuming
// input. A pipe with no reported length is not a sized frame.
pub fn frameBytes(io: std.Io, a: std.mem.Allocator, file: std.Io.File, reader: *std.Io.Reader) ![]const u8 {
    const size = file.length(io) catch |err| blk: {
        if (err == error.Canceled) return err;
        std.debug.print("cannot stat input, assuming 720x576x10bit\n", .{});
        break :blk width * 576 * 5 / 2;
    };
    if (lines(size) == null) return "";
    const buf = try a.alloc(u8, @intCast(size));
    errdefer a.free(buf);
    if (try reader.readSliceShort(buf) != size) {
        a.free(buf);
        return "";
    }
    return buf;
}

pub fn read(a: std.mem.Allocator, bytes: []const u8, opt: ppm.Options) !mem.Image {
    const height = lines(bytes.len) orelse return error.BadFrameSize;
    const base = width * height * 2;
    return ppm.convert(a, width, height, false, opt, Frame{ .high = bytes[0..base], .low = bytes[base..] });
}
test "shared chroma, video levels and 10-bit low plane" {
    const t = std.testing;
    var frame = Frame{ .high = &.{ 128, 16, 128, 235 }, .low = "" };
    try t.expectEqual([3]i32{ 0, 0, 0 }, try frame.pixel(0, 0));
    try t.expectEqual([3]i32{ 255, 255, 255 }, try frame.pixel(1, 0));
    frame.low = &.{0xe7};
    try t.expectEqual(@as(i32, 515), frame.sample(0));
    try t.expectEqual(@as(i32, 78), frame.sample(1));
    try t.expectError(error.BadFrameSize, read(t.allocator, "", .{}));
}
