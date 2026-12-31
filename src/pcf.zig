// X11 Portable Compiled Format. Keep the packed source tables and expand
// individual 32-character blocks only when a reader needs them.
const Pcf = @This();
const std = @import("std");
const Io = std.Io;
const Alloc = std.mem.Allocator;
const Str = []const u8;
const Endian = std.builtin.Endian;
const font = @import("font.zig");
const draw = @import("draw.zig");
const mem = @import("memdraw.zig");
const Metric = struct { left: i16, right: i16, width: i16, ascent: i16, descent: i16 };
const Section = struct {
    flags: u32,
    bytes: Str,
    fn order(s: Section) Endian {
        return if (s.flags & 4 == 0) .little else .big;
    }
};
metrics: []Metric,
offsets: []u32,
pixels: Str,
flags: u32,
encoding: []u16,
ascent: i32,
height: i32,
// X11 logical line metrics can be smaller than the tallest glyphs.
line: ?Line = null,
const Line = struct { ascent: i32, height: i32 };

fn metric(r: *Io.Reader, section: Section) !Metric {
    var values: [5]i16 = undefined;
    const compressed = section.flags & 256 != 0;
    for (&values) |*v| v.* = if (compressed) @as(i16, try r.takeByte()) - 128 else try r.takeInt(i16, section.order());
    if (!compressed) _ = try r.take(2);
    return .{ .left = values[0], .right = values[1], .width = values[2], .ascent = values[3], .descent = values[4] };
}
pub fn open(io: Io, a: Alloc, path: Str) !Pcf {
    const file = try Io.Dir.cwd().readFileAlloc(io, path, a, .limited(32 << 20));
    if (!std.mem.startsWith(u8, file, "\x1f\x8b")) return parse(a, file);
    var r = Io.Reader.fixed(file);
    const flate = std.compress.flate;
    const window = try a.alloc(u8, flate.max_window_len);
    defer a.free(window);
    var decoder = flate.Decompress.init(&r, .gzip, window);
    const bytes = try decoder.reader.allocRemaining(a, .limited(32 << 20));
    return parse(a, bytes);
}
fn parse(a: Alloc, data: Str) !Pcf {
    var src = Io.Reader.fixed(data);
    if (!std.mem.eql(u8, try src.take(4), "\x01fcp")) return error.BadPcf;
    const n = try src.takeInt(u32, .little);
    var sections: [6]?Section = @splat(null);
    var line: ?Line = null;
    for (0..n) |_| {
        const ty = try src.takeInt(u32, .little);
        const flags = try src.takeInt(u32, .little);
        const len = try src.takeInt(u32, .little);
        const offset = try src.takeInt(u32, .little);
        if (ty == 2 or ty == 256) {
            // Some PCFs omit padding on the final accelerator table.
            if (offset > data.len or data.len - offset < 20 or len < 20) return error.BadPcf;
            const order: Endian = if (flags & 4 == 0) .little else .big;
            const section = data[offset..][0..20];
            const up = std.mem.readInt(i32, section[12..16], order);
            const down = std.mem.readInt(i32, section[16..20], order);
            if (up > 0 and up <= 255 and down >= 0 and down <= 255 and (ty == 256 or line == null))
                line = .{ .ascent = up, .height = up + down };
            continue;
        }
        if (ty != 4 and ty != 8 and ty != 32) continue;
        if (offset >= data.len or len < 4 or len > data.len - offset) return error.BadPcf;
        sections[@ctz(ty)] = .{ .flags = flags, .bytes = data[offset..][4..len] };
    }
    const m = sections[2] orelse return error.BadPcf;
    const b = sections[3] orelse return error.BadPcf;
    const e = sections[5] orelse return error.BadPcf;
    var mr = Io.Reader.fixed(m.bytes);
    const count = if (m.flags & 256 != 0) @as(u32, try mr.takeInt(u16, m.order())) else try mr.takeInt(u32, m.order());
    if (count == 0 or count > 65536) return error.BadPcf;
    const metrics = try a.alloc(Metric, count);
    var ascent: i32 = 0;
    var descent: i32 = 0;
    for (metrics) |*v| {
        v.* = try metric(&mr, m);
        if (v.right < v.left or @as(i32, v.right) - v.left > 255 or @as(i32, v.ascent) + v.descent < 0) return error.BadPcf;
        ascent = @max(ascent, v.ascent);
        descent = @max(descent, v.descent);
    }
    if (ascent + descent <= 0 or ascent + descent > 255) return error.BadPcf;
    var br = Io.Reader.fixed(b.bytes);
    if (try br.takeInt(u32, b.order()) != count) return error.BadPcf;
    const offsets = try a.alloc(u32, count);
    for (offsets) |*v| v.* = try br.takeInt(u32, b.order());
    var sizes: [4]u32 = undefined;
    for (&sizes) |*v| v.* = try br.takeInt(u32, b.order());
    const pixels = try br.take(sizes[b.flags & 3]);
    var er = Io.Reader.fixed(e.bytes);
    const x0 = try er.takeInt(u16, e.order());
    const x1 = try er.takeInt(u16, e.order());
    const y0 = try er.takeInt(u16, e.order());
    const y1 = try er.takeInt(u16, e.order());
    if (x0 > x1 or y0 > y1 or x1 > 255 or y1 > 255) return error.BadPcf;
    _ = try er.take(2);
    const encoding = try a.alloc(u16, (@as(usize, y1) + 1) * 256);
    @memset(encoding, 65535);
    for (y0..y1 + 1) |y| for (x0..x1 + 1) |x| {
        const index = try er.takeInt(u16, e.order());
        if (index != 65535 and index >= count) return error.BadPcf;
        encoding[y * 256 + x] = index;
    };
    return .{ .line = line, .metrics = metrics, .offsets = offsets, .pixels = pixels, .flags = b.flags, .encoding = encoding, .ascent = ascent, .height = ascent + descent };
}
pub fn block(p: Pcf, a: Alloc, lo: u21) !font.Subfont {
    const indices = p.encoding[lo..][0..32];
    const table = try a.alloc(u8, 33 * 6);
    @memset(table, 0);
    var width: u16 = 0;
    for (indices, 0..) |idx, i| {
        const ch = table[i * 6 ..];
        std.mem.writeInt(u16, ch[0..2], width, .little);
        if (idx == 65535) continue;
        const m = p.metrics[idx];
        width += @intCast(m.right - m.left);
        ch[2] = @intCast(p.ascent - m.ascent);
        ch[3] = @intCast(p.ascent + m.descent);
        ch[4] = @bitCast(std.math.lossyCast(i8, m.left));
        ch[5] = std.math.lossyCast(u8, m.width);
    }
    std.mem.writeInt(u16, table[192..194], width, .little);
    var image = try mem.Image.init(a, draw.Rect(0, 0, @max(width, 1), p.height), draw.GREY1);
    errdefer image.deinit();
    const pad = @as(usize, 1) << @as(u2, @truncate(p.flags));
    const unit = @as(usize, 1) << @as(u2, @truncate(p.flags >> 4));
    const msb = p.flags & 8 != 0;
    const reverse = msb != (p.flags & 4 != 0);
    for (indices, 0..) |idx, i| {
        if (idx == 65535) continue;
        const m = p.metrics[idx];
        const x0 = std.mem.readInt(u16, table[6 * i ..][0..2], .little);
        const w: usize = @intCast(m.right - m.left);
        const stride = std.mem.alignForward(usize, (w + 7) / 8, pad);
        const start = p.offsets[idx];
        if (start > p.pixels.len) return error.BadPcf;
        const pix = p.pixels[start..];
        for (0..@intCast(m.ascent + m.descent)) |y| for (0..w) |x| {
            const offset = (y * stride + x / 8) ^ (if (reverse) unit - 1 else 0);
            if (offset >= pix.len) return error.BadPcf;
            const shift: u3 = @truncate(if (msb) 7 - x % 8 else x % 8);
            if ((pix[offset] >> shift) & 1 != 0) image.put(draw.Pt(@intCast(x0 + x), @as(i32, @intCast(y)) + p.ascent - m.ascent), 1);
        };
    }
    return .{ .bits = image, .table = table, .ascent = p.ascent };
}

test "one compressed metric, LSB-first bitmap and sparse encoding" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var buf: [160]u8 = undefined;
    var w = Io.Writer.fixed(&buf);
    try w.writeAll("\x01fcp");
    // One three-pixel glyph at code point 65, with one byte of padding.
    for ([_]u32{ 4, 4, 256, 12, 72, 8, 0, 31, 84, 32, 0, 16, 115, 256, 4, 100, 131 }) |n| try w.writeInt(u32, n, .little);
    try w.writeInt(u32, 256, .little);
    try w.writeAll(&.{ 1, 0, 128, 131, 132, 131, 128, 0 });
    for ([_]u32{ 0, 1, 0, 3, 6, 12, 24 }) |n| try w.writeInt(u32, n, .little);
    try w.writeAll(&.{ 2, 5, 7 });
    try w.writeInt(u32, 0, .little);
    for ([_]u16{ 65, 65, 0, 0, 65, 0 }) |n| try w.writeInt(u16, n, .little);
    // BDF accelerators specify logical line metrics independently of ink.
    // A padded table size can extend past EOF. Only the header is needed.
    try w.writeInt(u32, 4, .little);
    try w.splatByteAll(0, 8);
    try w.writeInt(i32, 13, .big);
    try w.writeInt(i32, 2, .big);
    const pcf = try parse(a, w.buffered());
    try t.expectEqual(13, pcf.line.?.ascent);
    try t.expectEqual(15, pcf.line.?.height);
    try t.expectEqual(3, pcf.height);
    try t.expectError(error.BadPcf, parse(a, w.buffered()[0..150]));
    const sf = try pcf.block(a, 64);
    try t.expectEqual(4, sf.table[11]);
    try t.expectEqualSlices(u8, &.{ 0x40, 0xa0, 0xe0 }, sf.bits.data);
    try t.expectError(error.BadPcf, parse(a, w.buffered()[0..100]));
}
