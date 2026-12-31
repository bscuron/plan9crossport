// Local files only. Decode the file's own byte order and word size.
const std = @import("std");
const Str = []const u8;
const Alloc = std.mem.Allocator;
const Endian = std.builtin.Endian;
const Segment = struct {
    kind: Str,
    base: u64,
    size: u64,
    offset: u64,
    zero: bool = false,
};
fn integer(bytes: Str, order: Endian) u64 {
    var v: u64 = 0;
    for (0..bytes.len) |i| v = v << 8 | bytes[if (order == .big) i else bytes.len - 1 - i];
    return v;
}
fn field(bytes: Str, off: u64, n: u64) !Str {
    if (off > bytes.len or n > bytes.len - off) return error.BadImage;
    return bytes[@intCast(off)..][0..@intCast(n)];
}
pub const Image = struct {
    filename: Str = "-",
    data: Str = "",
    elf: bool = false,
    machine: Str = "unknown",
    order: Endian = .little,
    ptr_size: u8 = 4,
    segments: []const Segment = &.{},

    pub fn init(a: Alloc, path: Str, data: Str) !Image {
        var result = Image{ .filename = path, .data = data };
        if (!std.mem.startsWith(u8, data, "\x7fELF")) {
            result.segments = try a.dupe(Segment, &.{.{ .kind = "data", .base = 0, .size = data.len, .offset = 0 }});
            return result;
        }
        const header = try field(data, 0, if (data.len > 4 and data[4] == 2) 64 else 52);
        const wide = switch (header[4]) {
            1 => false,
            2 => true,
            else => return error.BadImage,
        };
        const order: Endian = switch (header[5]) {
            1 => .little,
            2 => .big,
            else => return error.BadImage,
        };
        result.elf = true;
        result.order = order;
        result.ptr_size = if (wide) 8 else 4;
        result.machine = switch (integer(header[18..20], order)) {
            3 => "386",
            40 => "arm",
            62 => "amd64",
            183 => "arm64",
            243 => "riscv",
            else => "unknown",
        };
        const ph = integer(if (wide) header[32..40] else header[28..32], order);
        const size = integer(if (wide) header[54..56] else header[42..44], order);
        const count = integer(if (wide) header[56..58] else header[44..46], order);
        if (count != 0 and size < @as(u64, if (wide) 56 else 32)) return error.BadImage;
        const table = try field(data, ph, size * count);
        var segs: std.ArrayList(Segment) = .empty;
        for (0..@as(usize, @intCast(count))) |i| {
            const record = table[@intCast(i * size)..];
            if (integer(record[0..4], order) != 1) continue;
            const flags = integer(if (wide) record[4..8] else record[24..28], order);
            const off = integer(if (wide) record[8..16] else record[4..8], order);
            const base = integer(if (wide) record[16..24] else record[8..12], order);
            const bytes = integer(if (wide) record[32..40] else record[16..20], order);
            const length = integer(if (wide) record[40..48] else record[20..24], order);
            if (bytes > length or length > std.math.maxInt(u64) - base) return error.BadImage;
            _ = try field(data, off, bytes);
            if (bytes != 0) try segs.append(a, .{ .kind = if (flags & 1 != 0) "text" else "data", .base = base, .offset = off, .size = bytes });
            if (length > bytes) try segs.append(a, .{ .kind = "zero", .base = base + bytes, .offset = 0, .size = length - bytes, .zero = true });
        }
        result.segments = try segs.toOwnedSlice(a);
        return result;
    }
    pub fn read(im: Image, at: u64, n: usize) !u64 {
        if (n > 8) return error.Unmapped;
        var bytes: [8]u8 = undefined;
        for (0..n) |i| {
            const pos = std.math.add(u64, at, i) catch return error.Unmapped;
            for (im.segments) |seg| {
                if (pos < seg.base or pos - seg.base >= seg.size) continue;
                bytes[i] = if (seg.zero) 0 else im.data[@intCast(seg.offset + (pos - seg.base))];
                break;
            } else return error.Unmapped;
        }
        return integer(bytes[0..n], im.order);
    }
    pub fn nameAt(_: Image, _: u64) ?Str {
        return null;
    }
    pub fn symbol(_: Image, _: Str) ?u64 {
        return null;
    }
    pub fn maps(im: Image, out: *std.Io.Writer) !void {
        for ("?/") |c| {
            try out.print("{c} map           \t`{s}'\n", .{ c, if (c == '?') im.filename else "-" });
            for (im.segments) |seg| {
                try out.print("{s}       \t", .{seg.kind});
                for ([_]u64{ seg.base, seg.base + seg.size, seg.offset }) |v| {
                    var buf: [24]u8 = undefined;
                    const text = if (v == 0) "0" else try std.fmt.bufPrint(&buf, "0x{x}", .{v});
                    try out.print("{s:<16} ", .{text});
                }
                try out.print("{s}\n", .{if (seg.zero) "" else im.filename});
            }
        }
    }
};
test "raw image and short ELF" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const im = try Image.init(arena.allocator(), "data", "ABCD");
    try std.testing.expectEqual(@as(u64, 0x44434241), try im.read(0, 4));
    try std.testing.expectError(error.Unmapped, im.read(2, 4));
    try std.testing.expectError(error.BadImage, Image.init(arena.allocator(), "bad", "\x7fELF"));
}
