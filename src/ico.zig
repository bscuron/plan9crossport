// Windows icon collections. Each directory entry names one bottom-up bitmap
// and its one-bit transparency mask, or a PNG in newer files.
const std = @import("std");
const mem = @import("memdraw.zig");
const d = @import("draw.zig");
const Io = std.Io;
const Alloc = std.mem.Allocator;
const Str = []const u8;
const Args = []const [:0]const u8;
fn get(comptime T: type, data: Str, i: usize) T {
    return std.mem.readInt(T, data[i..][0..@sizeOf(T)], .little);
}
fn stride(w: usize, bits: usize) usize {
    return (w * bits + 31) / 32 * 4;
}
fn sample(row: Str, x: usize, bits: usize) u8 {
    const shift: u3 = @intCast(8 - bits - x * bits % 8);
    return (row[x * bits / 8] >> shift) & @as(u8, @intCast((@as(usize, 1) << @intCast(bits)) - 1));
}
fn frame(a: Alloc, data: Str, entry: Str, mask: bool, debug: bool) !mem.Image {
    const len: usize = get(u32, entry, 8);
    const off: usize = get(u32, entry, 12);
    if (off > data.len or len > data.len - off or len < 40) return error.BadIcon;
    const img = data[off..][0..len];
    if (std.mem.startsWith(u8, img, "\x89PNG\r\n\x1a\n")) {
        if (mask) return error.UnsupportedMask;
        return @import("png.zig").read(a, img, .{ .chan = d.RGB24 });
    }
    if (get(u32, img, 0) != 40 or get(u16, img, 12) != 1 or get(u32, img, 16) != 0) return error.BadIcon;
    const w: usize = get(u32, img, 4);
    const h: usize = get(u32, img, 8) / 2;
    if (w == 0 or h == 0 or w > 256 or h > 256) return error.InvalidDimensions;
    const bits: usize = get(u16, img, 14);
    switch (bits) {
        1, 2, 4, 8, 24, 32 => {},
        else => return error.BadDepth,
    }
    const n: usize = if (bits > 8) 0 else if (entry[2] != 0) entry[2] else @as(usize, 1) << @intCast(bits);
    const xor = 40 + 4 * n;
    const andoff = xor + stride(w, bits) * h;
    if (andoff > len or (bits != 32 and andoff + stride(w, 1) * h > len)) return error.Truncated;
    if (debug) std.debug.print("w {d} h {d} ncolor {d} bits {d} len {d} offset {d}\n", .{ w, h, n, bits, len, off });
    var map: [256]u8 = undefined;
    for (0..n) |i| {
        const pos = 40 + 4 * i;
        map[i] = d.rgb2cmap(img[pos + 2], img[pos + 1], img[pos]);
    }
    var result = try mem.Image.init(a, d.Rect(0, 0, @intCast(w), @intCast(h)), if (mask) d.GREY1 else if (bits <= 8) d.CMAP8 else d.RGB24);
    errdefer result.deinit();
    var alpha = false;
    if (bits == 32) for (0..w * h) |i| {
        if (img[xor + i * 4 + 3] != 0) {
            alpha = true;
            break;
        }
    };
    for (0..h) |y| {
        const row = img[xor + y * stride(w, bits) ..];
        const androw = if (andoff + stride(w, 1) * h <= len) img[andoff + y * stride(w, 1) ..] else "";
        for (0..w) |x| {
            const visible = if (alpha) row[x * 4 + 3] != 0 else androw.len == 0 or sample(androw, x, 1) == 0;
            const value: u32 = if (mask) @intFromBool(visible) else if (!visible) mem.encode(result.chan, 0xffffffff) else if (bits <= 8) blk: {
                const i = sample(row, x, bits);
                if (i >= n) return error.BadPalette;
                break :blk map[i];
            } else blk: {
                const p = row[x * (bits / 8) ..];
                break :blk @as(u32, p[2]) << 16 | @as(u32, p[1]) << 8 | p[0];
            };
            result.put(d.Pt(@intCast(x), @intCast(h - 1 - y)), value);
        }
    }
    return result;
}
pub fn read(a: Alloc, data: Str, mask: bool, debug: bool, out: *Io.Writer) !void {
    if (data.len < 6 or get(u32, data, 0) != 65536) return error.BadHeader;
    const count = get(u16, data, 4);
    if (count == 0 or count > (data.len - 6) / 16) return error.BadDirectory;
    for (0..count) |i| {
        var im = try frame(a, data, data[6 + i * 16 ..], mask, debug);
        defer im.deinit();
        try mem.writememimage(im, out);
    }
}
const Icon = struct {
    w: usize,
    h: usize,
    bits: usize,
    n: usize,
    data: []u8,
    fn init(a: Alloc, im: mem.Image) !Icon {
        const w: usize = @intCast(d.Dx(im.r));
        const h: usize = @intCast(d.Dy(im.r));
        if (w > 256 or h > 256) return error.InvalidDimensions;
        const grey = switch (im.chan) {
            d.GREY1, d.GREY2, d.GREY4, d.GREY8 => true,
            else => false,
        };
        const indices = try a.alloc(u8, w * h);
        defer a.free(indices);
        var used: [256]bool = @splat(false);
        for (indices, 0..) |*index, i| {
            const p = d.addpt(im.r.min, d.Pt(@intCast(i % w), @intCast(i / w)));
            index.* = if (im.chan == d.CMAP8) @intCast(im.pixel(p)) else if (grey) @intCast(im.rgba(p) >> 24) else @intCast(mem.encode(d.CMAP8, im.rgba(p)));
            used[index.*] = true;
        }
        var map: [256]u8 = undefined;
        var palette: [256]u32 = @splat(0);
        var colors: usize = 0;
        for (used, 0..) |active, i| {
            if (!active) continue;
            map[i] = @intCast(colors);
            palette[colors] = if (grey) @intCast(i * 0x010101) else d.cmap2rgb(@intCast(i));
            colors += 1;
        }
        const bits: usize = if (colors <= 2) 1 else if (colors <= 4) 2 else if (colors <= 16) 4 else 8;
        const n = @as(usize, 1) << @intCast(bits);
        const offset = 40 + 4 * n;
        const andoff = offset + stride(w, bits) * h;
        const data = try a.alloc(u8, andoff + stride(w, 1) * h);
        @memset(data, 0);
        std.mem.writeInt(u32, data[0..4], 40, .little);
        std.mem.writeInt(u32, data[4..8], @intCast(w), .little);
        std.mem.writeInt(u32, data[8..12], @intCast(2 * h), .little);
        data[12] = 1;
        data[14] = @intCast(bits);
        for (0..n) |i| std.mem.writeInt(u32, data[40 + 4 * i ..][0..4], palette[i], .little);
        for (indices, 0..) |index, i| {
            const x = i % w;
            const y = h - 1 - i / w;
            const shift: u3 = @intCast(8 - bits - x * bits % 8);
            data[offset + y * stride(w, bits) + x * bits / 8] |= map[index] << shift;
            if (im.rgba(d.addpt(im.r.min, d.Pt(@intCast(x), @intCast(i / w)))) & 255 == 0)
                data[andoff + y * stride(w, 1) + x / 8] |= @as(u8, 128) >> @intCast(x % 8);
        }
        return .{ .w = w, .h = h, .bits = bits, .n = n, .data = data };
    }
};
fn write(icons: []const Icon, out: *Io.Writer) !void {
    var offset: usize = 6 + 16 * icons.len;
    try out.writeAll("\x00\x00\x01\x00");
    try out.writeInt(u16, @intCast(icons.len), .little);
    for (icons) |icon| {
        if (offset > std.math.maxInt(u32)) return error.TooLarge;
        try out.writeAll(&.{ @truncate(icon.w), @truncate(icon.h), @truncate(icon.n), 0, 1, 0, @intCast(icon.bits), 0 });
        try out.writeInt(u32, @intCast(icon.data.len), .little);
        try out.writeInt(u32, @intCast(offset), .little);
        offset = try std.math.add(usize, offset, icon.data.len);
    }
    for (icons) |icon| try out.writeAll(icon.data);
}
pub fn extract(io: Io, a: Alloc, args: Args, out: *Io.Writer) !u8 {
    return run(io, a, args, false, out);
}
pub fn run(io: Io, a: Alloc, args: Args, encode: bool, out: *Io.Writer) !u8 {
    var debug = false;
    var mask = false;
    var files = args;
    while (files.len > 0 and files[0].len > 1 and files[0][0] == '-') {
        const flags = files[0][1..];
        files = files[1..];
        if (std.mem.eql(u8, flags, "-")) break;
        if (encode) return error.Usage;
        for (flags) |c| switch (c) {
            'd' => debug = true,
            'm' => mask = true,
            else => return error.Usage,
        };
    }
    if ((!encode and files.len > 1) or files.len > 65535) return error.Usage;
    var icons: std.ArrayList(Icon) = .empty;
    defer {
        for (icons.items) |icon| a.free(icon.data);
        icons.deinit(a);
    }
    try icons.ensureTotalCapacity(a, @max(files.len, 1));
    for (0..@max(files.len, 1)) |i| {
        const file = if (files.len == 0) Io.File.stdin() else try Io.Dir.cwd().openFile(io, files[i], .{});
        defer if (files.len > 0) file.close(io);
        var buf: [8192]u8 = undefined;
        var in = file.readerStreaming(io, &buf);
        if (!encode) {
            const data = try in.interface.allocRemaining(a, .unlimited);
            defer a.free(data);
            try read(a, data, mask, debug, out);
            return 0;
        }
        var im = try mem.readmemimage(a, &in.interface);
        defer im.deinit();
        icons.appendAssumeCapacity(try Icon.init(a, im));
    }
    try write(icons.items, out);
    return 0;
}
test "odd-width icons preserve palette indices on padded rows in a collection" {
    const a = std.testing.allocator;
    var encoded = Io.Writer.Allocating.init(a);
    defer encoded.deinit();
    var icons: [4]Icon = undefined;
    var count: usize = 0;
    defer for (icons[0..count]) |icon| a.free(icon.data);
    for ([_]usize{ 2, 4, 16, 32 }, 0..) |colors, i| {
        var im = try mem.Image.init(a, d.Rect(-3, 7, 30, 9), d.CMAP8);
        defer im.deinit();
        for (im.data, 0..) |*v, k| v.* = @intCast(k % colors);
        icons[i] = try Icon.init(a, im);
        count += 1;
        try std.testing.expectEqual(@as(usize, 1) << @intCast(i), icons[i].bits);
    }
    try write(&icons, &encoded.writer);
    var decoded = Io.Writer.Allocating.init(a);
    defer decoded.deinit();
    try read(a, encoded.written(), false, false, &decoded.writer);
    var r = Io.Reader.fixed(decoded.written());
    for ([_]usize{ 2, 4, 16, 32 }) |colors| {
        var im = try mem.readmemimage(a, &r);
        defer im.deinit();
        for (im.data, 0..) |v, k| try std.testing.expectEqual(@as(u8, @intCast(k % colors)), v);
    }
    try std.testing.expectEqual(0, r.bufferedLen());
}
test "icon mask is one for visible pixels and transparent pixels display as white" {
    const a = std.testing.allocator;
    var im = try mem.Image.init(a, d.Rect(0, 0, 2, 1), d.RGBA32);
    defer im.deinit();
    im.put(d.Pt(0, 0), 0xff);
    const icon = try Icon.init(a, im);
    defer a.free(icon.data);
    var encoded = Io.Writer.Allocating.init(a);
    defer encoded.deinit();
    try write(&.{icon}, &encoded.writer);
    const data = encoded.written();
    var mask = try frame(a, data, data[6..], true, false);
    defer mask.deinit();
    try std.testing.expectEqual(1, mask.pixel(d.Pt(0, 0)));
    try std.testing.expectEqual(0, mask.pixel(d.Pt(1, 0)));
    var view = try frame(a, data, data[6..], false, false);
    defer view.deinit();
    try std.testing.expectEqual(0xffffffff, view.rgba(d.Pt(1, 0)));
    try std.testing.expectError(error.BadIcon, frame(a, data[0 .. data.len - 1], data[6..], false, false));
}
