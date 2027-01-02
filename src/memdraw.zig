const std = @import("std");
const Io = std.Io;
const draw = @import("draw.zig");
const R = draw.Rectangle;
const P = draw.Point;
const Alloc = std.mem.Allocator;

/// Borrowed for one drawing command. Scan conversion uses the window's
/// logical clip, then each span passes through the parent layers.
pub const LayerTarget = struct {
    context: *anyopaque,
    target: u32,
    source: u32,
    clipr: R,
    clip: *const fn (*const LayerTarget, ?Image, *R, *P, *P) anyerror!bool,
};

/// Native Plan 9 scanlines, byte aligned and packed from the most significant
/// bit for sub-byte pixels. Multibyte pixels are little endian.
pub const Image = struct {
    a: Alloc,
    r: R,
    clipr: R,
    repl: bool = false,
    chan: u32,
    depth: u8,
    stride: usize,
    data: []u8,
    // bytesperline can include one byte beyond the last pixel to the
    // left of x=0. Keep this byte per row without changing pixel stride.
    padding: []u8 = &.{},
    layer_target: ?*const LayerTarget = null,
    // Set on borrowed layer sources only. Composite primitives call
    // memimagedraw once per span, glyph or mask with the actual read area.
    layer_source: ?struct {
        context: *anyopaque,
        id: u64,
        save: *const fn (*anyopaque, u64, R) void,
    } = null,

    pub fn init(a: Alloc, r: R, chan: u32) !Image {
        const depth = draw.chantodepth(chan);
        if (depth == 0) return error.InvalidChannel;
        const w = @as(i64, r.max.x) - r.min.x;
        const h = @as(i64, r.max.y) - r.min.y;
        if (w <= 0 or h <= 0 or w > std.math.maxInt(i32) or h > std.math.maxInt(i32)) return error.InvalidRectangle;
        // Internal rows contain only bytes intersecting the rectangle.
        // Plan 9 file rows may include a trailing byte left of x=0.
        const stride: usize = @intCast(-@divFloor(-@as(i64, r.max.x) * depth, 8) - @divFloor(@as(i64, r.min.x) * depth, 8));
        const size = try std.math.mul(usize, stride, @intCast(h));
        const data = try a.alloc(u8, size);
        errdefer a.free(data);
        const padding = try a.alloc(u8, if (draw.bytesperline(r, depth) > stride) @intCast(h) else 0);
        @memset(data, 0);
        @memset(padding, 0);
        return .{ .a = a, .r = r, .clipr = r, .chan = chan, .depth = depth, .stride = stride, .data = data, .padding = padding };
    }
    pub fn deinit(im: *Image) void {
        im.a.free(im.padding);
        im.a.free(im.data);
        im.* = undefined;
    }
    fn bit(im: Image, p: P) usize {
        std.debug.assert(draw.ptinrect(p, im.r));
        const row: usize = @intCast(p.y - im.r.min.y);
        const x: usize = @intCast(p.x - im.r.min.x);
        return row * im.stride * 8 + x * im.depth + @as(usize, @intCast(@mod(@as(i64, im.r.min.x) * im.depth, 8)));
    }
    fn byteAddress(im: Image, p: P) usize {
        return @intFromPtr(im.data.ptr) + im.bit(p) / 8;
    }
    fn sharesStorage(im: Image, other: Image) bool {
        const a = @intFromPtr(im.data.ptr);
        const b = @intFromPtr(other.data.ptr);
        return a < b + other.data.len and b < a + im.data.len;
    }
    pub fn pixel(im: Image, p: P) u32 {
        const offset = im.bit(p);
        const index = offset / 8;
        if (im.depth < 8) {
            const shift: u3 = @intCast(8 - im.depth - offset % 8);
            return (im.data[index] >> shift) & ((@as(u32, 1) << @intCast(im.depth)) - 1);
        }
        var v: u32 = 0;
        for (im.data[index..][0 .. im.depth / 8], 0..) |byte, i| v |= @as(u32, byte) << @intCast(i * 8);
        return v;
    }
    pub fn put(im: Image, p: P, v: u32) void {
        const offset = im.bit(p);
        const index = offset / 8;
        if (im.depth < 8) {
            const shift: u3 = @intCast(8 - im.depth - offset % 8);
            const mask: u8 = ((@as(u8, 1) << @intCast(im.depth)) - 1) << shift;
            im.data[index] = (im.data[index] & ~mask) | (@as(u8, @truncate(v)) << shift & mask);
        } else for (im.data[index..][0 .. im.depth / 8], 0..) |*byte, i| {
            byte.* = @truncate(v >> @intCast(i * 8));
        }
    }
    pub fn rgba(im: Image, p: P) u32 {
        return decode(im.chan, im.pixel(p));
    }
    /// `r` must already lie inside im.r; `v` is an encoded pixel.
    pub fn fillRows(im: Image, r: R, v: u32) void {
        if (r.max.x <= r.min.x or r.max.y <= r.min.y) return;
        var y = r.min.y;
        while (y < r.max.y) : (y += 1) {
            if (im.depth == 32) {
                const start = im.bit(draw.Pt(r.min.x, y)) / 8;
                const row = std.mem.bytesAsSlice(u32, im.data[start..][0 .. @as(usize, @intCast(r.max.x - r.min.x)) * 4]);
                @memset(row, std.mem.nativeToLittle(u32, v));
            } else {
                var x = r.min.x;
                while (x < r.max.x) : (x += 1) im.put(draw.Pt(x, y), v);
            }
        }
    }
    pub fn fill(im: Image, color: u32) void {
        var value = encode(im.chan, color);
        // memfillcolor repeats the pixel across full words, including
        // unused edge bits. The 24-bit path fills only whole pixels.
        var bits = im.depth;
        while (bits < 8) : (bits *= 2) value |= value << @intCast(bits);
        if (bits != 24) @memset(im.padding, @truncate(value));
        if (bits == 8) return @memset(im.data, @truncate(value));
        im.fillRows(im.r, value);
    }
};

const RowLayout = struct {
    start: usize,
    stride: usize,
    count: usize,
    left: u8,
    right: u8,

    fn init(im: Image, r: R) !RowLayout {
        if (!draw.rectinrect(r, im.r) or r.min.x >= r.max.x or r.min.y >= r.max.y) return error.InvalidRectangle;
        const stride = draw.bytesperline(r, im.depth);
        const start = im.bit(r.min) / 8;
        // As in load.c, masks apply to the first and last *encoded*
        // bytes. The last one may be the extra byte of a negative row.
        const left: u3 = @intCast(@mod(@as(i64, r.min.x) * im.depth, 8));
        const right: u3 = @intCast(@mod(-@as(i64, r.max.x) * im.depth, 8));
        return .{ .start = start, .stride = stride, .count = try std.math.mul(usize, stride, @intCast(draw.Dy(r))), .left = @as(u8, 255) >> left, .right = @as(u8, 255) << right };
    }

    fn scanline(rows: RowLayout, im: Image, y: usize) struct { []u8, ?*u8 } {
        const offset = rows.start + y * im.stride;
        const width = @min(rows.stride, im.stride - rows.start % im.stride);
        const pad = if (width < rows.stride) &im.padding[offset / im.stride] else null;
        return .{ im.data[offset..][0..width], pad };
    }

    fn transfer(rows: RowLayout, im: Image, data: anytype, comptime mode: enum { read, load, replace }) !usize {
        if (data.len < rows.count) return error.EndOfStream;
        for (0..rows.count / rows.stride) |y| {
            const row, const pad = rows.scanline(im, y);
            const width = row.len;
            const bytes = data[y * rows.stride ..][0..rows.stride];
            const tail = pad orelse &row[width - 1];
            if (mode == .read) {
                @memmove(bytes[0..width], row);
                if (pad) |ptr| bytes[width] = ptr.*;
            } else {
                const before = row[0];
                const after = tail.*;
                @memmove(row, bytes[0..width]);
                if (pad) |ptr| ptr.* = bytes[width];
                if (mode == .load) {
                    row[0] ^= (row[0] ^ before) & ~rows.left;
                    tail.* ^= (tail.* ^ after) & ~rows.right;
                }
            }
        }
        return rows.count;
    }
};

pub fn unloadmemimage(im: Image, r: R, out: []u8) !usize {
    return (try RowLayout.init(im, r)).transfer(im, out, .read);
}

pub fn loadmemimage(im: Image, r: R, data: []const u8) !usize {
    return (try RowLayout.init(im, r)).transfer(im, data, .load);
}

pub fn cloadmemimage(im: Image, r: R, data: []const u8) !usize {
    return decodeBlock(im, r, data, false);
}

fn spread(v: u32, bits: u8) u32 {
    var n = bits;
    var result = v;
    while (n < 8) : (n *= 2) result = result << @intCast(n) | result;
    return result >> @intCast(n - 8);
}
pub fn decode(channel: u32, value: u32) u32 {
    var desc = channel;
    var v = value;
    var rgb: u32 = 0;
    var alpha: u32 = 255;
    while (desc != 0) : (desc >>= 8) {
        const n: u5 = @intCast(desc & 15);
        const part = v & ((@as(u32, 1) << n) - 1);
        const byte = spread(part, n);
        switch ((desc >> 4) & 15) {
            // _imgtorgba assigns components in low-to-high field order.
            // A preceding grey field may already have set all three.
            0 => rgb = (rgb & 0x00ffff) | (byte << 16),
            1 => rgb = (rgb & 0xff00ff) | (byte << 8),
            2 => rgb = (rgb & 0xffff00) | byte,
            3 => rgb = byte * 0x010101,
            4 => alpha = byte,
            5 => rgb = draw.cmap2rgb(@intCast(part)),
            else => {},
        }
        v >>= n;
    }
    return (rgb << 8) | alpha;
}
pub fn encode(channel: u32, color: u32) u32 {
    const r = color >> 24;
    const g = (color >> 16) & 255;
    const b = (color >> 8) & 255;
    var desc = channel;
    var v: u32 = 0;
    var shift: u8 = 0;
    while (desc != 0) : (desc >>= 8) {
        const n: u5 = @intCast(desc & 15);
        const byte: u32 = switch ((desc >> 4) & 15) {
            0 => r,
            1 => g,
            2 => b,
            3 => (156763 * r + 307758 * g + 59769 * b) >> 19,
            4 => color & 255,
            5 => draw.rgb2cmap(@intCast((r >> 4) * 17), @intCast((g >> 4) * 17), @intCast((b >> 4) * 17)),
            else => 0,
        };
        v |= (byte >> (8 - n)) << @intCast(shift);
        shift += n;
    }
    return v;
}

const number = @import("strtol.zig").atoi;

/// libmemdraw reports its read phase as part of the Plan 9 error string.
pub const ReadDiagnostic = struct {
    // libdraw's display reader uses the display buffer for raw batches,
    // and leaves %r untouched on short header and compressed block reads.
    display: bool = false,
    // At startup %r normally reflects errno == 0. tweak explicitly
    // clears the Plan 9 error string before loading each file.
    previous: []const u8 = switch (@import("builtin").os.tag) {
        .openbsd, .netbsd, .freebsd, .macos => "Undefined error: 0",
        else => "Success",
    },
    buf: [128]u8 = undefined,
    len: usize = 0,

    fn set(d: *ReadDiagnostic, comptime format: []const u8, args: anytype) void {
        d.len = (std.fmt.bufPrint(&d.buf, format, args) catch return).len;
    }

    pub fn rectangle(d: *ReadDiagnostic, r: R) void {
        d.set("bad rectangle [{d} {d}] [{d} {d}]", .{ r.min.x, r.min.y, r.max.x, r.max.y });
    }

    pub fn message(d: *const ReadDiagnostic, err: anyerror) []const u8 {
        if (d.len != 0) return d.buf[0..d.len];
        if (d.display and err == error.EndOfStream) return d.previous;
        return switch (err) {
            error.OutOfMemory, error.Overflow => "Cannot allocate memory",
            else => @errorName(err),
        };
    }
};

pub fn readmemimage(a: Alloc, in: *Io.Reader) !Image {
    var diagnostic: ReadDiagnostic = .{};
    return readWithDiagnostic(a, in, &diagnostic);
}

pub fn readWithDiagnostic(a: Alloc, in: *Io.Reader, d: *ReadDiagnostic) !Image {
    return readWithHeader(a, in, d, try readHeader(in, d, .auto));
}

pub const ImageHeader = struct { r: R, chan: u32, compressed: bool, legacy: bool };

/// In compressed mode the caller has consumed the "compressed\n" marker.
pub fn readHeader(in: *Io.Reader, d: *ReadDiagnostic, mode: enum { auto, compressed }) !ImageHeader {
    d.len = 0;
    var header: [60]u8 = undefined;
    if (mode == .auto) in.readSliceAll(header[0..11]) catch |err| {
        if (!d.display) d.set("readimage: short header", .{});
        return err;
    };
    const compressed = mode == .compressed or std.mem.eql(u8, header[0..11], "compressed\n");
    const prefix: []const u8 = if (compressed) "creadimage" else "readimage";
    in.readSliceAll(header[if (compressed) @as(usize, 0) else 11..]) catch |err| {
        if (!d.display) d.set("{s}: short header (2)", .{if (compressed) "readmemimage" else "readimage"});
        return err;
    };
    if (header[11] != ' ') {
        d.set("{s}: bad format", .{prefix});
        return error.InvalidHeader;
    }
    const legacy = std.mem.trim(u8, header[0..10], " ").len == 0;
    const chan = if (legacy) blk: {
        if (header[10] < '0' or header[10] > '3') {
            d.set("{s}: bad ldepth {d}", .{ prefix, @as(i32, header[10]) - '0' });
            return error.InvalidDepth;
        }
        break :blk draw.drawld2chan[header[10] - '0'];
    } else draw.strtochan(header[0..11]);
    if (chan == 0) {
        d.set("{s}: bad channel string {s}", .{ prefix, header[0..11] });
        return error.InvalidChannel;
    }
    const r = draw.Rect(number(header[12..24]), number(header[24..36]), number(header[36..48]), number(header[48..60]));
    return .{ .r = r, .chan = chan, .compressed = compressed, .legacy = legacy };
}

pub fn readWithHeader(a: Alloc, in: *Io.Reader, d: *ReadDiagnostic, header: ImageHeader) !Image {
    const r = header.r;
    const chan = header.chan;
    const compressed = header.compressed;
    const legacy = header.legacy;
    const prefix: []const u8 = if (compressed) "creadimage" else "readimage";
    var im = Image.init(a, r, chan) catch |err| {
        if (r.min.x > r.max.x or r.min.y > r.max.y) {
            d.set("{s}: bad rectangle", .{prefix});
        } else if (err == error.InvalidRectangle) {
            d.rectangle(r);
        } else if (err == error.InvalidChannel) {
            if (d.display)
                d.set("allocimage: bad channel descriptor", .{})
            else
                d.set("bad channel descriptor {x:0>8}", .{chan});
        }
        return err;
    };
    errdefer im.deinit();
    const stride = draw.bytesperline(r, im.depth);
    if (compressed or stride == im.stride) {
        try readPixels(a, in, d, im, compressed, legacy);
    } else {
        var wire = try paddedRows(im, stride);
        defer wire.deinit();
        try readPixels(a, in, d, wire, compressed, legacy);
        _ = try (try RowLayout.init(im, r)).transfer(im, wire.data, .replace);
    }
    return im;
}

fn paddedRows(im: Image, stride: usize) !Image {
    var wire = im;
    wire.stride = stride;
    wire.padding = &.{};
    wire.data = try im.a.alloc(u8, try std.math.mul(usize, stride, @intCast(draw.Dy(im.r))));
    @memset(wire.data, 0);
    return wire;
}

fn readRaw(in: *Io.Reader, d: *ReadDiagnostic, im: Image) !void {
    // Both readers batch whole lines. libdraw's readimage reserves 32
    // bytes of the display buffer, but loadimage needs 64 after the read.
    const display_buffer = 65500;
    const limit: usize = if (d.display) display_buffer - 32 else 32768;
    if (d.display and im.stride > limit) {
        d.set("readimage: image too wide for buffer", .{});
        return error.InvalidStride;
    }
    const chunk = @max(1, limit / im.stride) * im.stride;
    const too_wide = d.display and im.stride > display_buffer - 64;
    const data = if (too_wide) im.data[0..chunk] else im.data;
    const n = try in.readSliceShort(data);
    if (n != data.len) {
        const got = n % chunk;
        const want = @min(chunk, data.len - n + got);
        const prefix: []const u8 = if (d.display) "readimage" else "readmemimage";
        d.set("{s}: read count {d} not {d}: {s}", .{ prefix, got, want, d.previous });
        return error.EndOfStream;
    }
    if (too_wide) {
        d.set("loadimage: image too wide for buffer", .{});
        return error.InvalidStride;
    }
}

fn readPixels(a: Alloc, in: *Io.Reader, d: *ReadDiagnostic, im: Image, compressed: bool, legacy: bool) !void {
    const r = im.r;
    if (!compressed) {
        try readRaw(in, d, im);
        if (legacy) for (im.data) |*p| {
            p.* = ~p.*;
        };
        // Raw reads use loadmemimage on a fresh image. Bits outside
        // the rectangle retain their initial zero value.
        if (im.depth < 8) {
            const rows = try RowLayout.init(im, r);
            var pos: usize = 0;
            while (pos < rows.count) : (pos += rows.stride) {
                im.data[pos] &= rows.left;
                im.data[pos + rows.stride - 1] &= rows.right;
            }
        }
        return;
    }
    const prefix: []const u8 = if (d.display) "creadimage" else "readimage";
    const limit = @max(6000, draw.bytesperline(r, im.depth) * 2);
    var y = r.min.y;
    while (y < r.max.y) {
        var block: [24]u8 = undefined;
        in.readSliceAll(&block) catch |err| {
            if (!d.display) d.set("readmemimage: short read", .{});
            return err;
        };
        const end = number(block[0..12]);
        const count = number(block[12..24]);
        if (end <= y or end > r.max.y) {
            d.set("{s}: bad maxy {d}", .{ prefix, end });
            return error.InvalidBlock;
        }
        if (count <= 0 or count > limit) {
            d.set("{s}: bad count {d}", .{ prefix, count });
            return error.InvalidBlock;
        }
        const data = try a.alloc(u8, @intCast(count));
        defer a.free(data);
        in.readSliceAll(data) catch |err| {
            if (!d.display) d.set("readmemimage: short read", .{});
            return err;
        };
        // cread.c checks the file read but ignores cloadmemimage's
        // return value. Keep the decoded prefix and resume at the next
        // declared block after an incomplete or overlong command.
        _ = decodeBlock(im, draw.Rect(r.min.x, y, r.max.x, end), data, legacy) catch |err| switch (err) {
            error.ShortBlock, error.ScanlineOverrun => 0,
            else => return err,
        };
        y = end;
    }
}

const BlockReader = struct {
    data: []const u8,
    legacy: bool,
    consumed: usize = 0,
    history: [1024]u8 = @splat(0),
    next: u10 = 0,

    fn take(b: *BlockReader) !u8 {
        if (b.consumed == b.data.len) return error.ShortBlock;
        defer b.consumed += 1;
        return b.data[b.consumed];
    }

    // Each block owns a zeroed 1 KiB dictionary. Matches can overlap
    // and refer to previous rows, but a command cannot span two rows.
    fn row(b: *BlockReader, dest: []u8, padding: ?*u8) !void {
        const width = dest.len + @as(usize, @intFromBool(padding != null));
        var pos: usize = 0;
        while (pos < width) {
            const code = try b.take();
            const count: usize = if (code >= 128) code - 127 else (code >> 2) + 3;
            const back: u10 = if (code >= 128) 0 else (@as(u10, code & 3) << 8) | try b.take();
            for (0..count) |_| {
                if (pos == width) return error.ScanlineOverrun;
                const byte = if (code < 128)
                    b.history[b.next -% back -% 1]
                else
                    (try b.take()) ^ @as(u8, if (b.legacy) 0xff else 0);
                b.history[b.next] = byte;
                b.next +%= 1;
                if (pos < dest.len) dest[pos] = byte else padding.?.* = byte;
                pos += 1;
            }
        }
    }
};

fn decodeBlock(im: Image, r: R, data: []const u8, legacy: bool) !usize {
    const rows = try RowLayout.init(im, r);
    var b = BlockReader{ .data = data, .legacy = legacy };
    for (0..rows.count / rows.stride) |y| {
        const bytes, const pad = rows.scanline(im, y);
        try b.row(bytes, pad);
    }
    return b.consumed;
}

pub fn unpack(dest: []u8, stride: usize, src: []const u8, legacy: bool) !usize {
    if (dest.len == 0) return 0;
    if (stride == 0 or dest.len % stride != 0) return error.InvalidStride;
    var b = BlockReader{ .data = src, .legacy = legacy };
    for (0..dest.len / stride) |y| try b.row(dest[y * stride ..][0..stride], null);
    return b.consumed;
}

test "sub-byte rows use absolute x alignment and preserve neighbors" {
    var im = try Image.init(std.testing.allocator, draw.Rect(-2, 0, 2, 1), draw.GREY2);
    defer im.deinit();
    for (0..4) |i| im.put(draw.Pt(@as(i32, @intCast(i)) - 2, 0), @intCast(i));
    try std.testing.expectEqualSlices(u8, &.{ 0x01, 0xb0 }, im.data);
    try std.testing.expectEqual(0xaaaaaaff, im.rgba(draw.Pt(0, 0)));
}
test "packed transfers preserve libmemdraw edge masks and encoded padding" {
    const t = std.testing;
    // Captured with C loadmemimage/unloadmemimage on a 0x96 background.
    // Each tuple gives image and transfer bounds followed by the bytes
    // returned for three rows. Some negative rows end in a padding byte.
    const cases = [_]struct { u32, i32, i32, i32, i32, []const u8 }{
        .{ draw.GREY1, -6, 6, -5, -2, "\x96\x82\x8a" },
        .{ draw.GREY1, -17, -8, -15, -10, "\x97\x42\xe9\x92\xbb\xe6" },
        .{ draw.GREY2, -9, -4, -7, -5, "\x97\x42\xa9\x92\xbb\xe6" },
        .{ draw.GREY4, -5, -2, -5, -2, "\x97\x40\x69\x92\xbb\xe4\x9d\x36\x5f" },
        .{ draw.GREY1, -13, 5, -9, 3, "\x97\x40\x76\x96\xbb\xf6\x97\x36\x56" },
    };
    const input = "\x17\x40\x69\x92\xbb\xe4\x0d\x36\x5f";
    for (cases) |case| {
        const chan, const l, const r, const x, const y, const expected = case;
        var im = try Image.init(t.allocator, draw.Rect(l, -3, r, 2), chan);
        defer im.deinit();
        @memset(im.data, 0x96);
        @memset(im.padding, 0x96);
        const region = draw.Rect(x, -2, y, 1);
        const n = expected.len;
        var actual: [9]u8 = undefined;
        try t.expectError(error.EndOfStream, loadmemimage(im, region, input[0 .. n - 1]));
        try t.expectEqual(n, try loadmemimage(im, region, input));
        try t.expectEqual(n, try unloadmemimage(im, region, &actual));
        try t.expectEqualSlices(u8, expected, actual[0..n]);

        const width = n / 3;
        var compressed: [13]u8 = undefined;
        var w = Io.Writer.fixed(&compressed);
        for (0..3) |i| {
            try w.writeByte(@intCast(127 + width));
            try w.writeAll(input[i * width ..][0..width]);
        }
        try w.writeByte('r');
        try t.expectEqual(n + 3, try cloadmemimage(im, region, w.buffered()));
        _ = try unloadmemimage(im, region, &actual);
        try t.expectEqualSlices(u8, input[0..n], actual[0..n]);
    }
}

test "compressed blocks allow overlapping references but stay inside a row" {
    var data: [8]u8 = undefined;
    _ = try unpack(&data, 4, &.{ 128, 'a', 0, 0, 4, 0 }, false);
    try std.testing.expectEqualStrings("aaaaaaaa", &data);
    try std.testing.expectError(error.ScanlineOverrun, unpack(&data, 4, &.{ 8, 0 }, false));
}

const Compressor = struct {
    const none = std.math.maxInt(usize);
    heads: [512]usize = @splat(none),
    chain: [1024]usize = undefined,

    fn hash(data: []const u8, pos: usize) usize {
        if (data.len - pos < 3) return 0;
        return ((@as(usize, data[pos]) << 6) ^ (@as(usize, data[pos + 1]) << 3) ^ data[pos + 2]) & 511;
    }
    fn literal(w: *Io.Writer, s: []const u8) !void {
        if (s.len == 0) return;
        try w.writeByte(@intCast(127 + s.len));
        try w.writeAll(s);
    }
    fn row(c: *Compressor, data: []const u8, begin: usize, end: usize, w: *Io.Writer) !void {
        var pos = begin;
        var start = pos;
        while (pos < end) {
            var best: usize = 0;
            var distance: usize = 0;
            var candidate = c.heads[hash(data, pos)];
            const max_len = @min(34, end - pos);
            while (candidate != none and pos - candidate <= 1024) : (candidate = c.chain[candidate % 1024]) {
                var n: usize = 0;
                while (n < max_len and data[candidate + n] == data[pos + n]) n += 1;
                if (n > best) {
                    best = n;
                    distance = pos - candidate - 1;
                    if (n == max_len) break;
                }
            }
            if (best < 3) {
                if (pos - start == 128) {
                    try literal(w, data[start..pos]);
                    start = pos;
                }
                best = 1;
            } else {
                try literal(w, data[start..pos]);
                try w.writeByte(@intCast(((best - 3) << 2) | (distance >> 8)));
                try w.writeByte(@truncate(distance));
                start = pos + best;
            }
            for (pos..pos + best) |index| {
                const h = hash(data, index);
                c.chain[index % 1024] = c.heads[h];
                c.heads[h] = index;
            }
            pos += best;
        }
        try literal(w, data[start..end]);
    }
};

fn coordinate(out: *Io.Writer, n: i32) !void {
    var buf: [12]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, "{d}", .{n}) catch unreachable;
    try out.print("{s:>11} ", .{s});
}

pub fn writememimage(im: Image, out: *Io.Writer) !void {
    return writeImage(im, out, true);
}

pub fn writeImage(im: Image, out: *Io.Writer, compressed: bool) !void {
    const stride = draw.bytesperline(im.r, im.depth);
    if (im.stride == stride) return writePixels(im, out, compressed);
    var wire = try paddedRows(im, stride);
    defer wire.deinit();
    _ = try unloadmemimage(im, im.r, wire.data);
    try writePixels(wire, out, compressed);
}

fn writePixels(im: Image, out: *Io.Writer, compressed: bool) !void {
    var buf: [8]u8 = undefined;
    const desc = draw.chantostr(&buf, im.chan) orelse return error.InvalidChannel;
    if (compressed) try out.writeAll("compressed\n");
    try out.print("{s:>11} ", .{desc});
    for ([_]i32{ im.r.min.x, im.r.min.y, im.r.max.x, im.r.max.y }) |n| try coordinate(out, n);
    if (!compressed) return out.writeAll(im.data);
    const limit = @max(6000, 2 * im.stride);
    var block = Io.Writer.Allocating.init(im.a);
    defer block.deinit();
    var offset: usize = 0;
    var y = im.r.min.y;
    while (offset < im.data.len) {
        var c = Compressor{};
        block.clearRetainingCapacity();
        while (offset < im.data.len) {
            const used = block.writer.end;
            try c.row(im.data, offset, offset + im.stride, &block.writer);
            if (block.writer.end > limit) {
                block.writer.end = used;
                break;
            }
            y += 1;
            offset += im.stride;
        }
        if (block.writer.end == 0) return error.ScanlineOverrun;
        try coordinate(out, y);
        try out.print("{d:>11} ", .{block.writer.end});
        try out.writeAll(block.written());
    }
}

test "compressed image round trip across dictionary and block boundaries" {
    const a = std.testing.allocator;
    var im = try Image.init(a, draw.Rect(-1, 7, 302, 19), draw.RGBA32);
    defer im.deinit();
    var rng = std.Random.DefaultPrng.init(9876);
    rng.random().bytes(im.data);
    @memset(im.data[0..1500], 0);
    var data = Io.Writer.Allocating.init(a);
    defer data.deinit();
    try writememimage(im, &data.writer);
    var in = Io.Reader.fixed(data.written());
    var result = try readmemimage(a, &in);
    defer result.deinit();
    try std.testing.expectEqual(im.r, result.r);
    try std.testing.expectEqualSlices(u8, im.data, result.data);
}

pub const Op = enum(u4) { clear, DoutS, SoutD, SxorD, DinS, D, DatopS, DoverS, SinD, SatopD, S, SoverD };
fn div255(x: u32) u32 {
    const t = x + 128;
    return (t + (t >> 8)) >> 8;
}
/// Source and destination contain premultiplied RGBA components.
pub fn composite(src: u32, dst: u32, coverage: u8, op: Op) u32 {
    return compositeLayout(src, dst, coverage, op, 0);
}

// readbyte and readcmap expand alpha images to RGBA except for
// direct access to finite, byte-aligned pixels. chanmatch requires
// matching four-byte rows before C uses CALC42 for a two-input blend.
fn rgbaLayout(im: Image) u32 {
    if (im.depth < 8 or !alphaChannel(im.chan) or hasChannel(im.chan, 3)) return 0;
    if (im.repl or !byteChannels(im.chan) or hasChannel(im.chan, 5)) return draw.RGBA32;
    return if (im.depth == 32 and missingRgb(im.chan) == 0) im.chan else 0;
}

// CALC22 rounds two components in a single 32-bit word. A raw
// component above alpha can overflow either half of the word, so
// independently rounding each byte gives different pixels.
fn blendPair(src: u32, dst: u32, fs: u32, fd: u32) u32 {
    const mask = 0x00ff00ff;
    const sum = fs * (src & mask) +% fd * (dst & mask) +% 0x00800080;
    return ((sum +% ((sum >> 8) & mask)) >> 8) & mask;
}

fn componentOffsets(layout: u32) [5]u2 {
    var offsets: [5]u2 = @splat(0);
    var desc = layout;
    var offset: u8 = 0;
    while (desc != 0) : (desc >>= 8) {
        const kind = (desc >> 4) & 15;
        if (kind < offsets.len) offsets[kind] = @intCast(offset);
        offset += 1;
    }
    return offsets;
}

// chanmatch compares the RGB pointers. Undeclared channels have
// offset zero, so two different descriptors can still match.
fn matchingRgbOffsets(src: u32, dst: u32) bool {
    const s = componentOffsets(src);
    const d = componentOffsets(dst);
    return std.mem.eql(u2, s[0..3], d[0..3]);
}

fn blendWord(src: u32, dst: u32, fs: u32, fd: u32) u32 {
    return blendPair(src, dst, fs, fd) | (blendPair(src >> 8, dst >> 8, fs, fd) << 8);
}

fn blendFactors(src: u32, dst: u32, coverage: u8, op: Op) struct { u32, u32 } {
    const m: u32 = coverage;
    const sa = div255(m * (src & 255));
    const da = dst & 255;
    const fs = switch (op) {
        .SinD, .SatopD => div255(m * da),
        .SoutD, .SxorD, .DatopS, .DoverS => div255(m * (255 - da)),
        .S, .SoverD => m,
        else => 0,
    };
    const fd: u32 = switch (op) {
        .DinS, .DatopS => sa,
        .DoutS, .SxorD, .SatopD, .SoverD => 255 - sa,
        .D, .DoverS => 255,
        else => 0,
    };
    return .{ fs, fd };
}

fn blendSharedBytes(src: u32, raw: u32, layout: u32, op: Op, fs: u32, fd: u32) u32 {
    // readbyte points absent colors at byte zero. Each calculator
    // stores red, green then blue, observing any earlier writes to
    // the same byte. Declared components use their byte offsets.
    const offsets = componentOffsets(layout);
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &bytes, raw, .little);
    const da = bytes[offsets[4]];
    inline for (.{ 24, 16, 8 }, 0..) |shift, kind| {
        const index = offsets[kind];
        bytes[index] = @truncate(div255(fs * ((src >> shift) & 255) + fd * bytes[index]));
    }
    if (alphaChannel(layout)) {
        const index = offsets[4];
        // These operators reread alpha after writing the colors.
        const alpha = switch (op) {
            .DinS, .DoutS, .SoverD => bytes[index],
            else => da,
        };
        bytes[index] = @truncate(div255(fs * (src & 255) + fd * alpha));
    }
    return std.mem.readInt(u32, &bytes, .little);
}

fn compositeLayout(src: u32, dst: u32, coverage: u8, op: Op, layout: u32) u32 {
    const fs, const fd = blendFactors(src, dst, coverage, op);
    if (layout == draw.GREY8 or (layout != 0 and missingRgb(layout) != 0)) {
        return decode(layout, blendSharedBytes(src, encode(layout, dst), layout, op, fs, fd));
    }
    if (layout != 0 and fs + fd > 255) {
        const s = encode(layout, src);
        const d = encode(layout, dst);
        return decode(layout, blendWord(s, d, fs, fd));
    }
    var result: u32 = 0;
    inline for (.{ 0, 8, 16, 24 }) |shift| {
        // libmemdraw stores CALC12 in an unsigned byte. Raw images can
        // contain components above alpha, making this narrowing visible.
        const component = div255(fs * ((src >> shift) & 255) + fd * ((dst >> shift) & 255));
        result |= (component & 255) << shift;
    }
    return result;
}
fn samplePoint(im: Image, pt: P) ?P {
    if (!draw.ptinrect(pt, im.clipr)) return null;
    const p = if (im.repl) draw.drawrepl(im.r, pt) else pt;
    if (!draw.ptinrect(p, im.r)) return null;
    return p;
}
fn hasChannel(chan: u32, kind: u4) bool {
    var desc = chan;
    while (desc != 0) : (desc >>= 8) if ((desc >> 4) & 15 == kind) return true;
    return false;
}
fn alphaChannel(chan: u32) bool {
    return hasChannel(chan, 4);
}
fn hasPadding(chan: u32) bool {
    return hasChannel(chan, 6);
}
// libmemdraw substitutes memopaque for a nil mask. Its single
// replicated pixel still has a finite clip rectangle.
const opaque_clip = draw.Rect(-0x3ffffff, -0x3ffffff, 0x3ffffff, 0x3ffffff);

fn clipInput(r: *R, im: ?Image, offset: P) bool {
    if (r.min.x >= r.max.x or r.min.y >= r.max.y) return false;
    // Clip in input coordinates. The difference between two valid
    // origins can exceed i32 even for a small transfer.
    const p = wrappedAdd(r.min, offset);
    var mapped = draw.Rpt(p, draw.Pt(p.x +| draw.Dx(r.*), p.y +| draw.Dy(r.*)));
    if (im) |input| {
        if (!input.repl and !draw.rectclip(&mapped, input.r)) return false;
        if (!draw.rectclip(&mapped, input.clipr)) return false;
    } else if (!draw.rectclip(&mapped, opaque_clip)) return false;
    if (mapped.min.x >= mapped.max.x or mapped.min.y >= mapped.max.y) return false;
    r.* = draw.Rpt(wrappedSub(mapped.min, offset), wrappedSub(mapped.max, offset));
    return true;
}

/// Clip all three rectangles before wrapping the two input origins.
/// Each returned rectangle keeps the clipped destination size.
pub fn drawclip(dst: Image, rect: R, src: Image, sp: P, mask: ?Image, mp: P) ?struct { dst: R, src: R, mask: R } {
    var r = rect;
    if (!draw.rectclip(&r, dst.clipr) or !draw.rectclip(&r, dst.r)) return null;
    const offset = wrappedSub(sp, rect.min);
    if (!clipInput(&r, src, offset)) return null;
    const mask_offset = wrappedSub(mp, rect.min);
    if (!clipInput(&r, mask, mask_offset)) return null;
    const size = draw.subpt(r.max, r.min);
    const at = wrappedAdd(r.min, offset);
    const s = if (src.repl) draw.drawrepl(src.r, at) else at;
    const m = if (mask) |im| draw.drawrepl(im.r, wrappedAdd(r.min, mask_offset)) else draw.ZP;
    return .{ .dst = r, .src = draw.Rpt(s, wrappedAdd(s, size)), .mask = draw.Rpt(m, wrappedAdd(m, size)) };
}

fn byteChannels(chan: u32) bool {
    var desc = chan;
    while (desc != 0) : (desc >>= 8) if (desc & 15 != 8) return false;
    return true;
}

fn missingRgb(chan: u32) u32 {
    if (hasChannel(chan, 3) or hasChannel(chan, 5)) return 0;
    var mask: u32 = 0;
    if (!hasChannel(chan, 0)) mask |= 0xff000000;
    if (!hasChannel(chan, 1)) mask |= 0x00ff0000;
    if (!hasChannel(chan, 2)) mask |= 0x0000ff00;
    return mask;
}

const map_pad = draw.strtochan("m8x8");
const pad_map = draw.strtochan("x8m8");

// C readfn dispatches on total depth first, then on the width of
// the palette index. readnbit expands packed samples as grey, while
// readbyte ignores palette fields narrower than eight bits.
fn scanlineChannel(im: Image) u32 {
    if (im.depth < 8) return (draw.GREY8 & 0xf0) | im.depth;
    const chan = ignoreMap(im.chan, true);
    return if (hasChannel(chan, 3) and !hasChannel(chan, 5)) greyScanlineChannel(chan) else chan;
}

// Replace CMap fields with CIgnore of the same width. readbyte ignores
// narrow indices, while writebyte ignores every palette field.
fn ignoreMap(channel: u32, narrow_only: bool) u32 {
    var chan = channel;
    inline for (.{ 0, 8, 16, 24 }) |shift| {
        const field = (chan >> shift) & 255;
        if (field >> 4 == 5 and (!narrow_only or field & 15 < 8)) chan += 0x10 << shift;
    }
    return chan;
}

// Packed grey scanlines expand the whole sample as one intensity.
// At byte depth and above readbyte and writebyte use grey and alpha,
// ignoring any separately declared RGB components.
fn greyScanlineChannel(channel: u32) u32 {
    var chan = channel;
    inline for (.{ 0, 8, 16, 24 }) |shift| {
        const field = (chan >> shift) & 255;
        if (field != 0 and field >> 4 < 3) {
            chan = (chan & ~(@as(u32, 0xf0) << shift)) | (0x60 << shift);
        }
    }
    return chan;
}

// readcmap fetches whole bytes at the component offsets, even when
// the fields share a byte. Source and destination follow the same rule.
const IndexedAlpha = struct {
    map: u8 = 0,
    alpha: u8 = 0,

    fn init(depth: u8, chan: u32) ?IndexedAlpha {
        if (depth < 16 or !hasChannel(chan, 5) or !alphaChannel(chan)) return null;
        var fields: IndexedAlpha = .{};
        var desc = chan;
        var shift: u8 = 0;
        while (desc != 0) : (desc >>= 8) {
            switch ((desc >> 4) & 15) {
                4 => fields.alpha = shift / 8,
                5 => fields.map = shift / 8,
                else => {},
            }
            shift += @intCast(desc & 15);
        }
        return fields;
    }

    fn rgba(fields: IndexedAlpha, bytes: []const u8, start: usize) u32 {
        // Keep each component in this row even when a repeated odd
        // width or a high component offset would cross its end in C.
        const map = bytes[(start + fields.map) % bytes.len];
        const alpha = bytes[(start + fields.alpha) % bytes.len];
        return (draw.cmap2rgb(map) << 8) | alpha;
    }
};

fn wideMap(chan: u32, depth: u8) bool {
    return depth > 8 and hasChannel(chan, 5) and !alphaChannel(chan);
}

// readcmap advances by two bytes per sample with alpha, one byte
// otherwise, regardless of the pixel's actual width. genconv repeats
// the first image-width samples for boolean copies.
const PaletteRow = struct {
    shared: ?*const SharedRead,
    start: ?usize = null,
    count: usize = 0,

    fn byte(row: *const PaletteRow, im: Image, index: usize) u8 {
        if (row.shared) |shared| return shared.byte(im, index);
        return im.data[index];
    }

    fn next(row: *PaletteRow, im: Image, at: P, boolean: bool, fields: ?IndexedAlpha) u32 {
        if (row.start == null) row.start = im.bit(at) / 8;
        const first = row.start.?;
        const base = first - first % im.stride;
        // readcmap wraps at byteaddr(r.max.x), even if the backing
        // image has wider scanlines than this view.
        const width = @as(usize, @intCast(draw.Dx(im.r))) * (im.depth / 8);
        const index = first - base + row.count;
        if (fields) |f| {
            row.count += 2;
            const map = row.byte(im, base + (index + f.map) % width);
            const alpha = row.byte(im, base + (index + f.alpha) % width);
            return (draw.cmap2rgb(map) << 8) | alpha;
        }
        row.count += 1;
        if (boolean and row.count == draw.Dx(im.r)) row.count = 0;
        return decode(draw.CMAP8, row.byte(im, base + index % width));
    }
};

// readbyte expands grey and alpha directly from their bit fields.
// A palette in the same pixel can replace grey in the decoded RGB
// color, but it does not affect the mask samples.
fn expandedMaskSample(im: Image, at: P, grey: bool, shared: ?SharedRead) u8 {
    const kind: u4 = if (grey) 3 else 4;
    var desc = im.chan;
    // readbyte may repeat a packed byte or emit both grey and alpha
    // from one pixel. Use the actual input address for aliased masks.
    var pixel: u32 = if (im.depth < 8) blk: {
        const index = im.bit(at) / 8;
        break :blk if (shared) |read| read.byte(im, index) else im.data[index];
    } else if (shared) |read| read.pixel(im, at) else im.pixel(at);
    var sample: u8 = 0;
    while (desc != 0) : (desc >>= 8) {
        const n: u5 = @intCast(desc & 15);
        if ((desc >> 4) & 15 == kind) {
            const bits = pixel & ((@as(u32, 1) << n) - 1);
            sample = @intCast(spread(bits, n));
        }
        pixel >>= n;
    }
    return sample;
}

fn tilePixel(im: Image) ?u32 {
    if (!im.repl or draw.Dx(im.r) != 1 or draw.Dy(im.r) != 1) return null;
    // _pixelbits uses signed remainder for packed single-pixel tiles.
    // A negative remainder shifts the entire byte away. The ordinary
    // readnbit scanline path instead uses the absolute bit alignment.
    if (im.depth < 8 and @rem(im.r.min.x, 8 / im.depth) < 0) return 0;
    return im.pixel(im.r.min);
}

// A borrowed view can start partway through a scanline or several
// rows into its owner's data. Map by byte address before comparing rows.
fn storageRow(dst: Image, address: usize) ?i64 {
    const start = @intFromPtr(dst.data.ptr);
    if (address < start or address - start >= dst.data.len) return null;
    return @as(i64, dst.r.min.y) + @as(i64, @intCast((address - start) / dst.stride));
}

// For an overlapping view, replread retains the first value read
// from each row of tiles up to MAXBCACHE rows tall. Select the live
// pixels only if that row had already been written at its first read.
fn rowWasWritten(im: Image, dst: Image, r: R, y: i32, address: usize, reverse: bool) bool {
    const sample_y = storageRow(dst, address) orelse return false;
    const height = draw.Dy(im.r);
    if (!im.repl or height > 16 or height >= draw.Dy(r)) return sample_y != y;
    if (sample_y < r.min.y or sample_y >= r.max.y) return false;
    const step = if (reverse) r.max.y - 1 - y else y - r.min.y;
    const written = if (reverse) r.max.y - 1 - sample_y else sample_y - r.min.y;
    return written < @mod(step, height);
}

// A single multibyte sample can straddle two destination rows. Only
// bytes from rows already composed are visible to the current read.
const SharedRead = struct {
    live: Image,
    dst: Image,
    r: R,
    y: i32,
    reverse: bool,

    fn byte(read: *const SharedRead, saved: Image, index: usize) u8 {
        const addr = @intFromPtr(read.live.data.ptr) + index;
        return if (rowWasWritten(read.live, read.dst, read.r, read.y, addr, read.reverse)) read.live.data[index] else saved.data[index];
    }

    fn pixel(read: *const SharedRead, saved: Image, at: P) u32 {
        const start = read.live.bit(at) / 8;
        var value: u32 = 0;
        for (0..read.live.depth / 8) |i| {
            value |= @as(u32, read.byte(saved, start + i)) << @intCast(i * 8);
        }
        return value;
    }
};

pub fn memimagedraw(destination: Image, area: R, source: Image, origin: P, mask: ?Image, mask_origin: P, requested: Op) !void {
    var dst = destination;
    var rect = area;
    var sp = origin;
    var mp = mask_origin;
    if (dst.layer_target) |target| {
        if (!try target.clip(target, mask, &rect, &sp, &mp)) return;
        dst.clipr = target.clipr;
    }
    if (source.layer_source) |layer| {
        const clipped = drawclip(dst, rect, source, sp, mask, mp) orelse return;
        var read = clipped.src;
        const self = source.data.ptr == dst.data.ptr;
        // Overlapping self-copies hide the bounding rectangle and
        // write the result through the same saved image.
        const overlap = self and draw.rectXrect(read, clipped.dst);
        if (overlap) draw.combinerect(&read, clipped.dst);
        layer.save(layer.context, layer.id, read);
        var at = clipped.mask.min;
        if (overlap) {
            // The vertical adjustment in libmemlayer/draw.c also
            // uses the already extended horizontal minimum.
            at.x +%= clipped.dst.min.x -% read.min.x;
            if (clipped.src.min.y < clipped.dst.min.y) at.y +%= read.min.x -% clipped.src.min.x;
        }
        try drawPixels(dst, clipped.dst, source, clipped.src.min, mask, at, requested);
        if (self) layer.save(layer.context, layer.id, clipped.dst);
        return;
    }
    return drawPixels(dst, rect, source, sp, mask, mp, requested);
}

fn drawPixels(dst: Image, rect: R, source: Image, sp: P, mask: ?Image, mp: P, requested: Op) !void {
    // memoptdraw copies through the mask regardless of the requested
    // operator for three bit-aligned, non-replicated GREY1 images.
    // Clipping shifts all three origins by the same amount.
    const aligned = dst.chan == draw.GREY1 and source.chan == draw.GREY1 and !source.repl and
        mask != null and mask.?.chan == draw.GREY1 and !mask.?.repl and
        (rect.min.x & 7) == (sp.x & 7) and (rect.min.x & 7) == (mp.x & 7);
    const op: Op = if (aligned) .SoverD else requested;
    const indexed = dst.chan != draw.CMAP8 and hasChannel(dst.chan, 5);
    const grey_dst = !indexed and hasChannel(dst.chan, 3);
    const grey_chan = if (grey_dst) scanlineChannel(dst) else dst.chan;
    var r = rect;
    if ((op == .D and !hasPadding(dst.chan) and !indexed and grey_chan == dst.chan) or !draw.rectclip(&r, dst.clipr) or !draw.rectclip(&r, dst.r)) return;
    if (mask == null and !clipInput(&r, null, wrappedSub(mp, rect.min))) return;
    var src = source;
    var stencil = mask;
    const source_alias = source.sharesStorage(dst);
    // When views have different strides, even a finite source row
    // can overlap a destination row written earlier in the draw.
    const observe_rows = source_alias and (src.repl or src.stride != dst.stride);
    const mask_alias = mask != null and mask.?.sharesStorage(dst);
    const alias = source_alias or mask_alias;
    // Preserve a single snapshot of the shared storage, including any
    // bytes before or after the destination belonging to borrowed views.
    const inputs = [_]?*Image{ if (source_alias) &src else null, if (mask_alias) &stencil.? else null };
    var start = @intFromPtr(dst.data.ptr);
    var end = start + dst.data.len;
    for (inputs) |input| if (input) |im| {
        start = @min(start, @intFromPtr(im.data.ptr));
        end = @max(end, @intFromPtr(im.data.ptr) + im.data.len);
    };
    const saved = if (alias) try dst.a.alloc(u8, end - start) else null;
    defer if (saved) |bytes| dst.a.free(bytes);
    var reverse = false;
    if (saved) |bytes| {
        for (inputs) |input| if (input) |im| {
            const copy = bytes[@intFromPtr(im.data.ptr) - start ..][0..im.data.len];
            @memcpy(copy, im.data);
            im.data = copy;
        };
        // Overlapping inputs can observe completed rows.
        // C chooses traversal order by comparing the first byte addresses
        // after clipping and wrapping the source origin.
        if (observe_rows or (mask_alias and (source_alias or mask.?.repl))) {
            const offset = wrappedSub(sp, rect.min);
            if (!clipInput(&r, src, offset)) return;
            if (mask) |m| if (!clipInput(&r, m, wrappedSub(mp, rect.min))) return;
            if (source_alias) {
                const first = samplePoint(src, wrappedAdd(r.min, offset)) orelse return;
                reverse = dst.byteAddress(r.min) > source.byteAddress(first);
            }
        }
    }
    // The C fast paths copy packed pixels verbatim, including ignored
    // channel bits. Its ordinary read/compose/write path repacks them.
    const same_format = src.chan == dst.chan and src.depth >= 8 and !src.repl and !alphaChannel(src.chan);
    const boolean_copy = op == .SoverD and !alphaChannel(src.chan) and dst.depth >= 8 and
        (stencil == null or stencil.?.chan == draw.GREY1);
    // C chardraw leaves every bit outside a finite one-bit mask
    // untouched for opaque, single-pixel tiles, even with an alpha
    // channel. Repacking those pixels would clear the X in XRGB32.
    const source_tile = tilePixel(src);
    const tile_alpha = if (source_tile) |pixel| decode(src.chan, pixel) & 255 else null;
    const opaque_tile = tile_alpha == 255;
    const solid_masked = op == .SoverD and !source_alias and dst.depth >= 8 and
        stencil != null and !stencil.?.repl and stencil.?.depth == 1 and opaque_tile;
    // _memimagedrawsetup preserves the complete destination pixel
    // for operators containing DoutS when the source tile is transparent
    // or the mask tile is zero.
    // A zero sample inside a larger mask still goes through repacking.
    const mask_pixel = if (stencil) |m| tilePixel(m) else null;
    const zero_tile = @backingInt(op) & @backingInt(Op.DoutS) != 0 and (mask_pixel == 0 or tile_alpha == 0);
    const full_mask = stencil == null or mask_pixel == @as(u32, 0xffffffff) >> @as(u5, @intCast(32 - stencil.?.depth));
    const solid_fill = opaque_tile and full_mask and (op == .S or op == .SoverD);
    const solid = solid_fill or solid_masked;
    // Packed destinations share one expanded byte for RGB and write
    // its high bits. Only plain CMAP8 uses writecmap. Solid fills
    // instead use _rgbatoimg, which populates the palette field.
    const packed_color = !solid and dst.depth < 8 and !hasChannel(dst.chan, 3);
    const dst_chan = if (solid) dst.chan else if (packed_color or indexed) scanlineChannel(dst) else grey_chan;
    const dst_map = if (!solid) IndexedAlpha.init(dst.depth, dst_chan) else null;
    const palette_dst = !solid and wideMap(dst_chan, dst.depth);
    const palette_grey = (palette_dst or dst_map != null) and hasChannel(dst_chan, 3);
    const write_chan = if (palette_grey)
        greyScanlineChannel(ignoreMap(dst.chan, false))
    else if (indexed and !solid and !packed_color)
        ignoreMap(dst.chan, false)
    else
        dst_chan;
    // Only memoptdraw and chardraw use the single-pixel source value.
    const packed_tile = if (src.depth < 8 and solid) source_tile else null;
    const read_chan = if (solid) src.chan else scanlineChannel(src);
    const src_map = if (!solid) IndexedAlpha.init(src.depth, read_chan) else null;
    const palette_source = !solid and (wideMap(read_chan, src.depth) or src_map != null);
    const mask_chan = if (stencil) |m| scanlineChannel(m) else 0;
    const palette_mask = if (stencil) |m| wideMap(mask_chan, m.depth) else false;
    const raw_copy = same_format and (boolean_copy or (full_mask and (op == .S or op == .SoverD)));
    // Unlike an opaque memmove, boolcopy reads left to right from
    // live storage even when its source overlaps the output.
    const live_copy = source_alias and boolean_copy and !full_mask;
    const convert_grey = !solid and hasChannel(dst.chan, 3) and (palette_source or !hasChannel(read_chan, 3));
    // _imgtorgba initializes absent colors to 0xaa for solid tiles.
    // When readbyte points directly into a finite byte-aligned image,
    // missing channel shifts are zero, so they select the first byte.
    // Expanded scanlines (including conversion to grey) use zero.
    const missing = if (solid or (!src.repl and !convert_grey and byteChannels(src.chan))) missingRgb(src.chan) else 0;
    const src_layout = rgbaLayout(src);
    // Solid fills and boolean copies convert to the target format
    // directly, bypassing readbyte's shared component pointers.
    const shared_byte = !dst.repl and !solid and !boolean_copy and
        byteChannels(dst.chan) and missingRgb(dst.chan) != 0;
    const layout = if (packed_color) draw.GREY8 else if (shared_byte) dst.chan else if (src_layout == rgbaLayout(dst)) src_layout else 0;
    const use_alpha = if (stencil) |m| alphaChannel(m.chan) else false;
    // For an expanded grey+alpha mask, readbyte writes both bytes
    // despite alphaonly, then reports a one-byte step. Direct finite
    // byte-aligned reads instead follow the actual alpha component.
    const grey_alpha = if (stencil) |m|
        use_alpha and hasChannel(m.chan, 3) and (m.repl or !byteChannels(m.chan))
    else
        false;
    // GREY1 aligned copies read the mask in byte traversal order.
    // In alphadraw the mask sees same-row writes only when both
    // readbyte calls use storage directly. Conversion to grey and
    // palette expansion both buffer the destination scanline.
    const direct_dst = !dst.repl and !hasChannel(dst.chan, 3) and !hasChannel(dst.chan, 5) and byteChannels(dst.chan);
    const live_mask = mask_alias and (aligned or (direct_dst and !source_alias and !mask.?.repl and use_alpha and byteChannels(mask.?.chan)));
    // With direct destination channels, writebyte discards ignored
    // bytes after composing the entire row. Until then an overlapping
    // alpha mask can still read those bytes.
    const delay_padding = live_mask and !aligned and hasPadding(dst.chan) and !zero_tile;
    // chanmatch permits a word calculation when RGB offsets match,
    // even when the fourth destination byte is ignored. Expanded
    // readbyte and readcmap sources use RGBA order.
    // CALC42 can carry between color components when raw source
    // values exceed alpha, even without an overlapping mask.
    const direct_src = !src.repl and src.depth == 32 and byteChannels(src.chan) and !hasChannel(src.chan, 3) and !hasChannel(src.chan, 5);
    const word_layout = if (direct_src) src.chan else src_layout;
    // Missing RGB components also point at byte zero. The alpha-only
    // calculators and SoverD with an alpha input use chanmatch, while
    // alphacalcS for an opaque source and grey mask always writes bytes.
    const opaque_word = delay_padding or switch (op) {
        .SoverD => use_alpha or alphaChannel(src.chan),
        .DinS, .DoutS => alphaChannel(src.chan) or (stencil != null and stencil.?.chan != draw.GREY1),
        else => false,
    };
    const blend_words = direct_dst and dst.depth == 32 and !solid and word_layout != 0 and
        (if (alphaChannel(dst.chan)) alphaChannel(src.chan) and (missing != 0 or shared_byte) else opaque_word) and
        matchingRgbOffsets(word_layout, dst.chan);
    const channels = if (delay_padding or blend_words) encode(dst.chan, 0xffffffff) else 0xffffffff;
    if (delay_padding) {
        if (!clipInput(&r, src, wrappedSub(sp, rect.min))) return;
        if (!clipInput(&r, stencil, wrappedSub(mp, rect.min))) return;
    }
    // Preserve the packed indices before writebyte overwrites them
    // with wider pixels. Two-byte indexed alpha already reads in place.
    const mixed = palette_dst and (palette_grey or hasChannel(dst_chan, 0) or hasChannel(dst_chan, 1) or hasChannel(dst_chan, 2));
    const indices = if ((mixed or (dst_map != null and dst.depth > 16)) and !raw_copy and !boolean_copy and !zero_tile) blk: {
        if (!clipInput(&r, src, wrappedSub(sp, rect.min))) return;
        if (stencil) |m| if (!clipInput(&r, m, wrappedSub(mp, rect.min))) return;
        const n: usize = @intCast(draw.Dx(r));
        break :blk try dst.a.alloc(u8, if (dst_map != null) n * (dst.depth / 8) else n);
    } else null;
    defer if (indices) |bytes| dst.a.free(bytes);
    var iy = r.min.y;
    while (iy < r.max.y) : (iy += 1) {
        const y = if (reverse) r.max.y - 1 - (iy - r.min.y) else iy;
        if (indices) |bytes| {
            const first = dst.bit(draw.Pt(r.min.x, y)) / 8;
            @memcpy(bytes, dst.data[first..][0..bytes.len]);
        }
        // The palette cursor advances independently of the logical
        // pixel. Resolve each byte at its actual address in shared data.
        const shared_src: ?SharedRead = if (observe_rows) .{ .live = source, .dst = dst, .r = r, .y = y, .reverse = reverse } else null;
        const shared_mask: ?SharedRead = if (mask_alias and !live_mask) .{ .live = mask.?, .dst = dst, .r = r, .y = y, .reverse = reverse } else null;
        var palette: PaletteRow = .{ .shared = if (shared_src) |*read| read else null };
        var mask_palette: PaletteRow = .{ .shared = if (shared_mask) |*read| read else null };
        var glyph_bits: ?u8 = null;
        var mask_x: ?i32 = null;
        var grey_byte = false;
        var ix = r.min.x;
        while (ix < r.max.x) : (ix += 1) {
            const x = if (aligned and reverse) r.max.x - 1 - (ix - r.min.x) else ix;
            const p = draw.Pt(x, y);
            const delta = draw.subpt(p, rect.min);
            const source_point = samplePoint(src, wrappedAdd(sp, delta)) orelse continue;
            const coverage: u8 = if (stencil) |m| blk: {
                const at = samplePoint(m, wrappedAdd(mp, delta)) orelse continue;
                // chardraw fetches one live mask byte, consuming its
                // remaining bits before observing writes to the next.
                if (solid_masked) {
                    const bit = m.bit(at);
                    if (glyph_bits == null or bit % 8 == 0) glyph_bits = mask.?.data[bit / 8];
                    const flag = @as(u8, 0x80) >> @intCast(bit % 8);
                    break :blk if (glyph_bits.? & flag != 0) 255 else 0;
                }
                const input = if (live_mask or (mask_alias and rowWasWritten(mask.?, dst, r, y, mask.?.byteAddress(at), reverse))) mask.? else m;
                // readalphafn uses readbyte even for sub-byte masks.
                // Its input step is depth/8, so the first clipped byte
                // repeats unless it also holds the row's exclusive end.
                // At that address readbyte wraps to the first byte.
                if (grey_alpha or (use_alpha and m.depth < 8)) {
                    const mx = mask_x orelse at.x;
                    const sample = expandedMaskSample(m, draw.Pt(mx, at.y), grey_byte, shared_mask);
                    if (m.depth < 8) {
                        const per_byte = 8 / m.depth;
                        mask_x = if ((!grey_alpha or grey_byte) and @divFloor(mx, per_byte) == @divFloor(m.r.max.x, per_byte)) m.r.min.x else mx;
                    } else {
                        mask_x = if (!grey_byte) mx else if (mx + 1 == m.r.max.x) m.r.min.x else mx + 1;
                    }
                    grey_byte = grey_alpha and !grey_byte;
                    break :blk sample;
                }
                const v = if (palette_mask)
                    mask_palette.next(if (live_mask) input else m, at, false, null)
                else if (shared_mask != null and m.depth > 8)
                    decode(mask_chan, shared_mask.?.pixel(m, at))
                else
                    decode(mask_chan, input.pixel(at));
                break :blk @truncate(if (use_alpha) v else encode(draw.GREY8, v));
            } else 255;
            // C buffers the current row before composing. Keep the
            // snapshot for same-row reads and observe earlier writes
            // across replicated rows or different scanline strides.
            const row = if (observe_rows and rowWasWritten(source, dst, r, y, source.byteAddress(source_point), reverse)) source else src;
            // Advance the palette cursor even under a zero mask sample.
            const palette_color = if (palette_source and !raw_copy) palette.next(src, source_point, boolean_copy, src_map) else null;
            if (zero_tile or ((boolean_copy or solid_masked) and coverage == 0)) continue;
            if (raw_copy) {
                const live = live_copy and storageRow(dst, source.byteAddress(source_point)) == y;
                dst.put(p, if (live) source.pixel(source_point) else row.pixel(source_point));
                continue;
            }
            var raw_input: u32 = 0;
            const s = palette_color orelse blk: {
                const bits = packed_tile orelse if (shared_src != null and src.depth > 8)
                    shared_src.?.pixel(src, source_point)
                else
                    row.pixel(source_point);
                raw_input = bits;
                const color = decode(read_chan, bits);
                if (missing == 0) break :blk color;
                const fill = if (solid) 0xaaaaaaaa else (bits & 255) * 0x01010101;
                break :blk color | (missing & fill);
            };
            // readbyte converts color to grey before multiplying by
            // coverage. Converting after the blend changes rounding.
            const input = if (convert_grey) (encode(draw.GREY8, s) * 0x01010100) | (s & 255) else s;
            const i: usize = @intCast(x - r.min.x);
            const mapped = if (dst_map) |fields|
                if (indices) |bytes| fields.rgba(bytes, 2 * i) else fields.rgba(dst.data, dst.bit(p) / 8)
            else if (indices) |bytes|
                decode(draw.CMAP8, bytes[i])
            else
                decode(dst_chan, dst.pixel(p));
            const background = if (palette_grey) (encode(draw.GREY8, mapped) * 0x01010100) | (mapped & 255) else mapped;
            if (blend_words) {
                const fs, const fd = blendFactors(input, background, coverage, op);
                const raw = if (src_layout == 0) raw_input else encode(src_layout, input);
                const word = blendWord(raw, dst.pixel(p), fs, fd);
                dst.put(p, if (delay_padding) word else word & channels);
                continue;
            }
            if (delay_padding and shared_byte) {
                const fs, const fd = blendFactors(input, background, coverage, op);
                dst.put(p, blendSharedBytes(input, dst.pixel(p), layout, op, fs, fd));
                continue;
            }
            const color = compositeLayout(input, background, coverage, op, layout);
            const padding = if (delay_padding) dst.pixel(p) & ~channels else 0;
            dst.put(p, encode(write_chan, color) | padding);
        }
        if (delay_padding) {
            var x = r.min.x;
            while (x < r.max.x) : (x += 1) {
                const p = draw.Pt(x, y);
                dst.put(p, dst.pixel(p) & channels);
            }
        }
    }
}

test "all twelve compositing operations match libmemdraw at partial coverage" {
    const expected = [_]u32{ 0x00000000, 0x0a283a58, 0x19100825, 0x2438427c, 0x040f1620, 0x0e375078, 0x1d1e1d45, 0x2747589d, 0x170e0721, 0x21364178, 0x301d0e45, 0x3a45499d };
    for (expected, 0..) |color, i| try std.testing.expectEqual(color, composite(0x5a371b82, 0x0e375078, 136, @fromBackingInt(@intCast(i))));
}
test "RGB16 blends narrow raw RGBA components to bytes before repacking" {
    const a = std.testing.allocator;
    const r = draw.Rect(0, 0, 1, 1);
    var rgb = try Image.init(a, r, draw.RGB16);
    defer rgb.deinit();
    var rgba = try Image.init(a, r, draw.RGBA32);
    defer rgba.deinit();
    var mask = try Image.init(a, r, draw.GREY8);
    defer mask.deinit();
    mask.put(draw.ZP, 185);

    // Raw loadmemimage bytes can exceed alpha. Compare the C packed
    // pixels with and without the mask in each conversion direction.
    for ([_]?Image{ null, mask }, 0..) |stencil, i| {
        rgb.put(draw.ZP, 0xb66d);
        rgba.put(draw.ZP, 0x6e25dc93);
        try memimagedraw(rgb, r, rgba, draw.ZP, stencil, draw.ZP, .SoverD);
        try std.testing.expectEqual(([_]u32{ 0xbbe1, 0xbc9b })[i], rgb.pixel(draw.ZP));

        rgb.put(draw.ZP, 0xdc93);
        rgba.put(draw.ZP, 0x48ffb66d);
        try memimagedraw(rgba, r, rgb, draw.ZP, stencil, draw.ZP, .DoverS);
        try std.testing.expectEqual(([_]u32{ 0xc7530fff, 0xa43cf7d7 })[i], rgba.pixel(draw.ZP));
    }
}

test "overflow in packed alpha scanlines follows C component pairs" {
    const a = std.testing.allocator;
    const r = draw.Rect(0, 0, 16, 2);
    var mask = try Image.init(a, r, draw.GREY1);
    defer mask.deinit();
    @memcpy(mask.data, &[_]u8{ 0x53, 0xba, 0x62, 0x55 });
    var grey = try Image.init(a, r, draw.GREY8);
    defer grey.deinit();
    grey.fill(0xbbbbbbff);

    // Raw source bytes deliberately exceed alpha. Compare C scanlines
    // in both matching and mismatched channel orders, including the
    // expanded RGBA rows of replicated two-byte images.
    const channels = [_]u32{ draw.strtochan("a8r8"), draw.strtochan("r8a8"), draw.RGBA32, draw.ARGB32, draw.ABGR32, draw.strtochan("a4r4g4b4") };
    const checksums = [_]u32{ 0x1a55645d, 0xfa6a6ea4, 0x27015055, 0x049df036, 0x05ae2c6a, 0xd65361bf };
    for (channels, checksums, 0..) |chan, expected, c| {
        var crc = std.hash.Crc32.init();
        for (channels[2..]) |out| {
            var dst = try Image.init(a, r, out);
            defer dst.deinit();
            for ([_]bool{ true, false }) |repl| {
                var src = try Image.init(a, if (repl) draw.Rect(0, 0, 7, 2) else r, chan);
                defer src.deinit();
                for (src.data, 0..) |*byte, i| byte.* = @truncate(i * 57 + 81);
                src.repl = repl;
                src.clipr = r;
                for ([_]?Image{ null, mask, grey }) |stencil| {
                    for (0..12) |op| {
                        for (dst.data, 0..) |*byte, i| byte.* = if (c < 2 and out == draw.RGBA32 and i % 4 == 0) 255 else @truncate(13 + i * 45);
                        try memimagedraw(dst, r, src, draw.ZP, stencil, draw.ZP, @fromBackingInt(@intCast(op)));
                        crc.update(dst.data);
                    }
                }
            }
        }
        try std.testing.expectEqual(expected, crc.final());
    }
}

test "incomplete byte-channel destinations share component writes like libmemdraw" {
    const a = std.testing.allocator;
    const r = draw.Rect(0, 0, 16, 2);
    var mask = try Image.init(a, r, draw.GREY1);
    defer mask.deinit();
    @memcpy(mask.data, &[_]u8{ 0x53, 0xba, 0x62, 0x55 });
    var grey = try Image.init(a, r, draw.GREY8);
    defer grey.deinit();
    grey.fill(0xbbbbbbff);

    // C unloadmemimage bytes for opaque tiles, repeated scanlines
    // and finite sources with all twelve operators.
    const names = [_][]const u8{
        "r8",       "g8",       "b8",       "a8",
        "r8g8",     "g8r8",     "r8b8",     "b8r8",
        "g8b8",     "b8g8",     "a8r8",     "r8a8",
        "a8g8",     "g8a8",     "a8b8",     "b8a8",
        "x8r8",     "r8x8",     "x8g8",     "g8x8",
        "x8b8",     "b8x8",     "x8a8",     "a8x8",
        "r8g8a8",   "r8a8g8",   "a8b8r8",   "g8x8r8",
        "x8b8g8",   "r8g8b8",   "a8r8x8g8", "x8g8a8r8",
        "r8x8b8a8", "b8a8x8g8", "g8x8a8b8", "r8g8b8a8",
    };
    const checksums = [_]u32{
        0x65c88164, 0x836fe294, 0xd5a0206c, 0x0b88be5f,
        0xff63b412, 0x9559f1a2, 0xa0888920, 0x01b3f7b1,
        0xa8376072, 0x63365b53, 0xa270d260, 0xdf755dd4,
        0xc0f57e82, 0xc621a535, 0x9f1e43b0, 0x3653c6d6,
        0x38e77810, 0xdc837040, 0x5a62d4f2, 0xdbfe8954,
        0x0589e9c0, 0x445621f9, 0x9938fa56, 0xbaa43da2,
        0x745ad577, 0x4dbd91b5, 0x98708b08, 0xc94b9b0e,
        0xe02cfe95, 0x3e82e947, 0x477af49f, 0x290ff84f,
        0xfb60a37c, 0xcc15ffa1, 0x9b0a3364, 0x6bfee7d2,
    };
    for (names, checksums) |name, expected| {
        var dst = try Image.init(a, r, draw.strtochan(name));
        defer dst.deinit();
        var crc = std.hash.Crc32.init();
        for ([_]u32{ draw.RGB16, draw.RGBA32, draw.GREY8 }) |chan| {
            for ([_]R{ draw.Rect(0, 0, 1, 1), draw.Rect(0, 0, 7, 2), r }, 0..) |bounds, kind| {
                var src = try Image.init(a, bounds, chan);
                defer src.deinit();
                for (src.data, 0..) |*byte, i| {
                    const value = i * 57 + 81;
                    byte.* = if (chan != draw.RGBA32)
                        @truncate(value)
                    else if (i % 4 != 0)
                        @intCast(value % 193)
                    else if (kind == 0) 255 else 192;
                }
                src.repl = kind < 2;
                src.clipr = r;
                for ([_]?Image{ null, mask, grey }) |stencil| {
                    for (0..12) |op| {
                        for (dst.data, 0..) |*byte, i| byte.* = @truncate(13 + i * 45);
                        try memimagedraw(dst, r, src, draw.ZP, stencil, draw.ZP, @fromBackingInt(@intCast(op)));
                        crc.update(dst.data);
                    }
                }
            }
        }
        try std.testing.expectEqual(expected, crc.final());
    }
}

test "missing source RGB components match C solid, expanded and direct reads" {
    const a = std.testing.allocator;
    const r = draw.Rect(0, 0, 16, 2);
    var mask = try Image.init(a, r, draw.GREY1);
    defer mask.deinit();
    @memcpy(mask.data, &[_]u8{ 0x53, 0xba, 0x62, 0x55 });
    var grey = try Image.init(a, r, draw.GREY8);
    defer grey.deinit();
    grey.fill(0xbbbbbbff);

    // C unloadmemimage bytes for every operator and mask combination.
    const names = [_][]const u8{ "r8", "g8", "b8", "a8", "x8", "r8g8", "r8b8", "a8r8", "r8a8" };
    const checksums = [_]u32{ 0x1c7c0695, 0xbbe49ee4, 0xde1df9d2, 0x80dc6831, 0x06a0c76e, 0x0697850b, 0x7252a09a, 0x42f9a2a5, 0x7f21500e };
    for (names, checksums) |name, expected| {
        var crc = std.hash.Crc32.init();
        for ([_]u32{ draw.RGB16, draw.GREY8, draw.RGBA32 }) |chan| {
            var dst = try Image.init(a, r, chan);
            defer dst.deinit();
            for ([_]R{ draw.Rect(0, 0, 1, 1), draw.Rect(0, 0, 7, 2), r }, 0..) |bounds, kind| {
                var src = try Image.init(a, bounds, draw.strtochan(name));
                defer src.deinit();
                for (src.data, 0..) |*byte, i| {
                    if (kind == 0) {
                        byte.* = 255;
                    } else if (src.depth == 16 and alphaChannel(src.chan)) {
                        const alpha_offset: usize = if (name[0] == 'a') 1 else 0;
                        byte.* = if (i % 2 == alpha_offset) 192 else @intCast((i * 57 + 81) % 193);
                    } else byte.* = @truncate(i * 57 + 81);
                }
                src.repl = kind < 2;
                src.clipr = r;
                for ([_]?Image{ null, mask, grey }) |stencil| {
                    for (0..12) |op| {
                        for (dst.data, 0..) |*byte, i| byte.* = if (chan == draw.RGBA32 and i % 4 == 0) 255 else @truncate(13 + i * 45);
                        try memimagedraw(dst, r, src, draw.ZP, stencil, draw.ZP, @fromBackingInt(@intCast(op)));
                        crc.update(dst.data);
                    }
                }
            }
        }
        try std.testing.expectEqual(expected, crc.final());
    }
}

test "clipped padded palette sources and masks follow readcmap byte order" {
    const a = std.testing.allocator;
    const r = draw.Rect(0, 0, 18, 2);
    var dst = try Image.init(a, r, draw.RGB16);
    defer dst.deinit();
    dst.clipr.min.x = 1;
    var mask = try Image.init(a, r, draw.GREY1);
    defer mask.deinit();
    @memcpy(mask.data, &[_]u8{ 0x53, 0xba, 0, 0x62, 0x55, 0xff });
    mask.clipr.min.x = 2;
    var grey = try Image.init(a, r, draw.GREY8);
    defer grey.deinit();
    grey.fill(0xbbbbbbff);

    // Pinned C unloadmemimage CRCs for a solid tile, a repeated row
    // and a finite image. Only solid fills respect the declared byte order.
    for ([_]u32{ pad_map, map_pad }, [_]u32{ 0xd22bf833, 0x82d977a2 }) |chan, tile| {
        for ([_]u32{ tile, 0xd60d614c, 0xb6e73313 }, 0..) |expected, kind| {
            var src = try Image.init(a, if (kind == 0) draw.Rect(2, 0, 3, 1) else draw.Rect(2, 0, 7, 2), chan);
            defer src.deinit();
            for (src.data, 0..) |*byte, i| byte.* = @truncate(i * 57 + 81);
            src.repl = kind < 2;
            if (src.repl) src.clipr = r;
            var crc = std.hash.Crc32.init();
            for ([_]?Image{ null, mask, grey, src }, 0..) |stencil, k| {
                for (0..12) |op| {
                    for (dst.data, 0..) |*byte, i| byte.* = @truncate(13 + i * 45);
                    try memimagedraw(dst, r, if (k == 3) grey else src, draw.ZP, stencil, draw.ZP, @fromBackingInt(@intCast(op)));
                    crc.update(dst.data);
                }
            }
            try std.testing.expectEqual(expected, crc.final());
        }
    }
}

test "padded indexed destinations match C scanlines, solid fills and raw copies" {
    const a = std.testing.allocator;
    const r = draw.Rect(0, 0, 4, 1);
    var mask = try Image.init(a, r, draw.GREY1);
    defer mask.deinit();
    mask.data[0] = 0x50;

    // CRCs of C unloadmemimage bytes over all twelve operators with
    // and without a one-bit stencil. Include both bytes of every pixel.
    for ([_]u32{ draw.strtochan("x8m8"), draw.strtochan("m8x8") }, [_]u32{ 0xaeead133, 0x3c15e52f }) |chan, expected| {
        var dst = try Image.init(a, r, chan);
        defer dst.deinit();
        var crc = std.hash.Crc32.init();
        for (0..3) |kind| {
            var src = try Image.init(a, if (kind == 0) draw.Rect(0, 0, 1, 1) else r, if (kind == 2) chan else draw.RGB16);
            defer src.deinit();
            const bytes = [_]u8{ 0x93, 0xdc, 0x25, 0x6e, 0xb7, 0, 0x49, 0x92 };
            @memcpy(src.data, bytes[0..src.data.len]);
            src.repl = kind == 0;
            src.clipr = r;
            for ([_]?Image{ null, mask }) |stencil| {
                for (0..12) |op| {
                    @memcpy(dst.data, &[_]u8{ 1, 2, 3, 4, 5, 6, 7, 8 });
                    try memimagedraw(dst, r, src, draw.ZP, stencil, draw.ZP, @fromBackingInt(@intCast(op)));
                    crc.update(dst.data);
                }
            }
        }
        try std.testing.expectEqual(expected, crc.final());
    }
}

test "indexed alpha scanlines and solid tile draws match libmemdraw" {
    const a = std.testing.allocator;
    const r = draw.Rect(0, 0, 2, 1);
    var src = try Image.init(a, r, draw.CMAP8);
    defer src.deinit();
    src.data[0] = 53;
    src.data[1] = 54;
    var tile = try Image.init(a, draw.Rect(0, 0, 1, 1), draw.CMAP8);
    defer tile.deinit();
    tile.data[0] = 53;
    tile.repl = true;
    tile.clipr = r;
    var clear = try Image.init(a, tile.r, draw.RGBA32);
    defer clear.deinit();
    clear.fill(0);
    clear.repl = true;
    clear.clipr = r;

    const cases = [_]struct { u32, u32, u32 }{
        .{ draw.strtochan("m8a8"), 0x00ff, 0x35ff },
        .{ draw.strtochan("a8m8"), 0xff00, 0xff35 },
    };
    for (cases) |case| {
        const chan, const alpha, const solid = case;
        var dst = try Image.init(a, r, chan);
        defer dst.deinit();
        try memimagedraw(dst, r, tile, draw.ZP, null, draw.ZP, .S);
        try std.testing.expectEqual(solid, dst.pixel(draw.ZP));
        try memimagedraw(dst, r, clear, draw.ZP, null, draw.ZP, .SoverD);
        try std.testing.expectEqual(solid, dst.pixel(draw.ZP));
        try memimagedraw(src, r, dst, draw.ZP, null, draw.ZP, .S);
        try std.testing.expectEqual(@as(u32, 53), src.pixel(draw.Pt(1, 0)));
        try memimagedraw(dst, r, src, draw.ZP, null, draw.ZP, .D);
        try std.testing.expectEqual(alpha, dst.pixel(draw.ZP));
        try memimagedraw(dst, r, src, draw.ZP, null, draw.ZP, .SoverD);
        try std.testing.expectEqual(alpha, dst.pixel(draw.Pt(1, 0)));
    }
}

fn constantChannelTile(name: []const u8, full: bool) !Image {
    var im = try Image.init(std.testing.allocator, draw.Rect(0, 0, 1, 1), draw.strtochan(name));
    const bytes = [_]u8{ 0x43, 0x75, 0x1d, 0x53 };
    if (full) @memset(im.data, 255) else @memcpy(im.data, bytes[0..im.data.len]);
    im.repl = true;
    im.clipr = draw.Rect(-100, -100, 100, 100);
    return im;
}

test "mixed grey and color tiles match C solid fills and replicated scanlines" {
    const r = draw.Rect(0, 0, 12, 2);
    // C unloadmemimage CRCs include both partial and full mask tiles.
    const masks = [_][]const u8{ "k8", "k8a8", "a8k8", "k8r8", "b8k8", "m8a8", "a8m8", "k4a2r2" };
    const names = [_][]const u8{
        "r8k8",   "k8r8",   "g8k8",   "k8g8",   "b8k8",   "k8b8",
        "r8a8k8", "k8a8g8", "a8b8k8", "k4r2a2", "g2k4a2", "a2b2k4",
        "k8",     "k8a8",   "a8k8",   "r5g6b5", "m8a8",   "a8m8",
    };
    const checksums = [_]u32{
        0xafb6d7d1, 0x5a491a1f, 0xf3261ecb, 0x5a491a1f, 0xf3490eaa, 0x5a491a1f,
        0x8c4fed72, 0xe5ad130b, 0x632cc34e, 0x345a1107, 0x37487781, 0xd683a478,
        0x51beea64, 0x7953206c, 0x8c4fed72, 0x91c943f5, 0x69ef788d, 0x8de813c9,
    };
    for (names, checksums) |name, expected| {
        var src = try constantChannelTile(name, false);
        defer src.deinit();
        var crc = std.hash.Crc32.init();
        for ([_]u32{ draw.GREY8, draw.RGB16, draw.RGBA32 }) |chan| {
            var dst = try Image.init(std.testing.allocator, r, chan);
            defer dst.deinit();
            dst.clipr = draw.Rect(1, 0, 11, 2);
            for (masks) |mask_name| {
                for ([_]bool{ false, true }) |full| {
                    var mask = try constantChannelTile(mask_name, full);
                    defer mask.deinit();
                    for (0..12) |op| {
                        for (dst.data, 0..) |*byte, i| byte.* = @intCast((13 + i * 45) % 128);
                        try memimagedraw(dst, r, src, draw.Pt(-4, -2), mask, draw.Pt(-1, -5), @fromBackingInt(@intCast(op)));
                        crc.update(dst.data);
                    }
                }
            }
        }
        try std.testing.expectEqual(expected, crc.final());
    }
}

test "grey and indexed destinations follow packed and expanded scanline writes" {
    const a = std.testing.allocator;
    const r = draw.Rect(0, 0, 16, 2);
    var mask = try Image.init(a, r, draw.GREY8);
    defer mask.deinit();
    for (mask.data, 0..) |*byte, i| byte.* = @intCast((51 + i * 37) % 128);

    // C unloadmemimage CRCs for clipped solid, tiled and finite sources.
    const names = [_][]const u8{
        "m1",     "m2",     "m4",     "m8",     "m8a8",   "a8m8",   "m4a4",   "a4m4",
        "m4x4",   "x4m4",   "m4k4",   "k4m4",   "m8a4x4", "x4a4m8", "m8x4a4", "a4x4m8",
        "x4m8a4", "a4m8x4", "k1a1",   "a1k1",   "k2a2",   "a2k2",   "k1a3",   "a1k3",
        "k4a4",   "a4k4",   "k8a8",   "a8k8",   "k8a8r8", "a8g8k8", "b8k8a8", "k4r2a2",
        "a2k4r2", "r2a2k4", "k8a8x8", "x2a2k4",
    };
    const checksums = [_]u32{
        0x8836a216, 0x956bca4a, 0xc325f1cf, 0x70a256ca, 0xab7cfe54, 0xef3e76db,
        0xde2fd966, 0x4e83176d, 0x6a9aad7c, 0xc0721402, 0x1015c856, 0x406a0074,
        0x540dff6b, 0x11b99795, 0xdd20c209, 0x06777558, 0x6f9da9f3, 0xdb8a000f,
        0x60595aa1, 0x1e71ca82, 0x0ced0e70, 0xd572e9fc, 0xcb4c3550, 0x13a55951,
        0x5cf757f0, 0x5b7c8aff, 0x5447fc55, 0x28cce599, 0x4f5fdb34, 0x056ce52c,
        0x96f60635, 0x0a50c683, 0x4fb523c3, 0x7bedf4b7, 0x6ed56680, 0x3abbeb39,
    };
    for (names, checksums) |name, expected| {
        var crc = std.hash.Crc32.init();
        for ([_]u32{ draw.GREY1, draw.GREY2, draw.GREY4, draw.GREY8, draw.RGB16 }) |chan| {
            var dst = try Image.init(a, r, draw.strtochan(name));
            defer dst.deinit();
            dst.clipr = draw.Rect(1, 0, 15, 2);
            for ([_]R{ draw.Rect(0, 0, 1, 1), draw.Rect(0, 0, 5, 2), r }, 0..) |bounds, kind| {
                var src = try Image.init(a, bounds, chan);
                defer src.deinit();
                for (src.data, 0..) |*byte, i| byte.* = @intCast((37 + i * 71) % 128);
                src.repl = kind < 2;
                src.clipr = r;
                for ([_]?Image{ null, mask }) |stencil| {
                    for (0..12) |op| {
                        for (dst.data, 0..) |*byte, i| byte.* = @intCast((13 + i * 45) % 128);
                        try memimagedraw(dst, r, src, draw.ZP, stencil, draw.ZP, @fromBackingInt(@intCast(op)));
                        crc.update(dst.data);
                    }
                }
            }
        }
        try std.testing.expectEqual(expected, crc.final());
    }
}

test "indexed scanlines convert to grayscale according to source depth" {
    const a = std.testing.allocator;
    const r = draw.Rect(0, 0, 16, 2);
    var mask = try Image.init(a, r, draw.GREY8);
    defer mask.deinit();
    for (mask.data, 0..) |*byte, i| byte.* = @intCast((51 + i * 37) % 128);

    // Pinned C CRCs for clipped solid, tiled and finite sources. RGB16
    // checks the same read paths without grayscale conversion.
    const names = [_][]const u8{
        "m1",   "m2",   "m4",   "m8",   "m8a8", "a8m8", "m4a4", "a4m4",
        "m4x4", "x4m4", "m4k4", "k4m4", "m8k8", "k8m8", "m8r8", "r8m8",
    };
    const checksums = [_]u32{
        0xb10070a7, 0x41cb2e13, 0x7fac9733, 0xe866348a, 0x0ea9bb39, 0x085475fd, 0xad25b597, 0xb04a469c,
        0xefe4d4d1, 0xa4353117, 0xd2e8cc61, 0x050ae120, 0x9156f4eb, 0x01238c64, 0x9156f4eb, 0x75b6c311,
    };
    for (names, checksums) |name, expected| {
        var crc = std.hash.Crc32.init();
        for ([_]bool{ false, true }) |as_mask| {
            for ([_]u32{ draw.GREY1, draw.GREY2, draw.GREY4, draw.GREY8, draw.RGB16 }) |chan| {
                var dst = try Image.init(a, r, chan);
                defer dst.deinit();
                dst.clipr = draw.Rect(1, 0, 15, 2);
                for ([_]R{ draw.Rect(0, 0, 1, 1), draw.Rect(0, 0, 5, 2), r }, 0..) |bounds, kind| {
                    var src = try Image.init(a, bounds, draw.strtochan(name));
                    defer src.deinit();
                    for (src.data, 0..) |*byte, i| byte.* = @intCast((37 + i * 71) % 128);
                    src.repl = kind < 2;
                    src.clipr = r;
                    for ([_]?Image{ null, mask }) |stencil| {
                        if (as_mask and stencil == null) continue;
                        for (0..12) |op| {
                            for (dst.data, 0..) |*byte, i| byte.* = @intCast((13 + i * 45) % 128);
                            try memimagedraw(dst, r, if (as_mask) mask else src, draw.ZP, if (as_mask) src else stencil, draw.ZP, @fromBackingInt(@intCast(op)));
                            crc.update(dst.data);
                        }
                    }
                }
            }
        }
        try std.testing.expectEqual(expected, crc.final());
    }
}

test "indexed alpha masks use the declared grey component on expanded scanlines" {
    const a = std.testing.allocator;
    const r = draw.Rect(0, 0, 16, 2);
    var dst = try Image.init(a, r, draw.RGB16);
    defer dst.deinit();
    dst.clipr = draw.Rect(1, 0, 15, 2);
    var src = try Image.init(a, draw.Rect(0, 0, 5, 2), draw.RGB16);
    defer src.deinit();
    for (src.data, 0..) |*b, i| b.* = @intCast((37 + 71 * i) % 128);
    src.repl = true;
    src.clipr = draw.Rect(-10, -7, 22, 6);

    // C unloadmemimage CRCs, including palette-only color controls.
    const names = [_][]const u8{
        "m8a8",   "a8m8",   "a4m4",   "m4a4",   "m8a4x4", "x4a4m8",
        "m8k8a8", "k8m8a8", "a8m8k8", "a8k8m8", "k8a8m8", "m8a8k8",
        "m8k4a4", "k4a4m8", "m8a4k4", "a4k4m8",
    };
    const checksums = [_]u32{
        0x855bc24a, 0x89fd9d52, 0x78cf2f86, 0x1d87a119, 0x677e6ed7, 0x4cee9dfe,
        0x52481ca3, 0xf4de9f0b, 0xec87100a, 0x4def6f33, 0x98b3cfa4, 0x9f4d3335,
        0x781b5bb1, 0xa4a5b922, 0xb9cdca0b, 0x3119cbd8,
    };
    for (names, checksums) |name, expected| {
        var crc = std.hash.Crc32.init();
        for ([_]bool{ false, true }) |repl| {
            var m = try Image.init(a, if (repl) draw.Rect(-3, -2, 2, 1) else draw.Rect(-4, -2, 15, 3), draw.strtochan(name));
            defer m.deinit();
            for (m.data, 0..) |*b, i| b.* = @intCast((51 + 37 * i) % 128);
            m.repl = repl;
            m.clipr = draw.Rect(-2, -2, 14, 3);
            for ([_]i32{ 0, 1, 2 }) |q| {
                for (0..12) |op| {
                    for (dst.data, 0..) |*b, i| b.* = @intCast((13 + 45 * i) % 128);
                    try memimagedraw(dst, r, src, draw.Pt(-q, q), m, draw.Pt(-2 - q, q - 1), @fromBackingInt(@intCast(op)));
                    crc.update(dst.data);
                }
            }
        }
        try std.testing.expectEqual(expected, crc.final());
    }
}

test "negative tiled pattern origins follow clipped source and mask rows" {
    const a = std.testing.allocator;
    const r = draw.Rect(-13, -5, 12, 4);
    var dst = try Image.init(a, r, draw.RGB16);
    defer dst.deinit();
    dst.clipr = draw.Rect(-11, -4, 10, 4);
    var src = try Image.init(a, draw.Rect(-4, -1, 3, 2), draw.RGB16);
    defer src.deinit();
    for (src.data, 0..) |*b, i| b.* = @truncate(37 + 71 * i);
    src.repl = true;
    src.clipr = draw.Rect(-10, -7, 12, 6);

    // C unloadmemimage CRCs include finite and repeated masks. Moving
    // the origins independently changes which input clips the first pixel.
    const names = [_][]const u8{ "k1", "k2", "k4", "k8", "k8a8", "a8k8", "k4a4", "a4k4", "r8g8b8a8" };
    const checksums = [_]u32{ 0xe9982542, 0xf5e4631a, 0x7fa4916f, 0x9eeec939, 0x4ebfd9c4, 0x64adef3e, 0xbf41f229, 0xa8997a64, 0xc4d60ee6 };
    for (names, checksums) |name, expected| {
        var crc = std.hash.Crc32.init();
        for ([_]bool{ false, true }) |repl| {
            var m = try Image.init(a, if (repl) draw.Rect(-3, -2, 2, 1) else draw.Rect(-12, -9, 14, 5), draw.strtochan(name));
            defer m.deinit();
            for (m.data, 0..) |*b, i| b.* = @truncate(51 + 37 * i);
            m.repl = repl;
            m.clipr = draw.Rect(-9, -5, 14, 4);
            for ([_]i32{ 0, 1, 2, 3 }) |q| {
                for (0..12) |op| {
                    for (dst.data, 0..) |*b, i| b.* = @truncate(13 + 45 * i);
                    try memimagedraw(dst, draw.Rect(-14, -6, 13, 5), src, draw.Pt(-14 + q, -6 - q), m, draw.Pt(-11 - q, -8 + q), @fromBackingInt(@intCast(op)));
                    crc.update(dst.data);
                }
            }
        }
        try std.testing.expectEqual(expected, crc.final());
    }
}

test "packed alpha sources under clipped finite masks match libmemdraw" {
    const a = std.testing.allocator;
    const r = draw.Rect(0, 0, 16, 2);
    const names = [_][]const u8{
        "a1",     "a2",     "a4",     "k1a1",   "k2a2",   "a2k2",
        "r2a2",   "a2r2",   "m2a2",   "a2m2",   "m8a4x4", "x4a4m8",
        "m8x4a4", "a4x4m8", "x4m8a4", "a4m8x4", "a4k4",   "k4a4",
    };
    // C unloadmemimage CRCs for each source through all four masks.
    const checksums = [_]u32{
        0x6febf298, 0x139efebb, 0x4ed3d2de, 0xd2ea1e3a, 0xebcaaba,  0x4ed3d2de,
        0x9b1be6d0, 0x4ed3d2de, 0xa2b5e17,  0x4ed3d2de, 0x47338609, 0xda11d2b7,
        0xb8de845b, 0xda11d2b7, 0x23d29f73, 0xda11d2b7, 0x31a46557, 0x8db704bd,
    };
    for (names, checksums) |name, expected| {
        var crc = std.hash.Crc32.init();
        for ([_]u32{ draw.GREY4, draw.GREY8, draw.RGB16, draw.RGBA32 }) |chan| {
            var dst = try Image.init(a, r, chan);
            defer dst.deinit();
            for ([_]u32{ draw.GREY1, draw.GREY2, draw.GREY8, draw.strtochan("a1") }) |mask_chan| {
                var mask = try Image.init(a, r, mask_chan);
                defer mask.deinit();
                for (mask.data, 0..) |*b, i| b.* = @intCast((77 + i * 37) % 128);
                mask.clipr = draw.Rect(2, 0, 14, 2);
                for ([_]R{ draw.Rect(0, 0, 1, 1), draw.Rect(0, 0, 7, 2), r }, 0..) |bounds, kind| {
                    var src = try Image.init(a, bounds, draw.strtochan(name));
                    defer src.deinit();
                    const seed: usize = if (kind == 0) 127 else 43;
                    for (src.data, 0..) |*b, i| b.* = @intCast((seed + i * 37) % 128);
                    src.repl = kind < 2;
                    src.clipr = r;
                    for (0..12) |op| {
                        for (dst.data, 0..) |*b, i| b.* = @intCast((25 + i * 37) % 128);
                        try memimagedraw(dst, r, src, draw.ZP, mask, draw.ZP, @fromBackingInt(@intCast(op)));
                        crc.update(dst.data);
                    }
                }
            }
        }
        try std.testing.expectEqual(expected, crc.final());
    }
}

test "partial coverage from packed alpha mask scanlines follows clipped byte offsets" {
    const a = std.testing.allocator;
    const r = draw.Rect(0, 0, 16, 2);
    // Pinned C unloadmemimage results for finite and repeated masks,
    // with clips starting in different bytes of the packed rows.
    const names = [_][]const u8{
        "k2",   "k4",   "a1",   "a2",   "a4",
        "k1a1", "a1k1", "k2a2", "a2k2", "r2a2",
        "a2r2", "m2a2", "a2m2", "a4k4", "k4a4",
    };
    const checksums = [_]u32{
        0x4fcd80e9, 0xb4365fb2, 0x7ab5c0c9, 0x77b13d59, 0xa32683ae,
        0xcb851943, 0xa2293c3b, 0x89cd7f16, 0x6d038ac3, 0xb2233adc,
        0x56edcf09, 0xb2233adc, 0x56edcf09, 0x581bab07, 0x49323213,
    };
    for (names, checksums) |name, expected| {
        var crc = std.hash.Crc32.init();
        for ([_]u32{ draw.GREY1, draw.GREY2, draw.GREY4, draw.GREY8 }) |channel| {
            var dst = try Image.init(a, r, channel);
            defer dst.deinit();
            for ([_]u32{ draw.GREY4, draw.RGB16, draw.RGBA32 }) |source| {
                var src = try Image.init(a, r, source);
                defer src.deinit();
                for (src.data, 0..) |*b, i| b.* = @intCast((43 + i * 37) % 128);
                for ([_]bool{ false, true }) |repl| {
                    var mask = try Image.init(a, if (repl) draw.Rect(0, 0, 7, 2) else r, draw.strtochan(name));
                    defer mask.deinit();
                    for (mask.data, 0..) |*b, i| b.* = @intCast((77 + i * 37) % 128);
                    mask.repl = repl;
                    mask.clipr = r;
                    for ([_]i32{ 1, 5 }) |left| {
                        dst.clipr = draw.Rect(left, 0, 15, 2);
                        for (0..12) |op| {
                            for (dst.data, 0..) |*b, i| b.* = @intCast((25 + i * 37) % 128);
                            try memimagedraw(dst, r, src, draw.ZP, mask, draw.ZP, @fromBackingInt(@intCast(op)));
                            crc.update(dst.data);
                        }
                    }
                }
            }
        }
        try std.testing.expectEqual(expected, crc.final());
    }
}

test "replicated tiles clip across negative packed destination edges" {
    const a = std.testing.allocator;
    const r = draw.Rect(-11, -2, 14, 3);
    var mask = try Image.init(a, draw.Rect(-3, -1, 2, 1), draw.GREY2);
    defer mask.deinit();
    for (mask.data, 0..) |*b, i| b.* = @intCast((77 + i * 37) % 128);
    mask.repl = true;
    mask.clipr = draw.Rect(-10, -4, 16, 9);

    // C unloadmemimage bytes include both edge bytes of every row.
    const names = [_][]const u8{ "k1", "k2", "k4", "r1", "g2", "b4", "a4", "r2g2", "k2a2", "m4" };
    const checksums = [_]u32{ 0xfa59b251, 0x40a38fdf, 0x16c548e6, 0xeb1deb0e, 0xa98ad17b, 0x3f764d2e, 0x38b86d10, 0x39074f63, 0x8e04729b, 0x3f764d2e };
    for (names, checksums) |name, expected| {
        var crc = std.hash.Crc32.init();
        var dst = try Image.init(a, r, draw.strtochan(name));
        defer dst.deinit();
        for ([_]u32{ draw.GREY1, draw.GREY2, draw.GREY4, draw.GREY8, draw.RGB16, draw.RGBA32, draw.strtochan("k2a2") }) |chan| {
            for ([_]R{ draw.Rect(-1, 0, 0, 1), draw.Rect(0, 0, 1, 1), draw.Rect(-5, -1, 3, 2) }) |bounds| {
                var src = try Image.init(a, bounds, chan);
                defer src.deinit();
                for (src.data, 0..) |*b, i| b.* = @intCast((43 + i * 37) % 128);
                src.repl = true;
                src.clipr = draw.Rect(-12, -6, 20, 6);
                for ([_]R{ draw.Rect(-8, -1, 11, 2), draw.Rect(-9, -2, -6, 2) }) |clip| {
                    dst.clipr = clip;
                    for ([_]?Image{ null, mask }) |stencil| {
                        for (0..12) |op| {
                            for (dst.data, 0..) |*b, i| b.* = @intCast((25 + i * 37) % 128);
                            try memimagedraw(dst, r, src, draw.Pt(-13, -3), stencil, draw.Pt(-11, -1), @fromBackingInt(@intCast(op)));
                            crc.update(dst.data);
                        }
                    }
                }
            }
        }
        try std.testing.expectEqual(expected, crc.final());
    }
}

test "negative packed tile origins in clipped grayscale draws match libmemdraw" {
    const a = std.testing.allocator;
    // C memimagedraw CRCs include the unchanged bits on either side
    // of the clipped span. The mask, when present, is a GREY2 tile.
    const cases = [_]struct { u32, i32, i32, ?i32, Op, u32 }{
        .{ draw.GREY1, -1, 1, null, .SoverD, 0x14573ba8 },
        .{ draw.GREY1, -8, 1, null, .SoverD, 0x9b99eb52 },
        .{ draw.GREY2, -1, 1, null, .SoverD, 0x3c756d9b },
        .{ draw.GREY2, -1, 2, null, .SoverD, 0x162ae719 },
        .{ draw.GREY4, -1, 1, null, .SoverD, 0x6f1140fe },
        .{ draw.GREY4, -1, 1, 0, .SoverD, 0x6d37987b },
        .{ draw.GREY4, 0, 1, -3, .SoverD, 0x5db06d93 },
        .{ draw.GREY4, 0, 1, -3, .S, 0x1dda5a43 },
    };
    for (cases) |case| {
        const chan, const x, const width, const mx, const op, const expected = case;
        var dst = try Image.init(a, draw.Rect(-8, -1, 16, 3), chan);
        defer dst.deinit();
        dst.clipr = draw.Rect(-5, 0, 13, 2);
        for (dst.data, 0..) |*byte, i| byte.* = @truncate(i * 41 + 77);
        var src = try Image.init(a, draw.Rect(x, 0, x + width, 1), chan);
        defer src.deinit();
        src.repl = true;
        src.clipr = draw.Rect(-100, -100, 100, 100);
        src.fill(0x999999ff);
        try std.testing.expect(src.pixel(src.r.min) != 0);
        const left = mx orelse 0;
        var mask = try Image.init(a, draw.Rect(left, 0, left + 1, 1), draw.GREY2);
        defer mask.deinit();
        mask.repl = true;
        mask.clipr = src.clipr;
        mask.fill(0x999999ff);
        try memimagedraw(dst, draw.Rect(-6, -2, 12, 4), src, draw.Pt(2, 0), if (mx != null) mask else null, draw.Pt(3, 0), op);
        try std.testing.expectEqual(expected, std.hash.Crc32.hash(dst.data));
    }
}

test "GREY1 and GREY2 mask tiles preserve ignored XRGB bits only at zero coverage" {
    const a = std.testing.allocator;
    const r = draw.Rect(0, 0, 1, 1);
    var dst = try Image.init(a, r, draw.XRGB32);
    defer dst.deinit();
    var src = try Image.init(a, r, draw.RGBA32);
    defer src.deinit();
    src.put(draw.ZP, 0x1fa279c0);
    const initial = 0x6c431af1;
    // C memimagedraw results for coverage 0, 85, 170 and 255.
    const over = [_]u32{ initial, 0x003d49dd, 0x003679c9, 0x0030a8b5 };
    const copy = [_]u32{ 0, 0x000a3628, 0x00156c51, 0x001fa279 };
    for ([_]u32{ draw.GREY1, draw.GREY2 }) |chan| {
        var mask = try Image.init(a, r, chan);
        defer mask.deinit();
        mask.repl = true;
        const levels: usize = if (chan == draw.GREY1) 2 else 4;
        for (0..levels) |value| {
            mask.put(draw.ZP, @intCast(value));
            const index = value * 3 / (levels - 1);
            for ([_]Op{ .SoverD, .S }, [_]u32{ over[index], copy[index] }) |op, expected| {
                dst.put(draw.ZP, initial);
                try memimagedraw(dst, r, src, draw.ZP, mask, draw.ZP, op);
                try std.testing.expectEqual(expected, dst.pixel(draw.ZP));
            }
        }
        mask.put(draw.ZP, 0);
        mask.repl = false;
        dst.put(draw.ZP, initial);
        try memimagedraw(dst, r, src, draw.ZP, mask, draw.ZP, .SoverD);
        try std.testing.expectEqual(@as(u32, 0x00431af1), dst.pixel(draw.ZP));
    }
}

test "clipped self-copy uses repeated masks" {
    var im = try Image.init(std.testing.allocator, draw.Rect(0, 0, 6, 1), draw.GREY8);
    defer im.deinit();
    @memcpy(im.data, "abcdef");
    var m = try Image.init(std.testing.allocator, draw.Rect(0, 0, 2, 1), draw.GREY1);
    defer m.deinit();
    m.repl = true;
    m.clipr = im.r;
    m.put(draw.ZP, 1);
    try memimagedraw(im, draw.Rect(1, 0, 7, 1), im, draw.ZP, m, draw.ZP, .SoverD);
    try std.testing.expectEqualStrings("aaccee", im.data);
}

// Plan 9 midpoint ellipse rasterization. Track the residual at half-pixel
// offsets, advancing x monotonically from the top row to the equator.
const EllipseEdge = struct {
    a: i32,
    x: i32 = 0,
    aa: i64,
    bb: i64,
    by: i64,
    residual: i64,
    c1: i64,
    c2: i64,
    fn init(a: i32, b: i32) EllipseEdge {
        const aa = @as(i64, a) * a;
        const bb = @as(i64, b) * b;
        return .{ .a = a, .aa = aa, .bb = bb, .by = aa * b, .residual = -aa * b, .c1 = -((aa >> 2) + (a & 1) + bb), .c2 = -((bb >> 2) + (b & 1)) };
    }
    fn advance(s: *EllipseEdge) void {
        s.x += 1;
        s.residual += 2 * s.bb * s.x;
    }
    fn step(s: *EllipseEdge) i32 {
        while (s.x < s.a) {
            if (s.residual + s.bb * s.x <= s.c1 or s.residual + s.by <= s.c2) {
                s.advance();
                continue;
            }
            s.by -= s.aa;
            s.residual -= 2 * s.by;
            const right = s.x;
            if (s.residual - s.by <= s.c2) s.advance();
            return right;
        }
        return s.x;
    }
};

/// Source point sp maps to center. A negative thickness fills the ellipse.
pub fn memellipse(dst: Image, center: P, axis_x: i32, axis_y: i32, t: i32, src: Image, sp: P, op: Op) !void {
    if (@max(@abs(axis_x), @abs(axis_y)) > 500000 or t > 500000) return error.InvalidEllipse;
    const a: i32 = @intCast(@abs(axis_x));
    const b: i32 = @intCast(@abs(axis_y));
    const pad = @max(t, 0);
    if (2 * @as(i64, pad) * @as(i64, @abs(a - b)) > @as(i64, @min(a, b)) * @min(a, b)) {
        const brush = Brush{ .dst = dst, .center = center, .src = src, .sp = sp, .op = op, .t = t };
        return brush.trace(a, b);
    }
    var outer = EllipseEdge.init(a + pad, b + pad);
    var inner = EllipseEdge.init(@max(0, a - pad), @max(0, b - pad));
    var y = b + pad;
    var left: i32 = 0;
    while (y >= 0) : (y -= 1) {
        const right = outer.step();
        const filled = t < 0 or y > b - pad;
        if (!filled and t > 0) {
            left = inner.step();
            if (y == b - pad) left = 0;
        }
        left = @min(left, right);
        // Draw both right spans before either left span. A source
        // sharing the destination can observe the earlier writes.
        for (0..if (filled) @as(usize, 1) else 2) |side| {
            const x = if (filled or side == 1) -right else left;
            const end = if (side == 1) -left else right;
            for ([_]i32{ y, -y }, 0..) |dy, i| {
                if (i == 1 and y == 0) break;
                const row = center.y + dy;
                if (row < dst.r.min.y or row >= dst.r.max.y) continue;
                try memimagedraw(dst, draw.Rect(center.x + x, row, center.x + end + 1, row + 1), src, draw.Pt(sp.x + x, sp.y + dy), null, draw.ZP, op);
            }
        }
        left = right + 1;
    }
}

// For narrow ellipses a pair of concentric ellipses does not approximate
// the stroke well. Sweep circular caps along straight runs of the edge.
const Brush = struct {
    dst: Image,
    center: P,
    src: Image,
    sp: P,
    op: Op,
    t: i32,
    fn box(p: Brush, x0: i32, y0: i32, x1: i32, y1: i32) !void {
        const r = draw.Rect(p.center.x + x0, p.center.y + y0, p.center.x + x1 + 1, p.center.y + y1 + 1);
        try memimagedraw(p.dst, r, p.src, draw.Pt(p.sp.x + x0, p.sp.y + y0), null, draw.ZP, p.op);
    }
    fn cap(p: Brush, x: i32, y: i32) !void {
        const delta = draw.Pt(x, y);
        try stamp(p.dst, draw.addpt(p.center, delta), p.t, p.src, draw.addpt(p.sp, delta), p.op, .brush);
    }
    fn run(p: Brush, x0: i32, y0: i32, x1: i32, y1: i32) !void {
        if (x1 > x0 + 1) try p.box(x0 + 1, y0 - p.t, x1 - 1, y1 + p.t) else if (y1 > y0 + 1) try p.box(x0 - p.t, y0 + 1, x1 + p.t, y1 - 1);
        try p.cap(x0, y0);
        if (x1 != x0 or y1 != y0) try p.cap(x1, y1);
    }
    fn trace(p: Brush, a: i32, b: i32) !void {
        var edge = EllipseEdge.init(a, b);
        var x = edge.step();
        var first: i32 = 0;
        var top = b;
        while (true) {
            var y = top;
            var next = x;
            while (next == x and y > 0) {
                y -= 1;
                next = edge.step();
            }
            if (next != x) y += 1;
            try p.run(-x, -top, -first, -y);
            try p.run(first, -top, x, -y);
            try p.run(-x, y, -first, top);
            try p.run(first, y, x, top);
            if (y <= 1) break;
            first = x + 1;
            x = next;
            top = y - 1;
        }
    }
};

// discend builds a white mask with S. A brushed ellipse instead
// draws white on a black GREY1 mask with the caller's operator.
// The whole square participates in composition: S clears its corners.
fn stamp(dst: Image, center: P, radius: i32, src: Image, sp: P, op: Op, kind: enum { disc, brush }) !void {
    const mask_op: Op = if (kind == .disc) .S else op;
    var bounds = draw.Rect(center.x -| radius, center.y -| radius, center.x +| (radius + 1), center.y +| (radius + 1));
    if (!draw.rectclip(&bounds, dst.r) or !draw.rectclip(&bounds, dst.clipr)) return;
    // For source-over the transparent corners leave dst unchanged.
    // Keep the allocation-free path for ordinary paint strokes.
    // For overlapping rows libmemdraw's boolean mask copy reads
    // and writes left-to-right, unlike an unmasked memmove.
    const copy_row = src.data.ptr == dst.data.ptr and src.stride == dst.stride and
        src.r.min.y == dst.r.min.y and sp.y == center.y and !src.repl and src.depth >= 8 and !alphaChannel(src.chan) and src.chan == dst.chan;
    // Alpha composition repacks even transparent corners, clearing
    // ignored fields and the palette or RGB fields skipped by writebyte.
    const repack = hasPadding(dst.chan) or (hasChannel(dst.chan, 5) and dst.chan != draw.CMAP8) or
        (hasChannel(dst.chan, 3) and greyScanlineChannel(dst.chan) != dst.chan);
    // readcmap advances by one byte (two with alpha). On wider
    // images even the masked-out samples determine the next index.
    const alpha = alphaChannel(src.chan);
    const padded_map = src.depth > @as(u8, if (alpha) 16 else 8) and hasChannel(scanlineChannel(src), 5);
    // chardraw cannot paint packed destinations. Removing the finite
    // brush would select a solid fill and change channel conversion.
    const packed_tile = dst.depth < 8 and src.repl and draw.Dx(src.r) == 1 and draw.Dy(src.r) == 1;
    const direct = dst.layer_target == null and op == .SoverD and !(alpha and repack) and !padded_map and
        !packed_tile and (!src.sharesStorage(dst) or copy_row);
    // Line discs start at (0,0), ellipse brushes at (-radius,-radius).
    // Preserve the original mask alignment after clipping the allocation.
    const origin = if (kind == .disc) wrappedSub(center, draw.Pt(radius, radius)) else center;
    var mask = if (direct) null else try Image.init(dst.a, draw.Rpt(wrappedSub(bounds.min, origin), wrappedSub(bounds.max, origin)), draw.GREY1);
    defer if (mask) |*m| m.deinit();
    if (encode(draw.GREY1, composite(0xffffffff, 0xff, 255, mask_op)) != 0) {
        var edge = EllipseEdge.init(radius, radius);
        var y = radius;
        while (y >= 0) : (y -= 1) {
            const w = edge.step();
            for ([_]i32{ y, -y }, 0..) |dy, i| {
                if (i == 1 and y == 0) break;
                const row = center.y +| dy;
                if (row < bounds.min.y or row >= bounds.max.y) continue;
                const left = @max(bounds.min.x, center.x -| w);
                const right = @min(bounds.max.x, center.x +| (w + 1));
                if (mask) |m| {
                    var x = left;
                    while (x < right) : (x += 1) m.put(wrappedSub(draw.Pt(x, row), origin), 1);
                } else if (copy_row) {
                    var x = left;
                    while (x < right) : (x += 1) {
                        const from = draw.Pt(sp.x + (x - center.x), row);
                        if (draw.ptinrect(from, src.clipr) and draw.ptinrect(from, src.r))
                            dst.put(draw.Pt(x, row), src.pixel(from));
                    }
                } else {
                    try memimagedraw(dst, draw.Rect(left, row, right, row + 1), src, draw.Pt(sp.x + (left - center.x), sp.y + dy), null, draw.ZP, op);
                }
            }
        }
    }
    if (mask) |m| try memimagedraw(dst, bounds, src, wrappedAdd(sp, wrappedSub(bounds.min, center)), m, m.r.min, op);
}

const ScanMode = enum { normal, arrow, vertical };
const Crossing = struct {
    low: i32,
    high: i32,
    x0: i32,
    num: i32,
    direction: i32,

    // Initialized when the edge first enters the active list.
    raw: i64 = undefined,
    remainder: i64 = undefined,
    denominator: i64 = undefined,
    step: i64 = undefined,
    step_rem: i64 = undefined,
    x: i32 = undefined,

    fn activate(e: *Crossing, first_row: i32, scan: i64, comptime shift: u5) void {
        const unit = 1 << shift;
        const half = unit >> 1;
        const den = @as(i64, e.high) - e.low;
        const num: i64 = e.num;
        const start = @max(first_row, (@as(i64, e.low) + half) >> shift);
        // The initial quotient truncates towards zero. Subsequent
        // rows carry a positive remainder, including any skipped rows.
        const initial = start * unit + half - e.low;
        const bias: i64 = @intFromBool(num < 0 and @rem(initial * num, den) != 0);
        const product = (scan - e.low) * num;
        e.raw = bias + e.x0 + @divFloor(product, den);
        e.remainder = @mod(product, den);
        e.denominator = den;
        e.step = @divFloor(num * unit, den);
        e.step_rem = @mod(num * unit, den);
        e.x = @intCast((e.raw + half) >> shift);
    }

    // The order of ties matters for the complementary winding mask.
    // Use the host's qsort where C uses it, with stable sorting when
    // building without libc or updating fewer than 20 active edges.
    extern "c" fn qsort(base: *anyopaque, count: usize, width: usize, cmp: *const fn (*const anyopaque, *const anyopaque) callconv(.c) c_int) void;
    fn sort(edges: []Crossing, comptime field: []const u8, native: bool) void {
        const Order = struct {
            fn less(_: void, l: Crossing, r: Crossing) bool {
                return @field(l, field) < @field(r, field);
            }
            fn compare(a: *const anyopaque, b: *const anyopaque) callconv(.c) c_int {
                const l: *const Crossing = @ptrCast(@alignCast(a));
                const r: *const Crossing = @ptrCast(@alignCast(b));
                return if (less({}, l.*, r.*)) -1 else if (less({}, r.*, l.*)) 1 else 0;
            }
        };
        if (@import("builtin").link_libc and native) {
            qsort(edges.ptr, edges.len, @sizeOf(Crossing), Order.compare);
        } else std.mem.sort(Crossing, edges, {}, Order.less);
    }
};

/// Intersect each scanline at pixel centers, with half-open vertical edges.
/// A winding mask of 1 chooses odd-even, -1 chooses nonzero winding.
pub fn memfillpoly(dst: Image, points: []const P, wind: i32, src: Image, sp: P, op: Op) !void {
    if (points.len < 3) return;
    return fillScaled(dst, points, wind, src, wrappedSub(sp, points[0]), op, 1, .normal);
}

fn fillScaled(dst: Image, points: []const P, wind: i32, source: Image, offset: P, op: Op, comptime shift: u5, comptime mode: ScanMode) !void {
    const unit = 1 << shift;
    const half = unit >> 1;
    const factor: i32 = if (shift == 1) 2 else 1;
    if (points.len < 3) return;
    const crossings = try dst.a.alloc(Crossing, points.len);
    defer dst.a.free(crossings);
    // fillline and fillpoint pass the same origin for src and memopaque.
    // Its finite clip rectangle applies before the source tile repeats.
    var src = source;
    if (!draw.rectclip(&src.clipr, opaque_clip)) return;
    var clip = dst.r;
    if (!draw.rectclip(&clip, dst.clipr)) return;
    if (mode == .vertical) {
        std.mem.swap(i32, &clip.min.x, &clip.min.y);
        std.mem.swap(i32, &clip.max.x, &clip.max.y);
    }
    // The C edge remainder starts at the logical clip boundary,
    // even when only a smaller rectangle has backing storage.
    const first_row = if (mode == .vertical) dst.clipr.min.x else dst.clipr.min.y;
    // Complementary spans can terminate the whole fill on an
    // unmatched crossing, even on rows above the backing storage.
    const complementary = wind == -2;
    if (complementary) {
        clip.min.y = first_row;
        clip.max.x = dst.clipr.max.x;
    }
    var total: usize = 0;
    var prev = points[points.len - 1];
    for (points) |p| {
        defer prev = p;
        const y0 = prev.y *% factor;
        const y1 = p.y *% factor;
        if (y0 == y1) continue;
        // C sorts the endpoints before subtracting their 32-bit
        // coordinates. Only the intersection arithmetic is wider.
        const x0 = (if (y0 < y1) prev.x else p.x) *% factor;
        const x1 = (if (y0 < y1) p.x else prev.x) *% factor;
        crossings[total] = .{
            .low = @min(y0, y1),
            .high = @max(y0, y1),
            .x0 = x0,
            .num = x1 -% x0,
            .direction = if (y0 < y1) 1 else -1,
        };
        total += 1;
    }
    if (total == 0) return;
    Crossing.sort(crossings[0..total], "low", complementary);
    var y: i32 = @intCast(@max((@as(i64, crossings[0].low) + half) >> shift, clip.min.y));
    var next_edge: usize = 0;
    var n: usize = 0;
    while (y < clip.max.y) : (y += 1) {
        const scan = @as(i64, y) * unit + half;
        // Keep surviving edges in their previous scanline order, then
        // append newly active edges. Equal crossings retain this order.
        const active = crossings[0..n];
        n = 0;
        for (active) |edge| {
            if (edge.high < scan) continue;
            var e = edge;
            e.raw += e.step;
            e.remainder += e.step_rem;
            if (e.remainder >= e.denominator) {
                e.raw += 1;
                e.remainder -= e.denominator;
            }
            e.x = @intCast((e.raw + half) >> shift);
            crossings[n] = e;
            n += 1;
        }
        while (next_edge < total and crossings[next_edge].low < scan) : (next_edge += 1) {
            var e = crossings[next_edge];
            if (e.high < scan) continue;
            e.activate(first_row, scan, shift);
            crossings[n] = e;
            n += 1;
        }
        if (n == 0) {
            if (next_edge == total) break;
            y = @intCast(((@as(i64, crossings[next_edge].low) + half) >> shift) - 1);
            continue;
        }
        // Already sorted ties must keep their order across rows.
        for (crossings[1..n], 0..) |edge, j| {
            if (edge.raw >= crossings[j].raw) continue;
            Crossing.sort(crossings[0..n], "raw", complementary and n >= 20);
            break;
        }
        // xscan starts each span with one crossing and always takes
        // a second before testing the winding mask, even for wind=0.
        var i: usize = 0;
        while (i < n) {
            const first = crossings[i];
            if (first.x >= clip.max.x) break;
            i += 1;
            var count = first.direction;
            const c = while (i < n) {
                const next = crossings[i];
                i += 1;
                count += next.direction;
                if (count & wind == 0) break next;
            } else return; // No closing crossing for this mask.
            if (c.x <= clip.min.x) continue;
            const start = @max(clip.min.x, first.x);
            const stop = @min(clip.max.x, c.x);
            if (mode != .vertical and start < stop) {
                try memimagedraw(dst, draw.Rect(start, y, stop, y + 1), src, draw.Pt(start +% offset.x, y +% offset.y), null, draw.ZP, op);
            } else if (mode != .normal and start == stop) {
                // Preserve arrow tips narrower than a pixel on either axis.
                const bump: i64 = @intFromBool(@as(i128, first.remainder) * c.denominator + @as(i128, c.remainder) * first.denominator > @as(i128, first.denominator) * c.denominator);
                const mid: i32 = @intCast((first.raw + c.raw + bump) >> (shift + 1));
                const at = if (mode == .vertical) draw.Pt(y, mid) else draw.Pt(mid, y);
                try memimagedraw(dst, draw.Rpt(at, draw.addpt(at, draw.Pt(1, 1))), src, wrappedAdd(at, offset), null, draw.ZP, op);
            }
        }
    }
}

fn ray(angle: i32, radius: i32) P {
    const theta = std.math.degreesToRadians(@as(f64, @floatFromInt(angle)));
    const x: i32 = @intFromFloat(@round(1024 * @cos(theta)));
    const y: i32 = @intFromFloat(@round(1024 * @sin(theta)));
    return draw.Pt(x * radius, y * radius);
}

pub fn memarc(dst: Image, center: P, axis_x: i32, axis_y: i32, t: i32, src: Image, sp: P, alpha: i32, sweep: i32, op: Op) !void {
    if (@abs(sweep) >= 360) return memellipse(dst, center, axis_x, axis_y, t, src, sp, op);
    if (@max(@abs(axis_x), @abs(axis_y)) > 500000 or t > 500000) return error.InvalidEllipse;
    const a: i32 = @intCast(@abs(axis_x));
    const b: i32 = @intCast(@abs(axis_y));
    const pad = @max(t, 0);
    // Keep the wedge centered at the origin, as in arc.c. Its rays can
    // extend thousands of pixels past the edge of the actual image.
    const full = draw.Rect(-a - pad, -b - pad, a + pad + 1, b + pad + 1);
    var bounds = full;
    if (!clipTranslated(&bounds, dst.r, center) or !clipTranslated(&bounds, dst.clipr, center)) return;
    const start = @mod(-@mod(alpha, 360) - @max(sweep, 0), 360);
    const finish = start + @as(i32, @intCast(@abs(sweep)));
    const radius = @divTrunc(@max(a, b) + pad + 1024, 1024);
    const m = radius * 1024;
    const corners = [_]P{ draw.Pt(m, m), draw.Pt(-m, m), draw.Pt(-m, -m), draw.Pt(m, -m) };
    var points: [8]P = undefined;
    points[0] = draw.ZP;
    points[1] = ray(start, radius);
    var n: usize = 2;
    var q = @divTrunc(start, 90);
    while (q <= @divTrunc(finish, 90)) : (q += 1) {
        points[n] = corners[@intCast(q & 3)];
        n += 1;
    }
    points[n] = ray(finish, radius);
    var white = try Image.init(dst.a, draw.Rect(0, 0, 1, 1), draw.GREY1);
    defer white.deinit();
    white.repl = true;
    white.clipr = bounds;
    white.fill(0xffffffff);
    var wedge = try Image.init(dst.a, bounds, draw.GREY1);
    defer wedge.deinit();
    // Rasterize as if the full wedge existed, allocating only the
    // visible region. Clipping earlier changes edge rounding.
    wedge.clipr = full;
    try memfillpoly(wedge, points[0 .. n + 1], -1, white, draw.ZP, .S);
    var mask = try Image.init(dst.a, bounds, draw.GREY1);
    defer mask.deinit();
    // arc.c finishes the ellipse before intersecting it with the
    // wedge. Using the wedge as a brush source can select the aligned
    // GREY1 copy path, leaving pixels behind at overlapping cap corners.
    try memellipse(mask, draw.ZP, a, b, t, white, draw.ZP, .S);
    for (mask.data, wedge.data) |*byte, bits| byte.* &= bits;
    try memimagedraw(dst, draw.rectaddpt(bounds, center), src, wrappedAdd(sp, bounds.min), mask, bounds.min, op);
}

// libdraw interpolates between slopes spaced at hundredths. Use the same
// integer interpolation so line edges land on the same side of pixel centers.
fn slope(i: i32) P {
    const t = @as(f64, @floatFromInt(i)) / 100;
    const c = 1024 / @sqrt(1 + t * t);
    return draw.Pt(@intFromFloat(@round(c)), @intFromFloat(@round(t * c)));
}
pub fn icossin2(x: i32, y: i32) P {
    if (x == 0) return draw.Pt(0, if (y < 0) -1024 else 1024);
    const ax = @abs(x);
    const ay = @abs(y);
    const k: i32 = @intCast((1000 * @as(u64, @min(ax, ay))) / @max(ax, ay));
    const lo = slope(@divTrunc(k, 10));
    const hi = slope(@divTrunc(k, 10) + 1);
    var v = draw.addpt(lo, draw.divpt(draw.mulpt(draw.subpt(hi, lo), @rem(k, 10)), 10));
    if (ay > ax) std.mem.swap(i32, &v.x, &v.y);
    if (x < 0) v.x = -v.x;
    if (y < 0) v.y = -v.y;
    return v;
}

// Line vertices and source anchors are signed 22.10 fixed-point
// Points. Plan 9 stores them in 32 bits, even on 64-bit hosts.
fn wrappedAdd(a: P, b: P) P {
    return draw.Pt(a.x +% b.x, a.y +% b.y);
}
fn wrappedSub(a: P, b: P) P {
    return draw.Pt(a.x -% b.x, a.y -% b.y);
}
fn fixed(p: P) P {
    return draw.Pt(p.x << 10, p.y << 10);
}
fn pixels(p: P) P {
    return draw.Pt(p.x >> 10, p.y >> 10);
}

fn lineEnd(dst: Image, p: P, v: P, style: u32, radius: i32, src: Image, d: P, anchor: ?P, op: Op) ![2]P {
    const tip = wrappedAdd(wrappedAdd(fixed(p), draw.Pt(512, 512)), draw.divpt(v, 2));
    const normal = draw.Pt(v.y, -v.x);
    const half = draw.divpt(draw.mulpt(normal, 2 * radius + 1), 2);
    if (style & 31 == 1) try stamp(dst, p, radius, src, wrappedAdd(p, d), op, .disc);
    if (style & 31 != 2) return .{ wrappedAdd(tip, half), wrappedSub(tip, half) };
    const shaft = wrappedSub(tip, draw.mulpt(v, if (style == 2) 8 else @intCast((style >> 5) & 511)));
    const back = wrappedSub(tip, draw.mulpt(v, if (style == 2) 10 else @intCast((style >> 14) & 511)));
    const wing = wrappedAdd(half, draw.mulpt(normal, if (style == 2) 3 else @intCast(style >> 23)));
    const head = [_]P{ wrappedAdd(shaft, half), wrappedAdd(back, wing), tip, wrappedSub(back, wing), wrappedSub(shaft, half) };
    // Both arrow fills in line.c pass pts[0] as the source anchor.
    // The far arrow subtracts its own first vertex before shifting.
    const origin = wrappedAdd(anchor orelse head[0], fixed(d));
    const offset = pixels(wrappedSub(origin, head[0]));
    try fillScaled(dst, &head, -1, src, offset, op, 10, .arrow);
    var rotated = head;
    for (&rotated) |*point| std.mem.swap(i32, &point.x, &point.y);
    try fillScaled(dst, &rotated, -1, src, offset, op, 10, .vertical);
    return .{ head[0], head[4] };
}
// A replicated image can have an effectively unbounded clip rectangle.
fn clipTranslated(clip: *R, r: R, d: P) bool {
    return draw.rectclip(clip, draw.Rect(r.min.x -| d.x, r.min.y -| d.y, r.max.x -| d.x, r.max.y -| d.y));
}

pub fn memline(destination: Image, p0: P, p1: P, end0: u32, end1: u32, radius: i32, source: Image, sp: P, op: Op) !void {
    var src = source;
    if (radius < 0) return;
    if (radius > 500000) return error.InvalidLine;
    // Clip in the original source coordinate system before sorting
    // the endpoints, including for the axis-aligned rectangle path.
    const d = wrappedSub(sp, p0);
    var dst = destination;
    if (!draw.rectclip(&dst.clipr, dst.r) or !clipTranslated(&dst.clipr, src.clipr, d)) return;
    if (!src.repl and !clipTranslated(&dst.clipr, src.r, d)) return;
    // In a self-draw the temporary destination clip also applies to
    // source reads until the complete line has been drawn. Distinct
    // views sharing the same Memdata retain their own source clips.
    if (src.data.ptr == dst.data.ptr and src.stride == dst.stride and src.chan == dst.chan and src.repl == dst.repl and
        std.meta.eql(src.r, dst.r) and std.meta.eql(source.clipr, destination.clipr)) src.clipr = dst.clipr;
    const delta = wrappedSub(p1, p0);
    const reverse = if (@abs(delta.x) > @abs(delta.y)) p0.x > p1.x else p0.y > p1.y;
    const a = if (reverse) p1 else p0;
    const b = if (reverse) p0 else p1;
    if ((a.x == b.x or a.y == b.y) and end0 & 31 == 0 and end1 & 31 == 0) {
        var r = draw.Rpt(a, b);
        if (a.x == b.x) {
            r.min.x -|= radius;
            r.max.x +|= radius + 1;
        } else {
            r.min.y -|= radius;
            r.max.y +|= radius + 1;
        }
        // line.c passes the original sp for both src and memopaque.
        return memimagedraw(dst, r, src, sp, null, sp, op);
    }
    const v = icossin2(b.x -% a.x, b.y -% a.y);
    const start = try lineEnd(dst, a, draw.mulpt(v, -1), if (reverse) end1 else end0, radius, src, d, null, op);
    const finish = try lineEnd(dst, b, v, if (reverse) end0 else end1, radius, src, d, start[0], op);
    try fillScaled(dst, &(start ++ finish), -1, src, pixels(fixed(d)), op, 10, .normal);
}

pub fn memlineendsize(end: u32) i32 {
    // line.c tests six low bits for bounds, five when painting.
    if (end & 0x3f != 2) return 0;
    return if (end == 2) 3 else @intCast(end >> 23);
}

/// Conservative half-open bounds used by libmemdraw for line damage.
pub fn memlinebbox(p0: P, p1: P, end0: u32, end1: u32, radius: i32) R {
    const extra = @max(memlineendsize(end0), memlineendsize(end1));
    const pad = radius +| extra;
    const r = draw.canonrect(draw.Rpt(p0, p1));
    const bounds = draw.canonrect(draw.Rect(r.min.x -| pad, r.min.y -| pad, r.max.x +| pad, r.max.y +| pad));
    // C addbbox includes both corners and starts with these extrema.
    const limit = 10000000;
    return draw.Rect(@min(limit, bounds.min.x), @min(limit, bounds.min.y), @max(-limit, bounds.max.x +| 1), @max(-limit, bounds.max.y +| 1));
}

pub fn mempoly(dst: Image, points: []const P, end0: u32, end1: u32, radius: i32, src: Image, sp: P, op: Op) !void {
    if (points.len < 2) return;
    const d = wrappedSub(sp, points[0]);
    for (points[1..], 1..) |p, i| try memline(dst, points[i - 1], p, if (i == 1) end0 else 1, if (i == points.len - 1) end1 else 1, radius, src, wrappedAdd(d, points[i - 1]), op);
}

test "paint strokes match libmemdraw scanlines" {
    var im = try Image.init(std.testing.allocator, draw.Rect(0, 0, 13, 13), draw.GREY1);
    defer im.deinit();
    var ink = try Image.init(std.testing.allocator, draw.Rect(0, 0, 1, 1), draw.RGB24);
    defer ink.deinit();
    ink.put(draw.ZP, 0xffffff);
    ink.repl = true;
    ink.clipr = draw.Rect(-64, -64, 64, 64);

    // Each word is one row, leftmost pixel in the high bit.
    const Stroke = struct { from: P, to: P, radius: i32, rows: [13]u16 };
    const strokes = [_]Stroke{
        .{ .from = draw.Pt(2, 3), .to = draw.Pt(10, 8), .radius = 2, .rows = .{ 0x0000, 0x7000, 0xfc00, 0xfe00, 0xff80, 0x7fc0, 0x1ff0, 0x0ff8, 0x03f8, 0x01f8, 0x0070, 0x0000, 0x0000 } },
        .{ .from = draw.Pt(14, -3), .to = draw.Pt(-1, 12), .radius = 1, .rows = .{ 0x0078, 0x00f8, 0x01f0, 0x03e0, 0x07c0, 0x0f80, 0x1f00, 0x3e00, 0x7c00, 0xf800, 0xf000, 0xe000, 0xc000 } },
        .{ .from = draw.Pt(1, 11), .to = draw.Pt(9, 1), .radius = 0, .rows = .{ 0x0000, 0x0040, 0x0080, 0x0180, 0x0300, 0x0200, 0x0400, 0x0800, 0x1800, 0x3000, 0x2000, 0x4000, 0x0000 } },
        .{ .from = draw.Pt(6, 6), .to = draw.Pt(6, 6), .radius = 4, .rows = .{ 0x0000, 0x0000, 0x0700, 0x1fc0, 0x3fe0, 0x3fe0, 0x3fe0, 0x3fe0, 0x3fe0, 0x1fc0, 0x0700, 0x0000, 0x0000 } },
    };
    for (strokes) |stroke| {
        @memset(im.data, 0);
        if (!draw.eqpt(stroke.from, stroke.to)) try memline(im, stroke.from, stroke.to, 1, 1, stroke.radius, ink, draw.ZP, .SoverD);
        try memellipse(im, stroke.to, stroke.radius, stroke.radius, -1, ink, draw.ZP, .SoverD);
        for (stroke.rows, 0..) |row, y| try std.testing.expectEqual(row, std.mem.readInt(u16, im.data[2 * y ..][0..2], .big));
    }
}

test "negative file rows retain libdraw stride without padding the pixel buffer" {
    const t = std.testing;
    const r = draw.Rect(-5, 0, -1, 2);
    try t.expectEqual(5, draw.bytesperline(r, 8));
    try t.expectEqual(2, draw.wordsperline(r, 8));
    var raw = Io.Reader.fixed("         k8          -5           0          -1           2 " ++ "ABCDxEFGHy");
    var im = try readmemimage(t.allocator, &raw);
    defer im.deinit();
    try t.expectEqualStrings("ABCDEFGH", im.data);
    try t.expectEqualStrings("xy", im.padding);
    var compressed = Io.Writer.Allocating.init(t.allocator);
    defer compressed.deinit();
    try writememimage(im, &compressed.writer);
    var input = Io.Reader.fixed(compressed.written());
    var decoded = try readmemimage(t.allocator, &input);
    defer decoded.deinit();
    try t.expectEqualStrings(im.data, decoded.data);
    try t.expectEqualStrings("xy", decoded.padding);
}

test "opaque RGBA line caps preserve ignored XRGB bytes outside the disc" {
    const a = std.testing.allocator;
    var dst = try Image.init(a, draw.Rect(-4, -5, 36, 27), draw.XRGB32);
    defer dst.deinit();
    dst.clipr = draw.Rect(0, 0, 32, 22);
    // C memline draws a round start and an arrow end. Only a single
    // opaque pixel selects chardraw for the round cap.
    const cases = [_]struct { i32, u32, u32 }{
        .{ 1, 255, 0xb998175e },
        .{ 1, 128, 0x911086c0 },
        .{ 2, 255, 0xcc346166 },
        .{ 2, 128, 0x911086c0 },
    };
    for (cases) |case| {
        const width, const alpha, const expected = case;
        var src = try Image.init(a, draw.Rect(0, 0, width, 1), draw.RGBA32);
        defer src.deinit();
        src.repl = true;
        src.clipr = draw.Rect(-2000, -2000, 2000, 2000);
        src.fill(0x63534500 | alpha);
        for (dst.data, 0..) |*byte, i| byte.* = @truncate(i * 51 + 127);
        try memline(dst, draw.Pt(6, 7), draw.Pt(25, 16), 1, 2, 3, src, draw.Pt(2, 3), .SoverD);
        try std.testing.expectEqual(expected, std.hash.Crc32.hash(dst.data));
    }
}

// CRCs cover every GREY8 byte (including the untouched border) after
// memimageline and memellipse in the pinned Plan 9 libmemdraw.
test "patterned line anchors, source clipping and masked disc ends" {
    var dst = try Image.init(std.testing.allocator, draw.Rect(-2, -3, 34, 27), draw.GREY8);
    defer dst.deinit();
    dst.clipr = draw.Rect(0, 0, 32, 25);
    var src = try Image.init(std.testing.allocator, draw.Rect(-1, -1, 6, 4), draw.GREY8);
    defer src.deinit();
    for (src.data, 1..) |*pixel, i| pixel.* = @intCast(i);
    const Mode = enum { tiled, clipped, finite };
    const cases = [_]struct { P, P, u32, u32, Mode, Op, u32 }{
        .{ draw.Pt(4, 3), draw.Pt(25, 20), 0, 2, .tiled, .SoverD, 0x62d2dadc },
        .{ draw.Pt(20, 4), draw.Pt(6, 20), 2, 2, .tiled, .SoverD, 0x637c2320 },
        .{ draw.Pt(30, 12), draw.Pt(18, 12), 0, 0, .clipped, .SoverD, 0x058f88ff },
        .{ draw.Pt(12, 18), draw.Pt(12, 10), 0, 0, .clipped, .SoverD, 0x57ace344 },
        .{ draw.Pt(3, 11), draw.Pt(28, 11), 0, 0, .finite, .SoverD, 0xb501524d },
        .{ draw.Pt(4, 3), draw.Pt(25, 20), 1, 1, .tiled, .S, 0xc0a97eaa },
        .{ draw.Pt(20, 4), draw.Pt(6, 20), 2, 1, .clipped, .SoverD, 0xdfe528c2 },
    };
    for (cases) |case| {
        const from, const to, const end0, const end1, const mode, const op, const expected = case;
        @memset(dst.data, 123);
        src.repl = mode != .finite;
        src.clipr = if (mode == .clipped) draw.Rect(-6, -4, 13, 10) else draw.Rect(-200, -200, 200, 200);
        try memline(dst, from, to, end0, end1, 2, src, draw.Pt(1, 2), op);
        try std.testing.expectEqual(expected, std.hash.Crc32.hash(dst.data));
    }
}

test "brushed and filled ellipses sample a patterned source" {
    var dst = try Image.init(std.testing.allocator, draw.Rect(-2, -3, 34, 27), draw.GREY8);
    defer dst.deinit();
    dst.clipr = draw.Rect(0, 0, 32, 25);
    var src = try Image.init(std.testing.allocator, draw.Rect(-1, -1, 6, 4), draw.GREY8);
    defer src.deinit();
    for (src.data, 1..) |*pixel, i| pixel.* = @intCast(i);
    const cases = [_]struct { i32, i32, i32, Op, u32 }{
        .{ 11, 4, 2, .S, 0xb0238d12 },
        .{ -11, 4, 2, .SoverD, 0xb75883c8 },
        .{ 2, -8, 4, .SxorD, 0xb8f897a9 },
        .{ 11, 8, -1, .SoverD, 0xb44d609f },
    };
    for (cases) |case| {
        const a, const b, const thickness, const op, const expected = case;
        @memset(dst.data, 123);
        src.repl = thickness >= 0;
        src.clipr = if (op == .SxorD) draw.Rect(-6, -4, 13, 10) else draw.Rect(-200, -200, 200, 200);
        try memellipse(dst, draw.Pt(16, 12), a, b, thickness, src, draw.Pt(1, 2), op);
        try std.testing.expectEqual(expected, std.hash.Crc32.hash(dst.data));
    }
}

test "masked self-draws observe temporary clipping and row copy order" {
    var dst = try Image.init(std.testing.allocator, draw.Rect(-2, -3, 34, 27), draw.GREY8);
    defer dst.deinit();
    dst.clipr = draw.Rect(0, 0, 32, 25);
    for (dst.data, 0..) |*pixel, i| pixel.* = @intCast(i % 251);
    try memline(dst, draw.Pt(6, 1), draw.Pt(21, 24), 2, 2, 4, dst, draw.Pt(16, 12), .SoverD);
    try std.testing.expectEqual(0x35c923e6, std.hash.Crc32.hash(dst.data));
    for (dst.data, 0..) |*pixel, i| pixel.* = @intCast(i % 251);
    try memline(dst, draw.Pt(11, 10), draw.Pt(5, 3), 1, 1, 3, dst, draw.Pt(9, 10), .SoverD);
    try std.testing.expectEqual(0x5cc403b1, std.hash.Crc32.hash(dst.data));
    for (dst.data, 0..) |*pixel, i| pixel.* = @intCast(i % 251);
    try memellipse(dst, draw.Pt(17, 10), 13, 3, 4, dst, draw.Pt(16, 10), .SoverD);
    try std.testing.expectEqual(0x809a0504, std.hash.Crc32.hash(dst.data));
}

test "premultiplied RGBA tiles on arrow shafts and brushed ellipses" {
    var dst = try Image.init(std.testing.allocator, draw.Rect(-2, -3, 34, 27), draw.RGBA32);
    defer dst.deinit();
    dst.clipr = draw.Rect(0, 0, 32, 25);
    var src = try Image.init(std.testing.allocator, draw.Rect(-1, -1, 6, 4), draw.RGBA32);
    defer src.deinit();
    src.repl = true;
    src.clipr = draw.Rect(-200, -200, 200, 200);
    for (0..35) |i| {
        const n: u8 = @intCast(i + 1);
        @memcpy(src.data[i * 4 ..][0..4], &[4]u8{ n * 6, n * 2, n * 3, n });
    }
    @memset(dst.data, 123);
    try memline(dst, draw.Pt(4, 3), draw.Pt(25, 20), 1, 2, 3, src, draw.Pt(1, 2), .SoverD);
    try std.testing.expectEqual(0x2de91ca5, std.hash.Crc32.hash(dst.data));
    @memset(dst.data, 123);
    try memellipse(dst, draw.Pt(16, 12), 11, 4, 2, src, draw.Pt(1, 2), .SoverD);
    try std.testing.expectEqual(0x8f2fec9f, std.hash.Crc32.hash(dst.data));
    @memset(dst.data, 123);
    try memellipse(dst, draw.Pt(16, 12), 11, 4, 2, src, draw.Pt(1, 2), .S);
    try std.testing.expectEqual(0xc5f7d455, std.hash.Crc32.hash(dst.data));
}

// Fixtures generated with the pinned C libraries. Drop row padding and
// compare all packed bytes, including ignored bits in xRGB and xBGR.
fn channelFixture(channel: u32, repeated: bool) !Image {
    var src = try Image.init(std.testing.allocator, draw.Rect(0, 0, 8, 5), channel);
    src.repl = repeated;
    src.clipr = draw.Rect(-50000000, -50000000, 50000000, 50000000);
    for (src.data, 0..) |*byte, i| {
        byte.* = @intCast(1 + (i * 37) % 123);
        if ((channel == draw.RGBA32 and i % 4 == 0) or (channel == draw.ARGB32 and i % 4 == 3)) byte.* += 128;
    }
    return src;
}

test "translated arrows and ellipse brushes across packed channels" {
    const channels = [_]u32{ draw.GREY1, draw.GREY2, draw.GREY4, draw.GREY8, draw.CMAP8, draw.RGB15, draw.RGB16, draw.RGB24, draw.BGR24, draw.RGBA32, draw.ARGB32, draw.XRGB32, draw.XBGR32 };
    const lines = [_]u32{ 0xe5738e89, 0xb584b5d6, 0xaa24831a, 0x1b3e6938, 0x7c5b6c0a, 0x2bb38b2a, 0xa3387a83, 0x7abe8674, 0xb093ab99, 0xb67d5b69, 0x69c0f8eb, 0x116da25d, 0x4110874c };
    const ellipses = [_]u32{ 0xd78da2ab, 0x99d8250f, 0xbdfbec92, 0x0840949b, 0x9ea78b42, 0xef9cdae7, 0x26cf54dc, 0x45dae95d, 0xed76709a, 0x1cd19f86, 0x806f94ef, 0x0ef332a2, 0x885f15f1 };
    for (channels, 0..) |channel, i| {
        var src = try channelFixture(channel, true);
        defer src.deinit();
        for ([_]i32{ 1200000, -1800000 }) |q| {
            var dst = try Image.init(std.testing.allocator, draw.Rect(q, q, q + 40, q + 24), channels[(i + 2) % channels.len]);
            defer dst.deinit();
            dst.clipr = draw.Rect(q + 1, q + 2, q + 37, q + 23);
            @memset(dst.data, 123);
            if (q > 0) {
                try memline(dst, draw.Pt(q + 4, q + 3), draw.Pt(q + 30, q + 19), 1, 2, 2, src, draw.Pt(1, 2), .SoverD);
            } else {
                try memellipse(dst, draw.Pt(q + 16, q + 12), 11, 4, 2, src, draw.Pt(1, 2), .SoverD);
            }
            try std.testing.expectEqual(if (q > 0) lines[i] else ellipses[i], std.hash.Crc32.hash(dst.data));
        }
    }
}

test "fixed-point line vertices retain the C coordinate width" {
    var src = try channelFixture(draw.GREY8, true);
    defer src.deinit();
    const q = 2110000;
    var dst = try Image.init(std.testing.allocator, draw.Rect(q, q, q + 40, q + 24), draw.GREY8);
    defer dst.deinit();
    dst.clipr = draw.Rect(q + 1, q + 2, q + 37, q + 23);
    @memset(dst.data, 123);
    try memline(dst, draw.Pt(q + 4, q + 3), draw.Pt(q + 30, q + 19), 1, 2, 2, src, draw.Pt(1, 2), .SoverD);
    try std.testing.expectEqual(0xb5399b24, std.hash.Crc32.hash(dst.data));
}

test "mask coverage follows conversion to grey and boolean copies retain ignored bits" {
    const cases = [_]struct { u32, u32, u32, bool, Op, u32 }{
        .{ draw.CMAP8, draw.GREY8, draw.GREY8, false, .SoverD, 0xdcd59a00 },
        .{ draw.RGB15, draw.GREY4, draw.RGBA32, true, .S, 0x9f79c205 },
        .{ draw.RGBA32, draw.GREY8, draw.GREY8, true, .SoverD, 0xc5716df4 },
        .{ draw.XRGB32, draw.XRGB32, draw.GREY1, false, .SoverD, 0x30c2ae9d },
    };
    for (cases) |case| {
        const sc, const dc, const mc, const repeated, const op, const expected = case;
        var dst = try Image.init(std.testing.allocator, draw.Rect(0, 0, 40, 24), dc);
        defer dst.deinit();
        @memset(dst.data, 123);
        var src = try channelFixture(sc, repeated);
        defer src.deinit();
        var mask = try channelFixture(mc, true);
        defer mask.deinit();
        for (mask.data, 0..) |*byte, i| byte.* = @truncate(i / mask.stride * 61 + i % mask.stride * 41 + 131);
        try memimagedraw(dst, draw.Rect(4, 3, 30, 19), src, draw.Pt(1, 2), mask, draw.Pt(2, 3), op);
        try std.testing.expectEqual(expected, std.hash.Crc32.hash(dst.data));
    }
}

test "clipped arcs preserve the full wedge's first scanline" {
    var src = try Image.init(std.testing.allocator, draw.Rect(0, 0, 8, 5), draw.GREY8);
    defer src.deinit();
    for (src.data, 1..) |*byte, i| byte.* = @intCast(i);
    src.repl = true;
    src.clipr = draw.Rect(-2000, -2000, 2000, 2000);
    // A clipped left edge and a ray through the top clip boundary.
    // Positive and negative sweeps partition the same boundary pixels.
    for ([_]i32{ 0, -32, 1200000, std.math.maxInt(i32) - 40 }) |q| {
        var dst = try Image.init(std.testing.allocator, draw.Rect(q, q, q + 40, q + 32), draw.GREY8);
        defer dst.deinit();
        dst.clipr = draw.Rect(q + 1, q + 2, q + 37, q + 29);
        for ([_]i32{ 40, -320 }, [_]u32{ 0x4998e8ec, 0x1ab05eda }) |sweep, expected| {
            @memset(dst.data, 123);
            try memarc(dst, draw.Pt(q - 1, q + 7), 3, 21, 3, src, draw.Pt(2, 5), 0, sweep, .SoverD);
            try std.testing.expectEqual(@as(u32, if (sweep > 0) 8 else 123), dst.pixel(draw.Pt(q + 4, q + 2)));
            try std.testing.expectEqual(expected, std.hash.Crc32.hash(dst.data));
        }
    }
}

test "brushed arc caps finish before the wedge clips the ellipse" {
    const a = std.testing.allocator;
    var dst = try Image.init(a, draw.Rect(-24, -24, 24, 24), draw.GREY8);
    defer dst.deinit();
    var src = try Image.init(a, draw.Rect(0, 0, 1, 1), draw.GREY1);
    defer src.deinit();
    src.repl = true;
    src.clipr = dst.r;
    src.fill(0xffffffff);
    // CRCs from C memarc, including horizontal and vertical degeneracies.
    const cases = [_]struct { i32, i32, i32, i32, i32, u32 }{
        .{ 7, 3, 3, 263, 214, 0x6ca5691b },
        .{ 17, 4, 1, 306, 240, 0x5ea9d739 },
        .{ 3, 12, 4, 190, -230, 0xb67bf2ef },
        .{ 0, 6, 7, 98, 354, 0x4d41b3ad },
        .{ 9, 0, 1, 169, 269, 0x3c8ff5d4 },
    };
    for (cases) |case| {
        const x, const y, const thickness, const start, const sweep, const expected = case;
        dst.fill(0xff);
        try memarc(dst, draw.ZP, x, y, thickness, src, draw.ZP, start, sweep, .SoverD);
        try std.testing.expectEqual(expected, std.hash.Crc32.hash(dst.data));
    }
}

test "arc direction, crossing zero, negative axes and full turns match libmemdraw" {
    var src = try Image.init(std.testing.allocator, draw.Rect(0, 0, 8, 5), draw.GREY8);
    defer src.deinit();
    for (src.data, 1..) |*byte, i| byte.* = @intCast(i);
    src.repl = true;
    src.clipr = draw.Rect(-2000, -2000, 2000, 2000);
    var dst = try Image.init(std.testing.allocator, draw.Rect(0, 0, 40, 32), draw.GREY8);
    defer dst.deinit();
    dst.clipr = draw.Rect(1, 2, 37, 29);
    const cases = [_]struct { i32, i32, i32, Op, u32 }{
        .{ 0, 90, -1, .SoverD, 0x347bbbe6 },
        .{ 0, -90, -1, .SoverD, 0x7a17b3fb },
        .{ 350, 45, 0, .SoverD, 0x6ccce71e },
        .{ -375, -270, 2, .SoverD, 0xa4ddab4b },
        .{ 135, 0, -1, .S, 0xf9d46e98 },
        .{ 21, -360, 0, .S, 0x6a7fdf8b },
    };
    for (cases) |case| {
        const start, const sweep, const thickness, const op, const expected = case;
        @memset(dst.data, 123);
        try memarc(dst, draw.Pt(17, 13), -12, -8, thickness, src, draw.Pt(4, 2), start, sweep, op);
        try std.testing.expectEqual(expected, std.hash.Crc32.hash(dst.data));
    }
    @memset(dst.data, 123);
    try memarc(dst, draw.Pt(-1000, 13), 1024, 14, -1, src, draw.Pt(1, 2), 0, 91, .SoverD);
    try std.testing.expectEqual(0x60bc299f, std.hash.Crc32.hash(dst.data));
}

test "polygon spans clip to memopaque before wrapping a tiled source" {
    const a = std.testing.allocator;
    var dst = try Image.init(a, draw.Rect(-2, -1, 6, 5), draw.GREY8);
    defer dst.deinit();
    var src = try Image.init(a, draw.Rect(0, 0, 4, 3), draw.GREY8);
    defer src.deinit();
    for (src.data, 1..) |*byte, i| byte.* = @intCast(i);
    src.repl = true;
    src.clipr = draw.Rect(-100000000, -100000000, 100000000, 100000000);
    const box = [_]P{ draw.Pt(-2, -1), draw.Pt(6, -1), draw.Pt(6, 5), draw.Pt(-2, 5) };
    // Each C memfillpoly fixture crosses one edge of the mask, leaving
    // exactly half the destination untouched.
    const cases = [_]struct { P, u32 }{
        .{ draw.Pt(67108859, 0), 0x01646e40 },
        .{ draw.Pt(-67108867, 0), 0xf3e267da },
        .{ draw.Pt(0, 67108860), 0x5120f638 },
        .{ draw.Pt(0, -67108866), 0xfd4d19da },
    };
    for (cases) |case| {
        dst.fill(0);
        try memfillpoly(dst, &box, -1, src, case[0], .SoverD);
        try std.testing.expectEqual(case[1], std.hash.Crc32.hash(dst.data));
    }
}

test "memfillpoly winding masks and clipped source origins match libmemdraw" {
    var dst = try Image.init(std.testing.allocator, draw.Rect(-4, -5, 36, 27), draw.GREY8);
    defer dst.deinit();
    dst.clipr = draw.Rect(0, 0, 32, 22);
    var src = try Image.init(std.testing.allocator, draw.Rect(0, 0, 8, 5), draw.GREY8);
    defer src.deinit();
    for (src.data, 1..) |*byte, i| byte.* = @intCast(i);
    src.repl = true;
    src.clipr = draw.Rect(-50000000, -50000000, 50000000, 50000000);

    // CRCs of the complete GREY8 backing storage after C memfillpoly.
    const star = [_]P{ draw.Pt(16, 1), draw.Pt(23, 20), draw.Pt(1, 7), draw.Pt(30, 7), draw.Pt(8, 20) };
    const twice = star ++ star;
    for ([_]i32{ -1, 1, 0, -2 }, [_]u32{ 0xb8539f08, 0x3fd30924, 0x3fd30924, 0xb8539f08 }, [_]u32{ 0xb8539f08, 0x6b928264, 0x6b928264, 0xb8539f08 }) |wind, once_crc, twice_crc| {
        for (dst.data, 0..) |*v, i| v.* = @intCast(i % 251);
        try memfillpoly(dst, &star, wind, src, draw.Pt(2, 2), .SoverD);
        try std.testing.expectEqual(once_crc, std.hash.Crc32.hash(dst.data));
        for (dst.data, 0..) |*v, i| v.* = @intCast(i % 251);
        try memfillpoly(dst, &twice, wind, src, draw.Pt(2, 2), .SoverD);
        try std.testing.expectEqual(twice_crc, std.hash.Crc32.hash(dst.data));
    }
    // An unmatched final crossing terminates the fill for mask -2.
    const crossing = [_]P{ draw.Pt(10, 3), draw.Pt(3, 19), draw.Pt(5, 14), draw.Pt(14, 3), draw.Pt(5, 11), draw.Pt(13, 20) };
    for (dst.data, 0..) |*v, i| v.* = @intCast(i % 251);
    try memfillpoly(dst, &crossing, -2, src, draw.Pt(2, 2), .SoverD);
    try std.testing.expectEqual(@as(u32, 0xe0fec4e8), std.hash.Crc32.hash(dst.data));

    dst.clipr = draw.Rect(6, 5, 32, 22);
    const clipped = [_]P{ draw.Pt(-2, 11), draw.Pt(8, -4), draw.Pt(22, 1), draw.Pt(11, 17), draw.Pt(29, 15), draw.Pt(5, 19) };
    const tile = src;
    src.clipr = draw.Rect(-6, -4, 13, 10);
    for ([_]Image{ tile, src, dst }, [_]u32{ 0x92456182, 0x57ed28ff, 0xebf18004 }) |source, crc| {
        for (dst.data, 0..) |*v, i| v.* = @intCast(i % 251);
        try memfillpoly(dst, &clipped, 1, source, draw.Pt(-2, 3), .SoverD);
        try std.testing.expectEqual(crc, std.hash.Crc32.hash(dst.data));
    }
}

test "mempoly aligns clipped disc masks like libmemdraw" {
    var dst = try Image.init(std.testing.allocator, draw.Rect(0, -5, 32, 27), draw.GREY1);
    defer dst.deinit();
    dst.clipr = draw.Rect(10, 0, 32, 22);
    // Only x=11 puts the left edge of the radius-3 joint on a byte
    // boundary. C's aligned GREY1 copy then takes precedence even for D.
    for ([_]i32{ 11, 12 }, [_]u32{ 0x1bbc42f5, 0x24650d57 }) |x, expected| {
        for (dst.data, 0..) |*v, i| v.* = @intCast(i);
        const path = [_]P{ draw.Pt(5, 4), draw.Pt(x, 14), draw.Pt(21, 4) };
        try mempoly(dst, &path, 0, 0, 3, dst, draw.Pt(5, 2), .D);
        try std.testing.expectEqual(expected, std.hash.Crc32.hash(dst.data));
    }
}

test "mempoly repeats translucent joints and preserves outer caps like libmemdraw" {
    var dst = try Image.init(std.testing.allocator, draw.Rect(-4, -5, 36, 27), draw.RGBA32);
    defer dst.deinit();
    dst.clipr = draw.Rect(0, 0, 32, 22);
    var src = try Image.init(std.testing.allocator, draw.Rect(0, 0, 8, 5), draw.RGBA32);
    defer src.deinit();
    for (src.data, 0..) |*v, i| v.* = if (i % 4 == 0) 180 else @intCast(i + 1);
    src.repl = true;
    src.clipr = draw.Rect(-50000000, -50000000, 50000000, 50000000);
    const repeated = [_]P{ draw.Pt(6, 7), draw.Pt(6, 7), draw.Pt(16, 7), draw.Pt(16, 7), draw.Pt(16, 16), draw.Pt(27, 5), draw.Pt(27, 5) };
    const closed = [_]P{ draw.Pt(7, 3), draw.Pt(22, 14), draw.Pt(2, 16), draw.Pt(7, 3) };
    const arrow = 2 | (7 << 5) | (11 << 14) | (6 << 23);
    const cases = [_]struct { u32, u32, i32, Op, u32, u32 }{
        .{ 0, 0, 1, .SoverD, 0x1bcf2ab2, 0xb67fe953 },
        .{ 1, 1, 2, .SoverD, 0x40f01d5e, 0xfa3303ba },
        .{ 2, arrow, 3, .SoverD, 0x2b76b4d8, 0xde601746 },
        .{ arrow, 2, 0, .S, 0xfb174779, 0x5eb2bf2d },
    };
    for (cases) |case| {
        const first, const last, const radius, const op, const a, const b = case;
        for ([_][]const P{ &repeated, &closed }, [_]u32{ a, b }) |path, expected| {
            for (dst.data, 0..) |*v, i| v.* = if (i % 4 == 0) 200 else @intCast(i % 197);
            try mempoly(dst, path, first, last, radius, src, draw.Pt(2, 2), op);
            try std.testing.expectEqual(expected, std.hash.Crc32.hash(dst.data));
        }
    }
}

test "compressed images retain a malformed command prefix and resume at the next block" {
    const header = "compressed\n         k8          -5          -9          -1          -6 ";
    const next = "         -6           8 \x84Hello\x08\x04";
    // C creadmemimage ignores cloadmemimage's phase error, even when
    // the overlong command filled only the first row of its block.
    const cases = [_]struct { []const u8, []const u8 }{
        .{ header ++ "         -8           7 \x85ABCDEF" ++ next, "ABCDEHelloHello" },
        .{ header ++ "         -8           4 \x80x\x0c\x00" ++ next, "xxxxxHelloHello" },
        // Initial contents of untouched bytes are unspecified in C.
        .{ header ++ "         -8           3 \x84ab" ++ next, "ab\x00\x00\x00HelloHello" },
    };
    for (cases) |case| {
        var in = Io.Reader.fixed(case[0]);
        var im = try readmemimage(std.testing.allocator, &in);
        defer im.deinit();
        var bytes: [15]u8 = undefined;
        _ = try unloadmemimage(im, im.r, &bytes);
        try std.testing.expectEqualStrings(case[1], &bytes);
    }
    var short = Io.Reader.fixed(header ++ "         -8           6 \x84ab");
    try std.testing.expectError(error.EndOfStream, readmemimage(std.testing.allocator, &short));
}

test "cloadmemimage keeps previous data beyond failed commands and resets history per block" {
    var im = try Image.init(std.testing.allocator, draw.Rect(1, 2, 6, 4), draw.GREY8);
    defer im.deinit();
    @memset(im.data, '!');
    try std.testing.expectError(error.ScanlineOverrun, cloadmemimage(im, im.r, "\x85ABCDEF"));
    try std.testing.expectEqualStrings("ABCDE!!!!!", im.data);
    try std.testing.expectError(error.ShortBlock, cloadmemimage(im, im.r, "\x84ab"));
    try std.testing.expectEqualStrings("abCDE!!!!!", im.data);
    try std.testing.expectEqual(4, try cloadmemimage(im, im.r, "\x08\x04\x08\x04X"));
    try std.testing.expectEqualSlices(u8, &@as([10]u8, @splat(0)), im.data);
}

test "compressed mixed rows at negative coordinates match C writememimage blocks" {
    // Encoded sizes and CRCs from the pinned libmemdraw writer. Include
    // the trailing wire byte, 128-byte dumps, 1 KiB matches and blocks
    // both below and above the 6000-byte minimum buffer size.
    const cases = [_]struct { usize, i32, usize, u32 }{
        .{ 129, 145, 10278, 0x73f5cf53 },
        .{ 1024, 26, 10698, 0xc5e2ba1f },
        .{ 1027, 31, 12772, 0x686f7a95 },
        .{ 3899, 15, 19875, 0x0a4c184c },
    };
    const a = std.testing.allocator;
    for (cases) |case| {
        const width, const height, const size, const crc = case;
        var im = try Image.init(a, draw.Rect(-@as(i32, @intCast(width)) - 7, -31, -8, height - 31), draw.GREY8);
        defer im.deinit();
        const bytes = try a.alloc(u8, width * @as(usize, @intCast(height)));
        defer a.free(bytes);
        var seed: u32 = 1;
        for (bytes, 0..) |*byte, index| {
            seed = seed *% 1664525 +% 1013904223;
            const x = index % width;
            const v: u8 = @truncate(seed >> 24);
            byte.* = switch (index / width % 4) {
                0 => v,
                1 => @intCast(x % 7 + 1),
                2 => if (x < 128) v else @intCast(x % 251),
                else => 0,
            };
        }
        _ = try loadmemimage(im, im.r, bytes);
        var output = Io.Writer.Allocating.init(a);
        defer output.deinit();
        try writememimage(im, &output.writer);
        try std.testing.expectEqual(size, output.written().len);
        try std.testing.expectEqual(crc, std.hash.Crc32.hash(output.written()));
        var input = Io.Reader.fixed(output.written());
        var decoded = try readmemimage(a, &input);
        defer decoded.deinit();
        try std.testing.expectEqualSlices(u8, im.data, decoded.data);
        try std.testing.expectEqualSlices(u8, im.padding, decoded.padding);
    }
}

test "legacy compressed blocks invert only literals and start with empty history" {
    // These old ldepth files have four encoded bytes in each row.
    const channels = [_]u32{ draw.GREY1, draw.GREY2, draw.GREY4, draw.CMAP8 };
    for (channels, 0..) |chan, ldepth| {
        var buf: [160]u8 = undefined;
        const raw = try std.fmt.bufPrint(&buf, "compressed\n{d:>11}           0         -10 {d:>11}          -7 " ++
            "         -8           6 \x80A\x00\x00\x04\x03" ++
            "         -7           2 \x04\x03", .{ ldepth, @as(usize, 32) >> @intCast(ldepth) });
        var in = Io.Reader.fixed(raw);
        var im = try readmemimage(std.testing.allocator, &in);
        defer im.deinit();
        try std.testing.expectEqual(chan, im.chan);
        try std.testing.expectEqualStrings("\xbe\xbe\xbe\xbe\xbe\xbe\xbe\xbe\x00\x00\x00\x00", im.data);
    }
}

test "opaque scrolls use the snapshot and boolean copies read live pixels" {
    const t = std.testing;
    var im = try Image.init(t.allocator, draw.Rect(0, 0, 6, 3), draw.GREY8);
    defer im.deinit();
    @memcpy(im.data, "abcdef012345uvwxyz");
    try memimagedraw(im, draw.Rect(1, 1, 8, 4), im, draw.ZP, null, draw.ZP, .SoverD);
    try t.expectEqualStrings("abcdef0abcdeu01234", im.data);
    try memimagedraw(im, im.r, im, draw.Pt(1, 1), null, draw.ZP, .S);
    try t.expectEqualStrings("abcdef01234eu01234", im.data);

    // C's boolcopy8 reads and writes left to right. A repeated 1x1
    // opaque mask instead selects the unmasked memmove path.
    var mask = try Image.init(t.allocator, draw.Rect(0, 0, 6, 1), draw.GREY1);
    defer mask.deinit();
    mask.fill(0xffffffff);
    try memimagedraw(im, draw.Rect(1, 0, 6, 1), im, draw.ZP, mask, draw.ZP, .SoverD);
    try t.expectEqualStrings("aaaaaa", im.data[0..6]);
    mask.r.max.x = 1;
    mask.repl = true;
    try memimagedraw(im, draw.Rect(1, 1, 6, 2), im, draw.Pt(0, 1), mask, draw.ZP, .SoverD);
    try t.expectEqualStrings("001234", im.data[6..12]);

    // An explicit opaque mask also preserves the ignored X byte for S.
    var color = try Image.init(t.allocator, draw.Rect(0, 0, 3, 1), draw.XRGB32);
    defer color.deinit();
    color.put(draw.ZP, 0x71123456);
    color.put(draw.Pt(1, 0), 0x92567890);
    try memimagedraw(color, draw.Rect(1, 0, 3, 1), color, draw.ZP, mask, draw.ZP, .S);
    try t.expectEqual(@as(u32, 0x71123456), color.pixel(draw.Pt(1, 0)));
    try t.expectEqual(@as(u32, 0x92567890), color.pixel(draw.Pt(2, 0)));
}

test "aliased mask and source views use storage rows across translated origins" {
    const r = draw.Rect(0, 0, 24, 12);
    const channels = [_]u32{ draw.GREY1, draw.GREY2, draw.GREY4, draw.GREY8, draw.RGB16, draw.RGBA32 };
    // Pinned C output for finite and repeated views of the same rows.
    const checksums = [_]u32{ 0xcddd40be, 0x215ddfd2, 0x7c89a21f, 0xa184d52e, 0xb24f171c, 0xeeddb28 };
    for (channels, checksums) |chan, expected| {
        var crc = std.hash.Crc32.init();
        var dst = try Image.init(std.testing.allocator, r, chan);
        defer dst.deinit();
        dst.clipr = draw.Rect(3, 1, 21, 11);
        for (0..4) |mode| {
            var src = dst;
            src.repl = mode & 1 != 0;
            src.r = draw.Rect(0, -5, 24, if (src.repl) -1 else 7);
            var mask = dst;
            mask.repl = mode & 2 != 0;
            mask.r = draw.Rect(0, -3, 24, if (mask.repl) 2 else 9);
            mask.clipr = draw.Rect(-40, -40, 40, 40);
            src.clipr = mask.clipr;
            for (0..4) |q| {
                const sp = draw.Pt(if (q & 1 != 0) -2 else 1, if (q >= 2) -4 else -5);
                const mp = draw.Pt(if (q & 1 != 0) 1 else -1, if (q >= 2) -4 else -3);
                for (0..12) |op| {
                    for (dst.data, 0..) |*b, i| b.* = @intCast((13 + i * 53 + i / 19) % 128);
                    try memimagedraw(dst, r, src, sp, mask, mp, @fromBackingInt(@intCast(op)));
                    crc.update(dst.data);
                }
            }
        }
        try std.testing.expectEqual(expected, crc.final());
    }
}

test "clipped one-bit masks and packed views preserve C first-read row values" {
    const a = std.testing.allocator;
    const r = draw.Rect(0, 0, 48, 24);
    var mask = try Image.init(a, r, draw.GREY1);
    defer mask.deinit();
    for (mask.data, 0..) |*b, i| b.* = @truncate(51 + i * 77 + i / 9);
    mask.clipr = draw.Rect(3, 0, 45, 22);
    // C unloadmemimage CRCs cover both scan directions and views
    // below, at, and beyond the 16-row replread boundary.
    const checksums = [_]u32{ 0xe3103ca5, 0xd5fa215, 0x6904f9aa };
    for ([_]u32{ draw.GREY1, draw.GREY2, draw.GREY4 }, checksums) |chan, expected| {
        var crc = std.hash.Crc32.init();
        var dst = try Image.init(a, r, chan);
        defer dst.deinit();
        for ([_]i32{ 1, 3, 16, 17, 24 }) |height| {
            var view = dst;
            view.repl = true;
            view.r.max.y = height;
            view.clipr = draw.Rect(-100, -100, 100, 100);
            // GREY1 can also use the view as the mask, or as both inputs.
            const variants: usize = if (chan == draw.GREY1) 3 else 1;
            for (0..variants) |alias| {
                for ([_]i32{ 0, 1, 2, 3 }) |q| {
                    dst.clipr = if (q >= 2) draw.Rect(5, 3, 40, 20) else draw.Rect(1, 0, 47, 22);
                    for (0..12) |op| {
                        for (dst.data, 0..) |*b, i| b.* = @truncate(13 + i * 53 + i / 19);
                        const sp = draw.Pt(q * 5 - 3, if (q == 3) -2 else q * 3);
                        const mp = draw.Pt(1 - q * 2, 1 - q);
                        try memimagedraw(dst, r, if (alias == 1) mask else view, sp, if (alias == 0) mask else view, mp, @fromBackingInt(@intCast(op)));
                        crc.update(dst.data);
                    }
                }
            }
        }
        try std.testing.expectEqual(expected, crc.final());
    }
}

test "wrapped source and aliased mask scan order matches libmemdraw" {
    const area = draw.Rect(-8, -3, 8, 9);
    const big = draw.Rect(-100, -100, 100, 100);
    const a = std.testing.allocator;
    var grey = try Image.init(a, draw.Rect(0, 0, 5, 3), draw.GREY8);
    defer grey.deinit();
    grey.repl = true;
    grey.clipr = big;
    for (grey.data, 0..) |*b, i| b.* = @truncate(i * 93 + 168);
    // C output CRCs for a wrapped self-copy, grey coverage, and a
    // finite self-copy with destination pixels serving as a mask.
    const cases = [_]struct { u32, u32, u32, u32 }{
        .{ draw.GREY1, 0x6d46842e, 0x0bbc0161, 0xd2f1638c },
        .{ draw.GREY4, 0xa1ba7ece, 0x4b7f1b92, 0x75cf5727 },
        .{ draw.GREY8, 0x1df07c93, 0x3340d267, 0x10752d0b },
        .{ draw.RGB16, 0xd4b6b7a3, 0xea02f7ac, 0xb8d659c8 },
        .{ draw.RGB24, 0x9b6fd543, 0x1353343a, 0xfb6cfec0 },
        .{ draw.XRGB32, 0x9502fb65, 0x14959c0c, 0x342444c6 },
    };
    for (cases) |case| {
        const chan, const wrapped, const masked, const shared = case;
        var im = try Image.init(a, area, chan);
        defer im.deinit();
        for ([_]u32{ wrapped, masked, shared }, 0..) |crc, j| {
            for (im.data, 0..) |*b, i| b.* = @truncate(i * 51 + 137 + i / 17);
            im.repl = j < 2;
            im.clipr = if (im.repl) big else area;
            switch (j) {
                0 => try memimagedraw(im, area, im, draw.Pt(-12, -5), null, draw.ZP, .SoverD),
                1 => try memimagedraw(im, area, im, draw.Pt(-11, 2), grey, draw.Pt(1, -2), .SoverD),
                else => try memimagedraw(im, area, im, draw.Pt(-6, -4), im, draw.Pt(-5, -5), .SoverD),
            }
            try std.testing.expectEqual(crc, std.hash.Crc32.hash(im.data));
        }
    }
    var bits = try Image.init(a, draw.Rect(-8, -3, 24, 9), draw.GREY1);
    defer bits.deinit();
    for (bits.data, 0..) |*b, i| b.* = @truncate(i * 51 + 137 + i / 17);
    try memimagedraw(bits, bits.r, bits, draw.Pt(-16, -3), bits, draw.Pt(0, -3), .S);
    try std.testing.expectEqual(@as(u32, 0x9a110bc9), std.hash.Crc32.hash(bits.data));

    for (grey.data, 0..) |*b, i| b.* = @truncate(i * 93 + 201);
    var alpha = try Image.init(a, area, draw.RGBA32);
    defer alpha.deinit();
    for (alpha.data, 0..) |*b, i| b.* = if (i % 4 == 0) 200 else @intCast((i * 51 + 137 + i / 17) % 197);
    try memimagedraw(alpha, area, grey, draw.Pt(-6, -3), alpha, draw.Pt(-10, -3), .SoverD);
    try std.testing.expectEqual(@as(u32, 0xf0ac03de), std.hash.Crc32.hash(alpha.data));
}

test "boolean copies compare storage rows across translated source views" {
    const a = std.testing.allocator;
    const area = draw.Rect(0, 0, 8, 3);
    var mask = try Image.init(a, area, draw.GREY1);
    defer mask.deinit();
    mask.fill(0xffffffff);
    for ([_]u32{ draw.GREY8, draw.RGB16, draw.RGB24, draw.XRGB32 }) |chan| {
        var dst = try Image.init(a, area, chan);
        defer dst.deinit();
        const bytes = dst.depth / 8;
        for ([_]i32{ -1, 1 }) |origin| {
            var src = dst;
            src.r = draw.Rect(0, origin, 8, origin + 3);
            src.clipr = src.r;
            // C boolcopy reads live pixels within one row. Moving down
            // a row instead reads the old contents from bottom to top.
            for ([_][]const u8{ "aaaaaaaaiiiiiiiiqqqqqqqq", "abcdefghiabcdefgqijklmno" }, 0..) |expected, dy| {
                for (dst.data, 0..) |*b, i| b.* = @intCast('a' + i / bytes);
                try memimagedraw(dst, draw.Rect(1, @intCast(dy), 8, 3), src, draw.Pt(0, origin), mask, draw.ZP, .SoverD);
                for (dst.data, 0..) |b, i| try std.testing.expectEqual(expected[i / bytes], b);
            }
        }
    }
}

test "shifted destination slices share storage with their source and mask" {
    // C Memimage views with zero increased by one byte or one scanline.
    var im = try Image.init(std.testing.allocator, draw.Rect(0, 0, 8, 4), draw.GREY8);
    defer im.deinit();
    const expected = [_][]const u8{
        "aabcdefg00123456iijklmnoAABCDEFG",
        "abcdefghabcdefgh01234567ijklmnop",
        "abcdefgh01234567ijklmnopABCDEFGH",
        "abcdefghCDEFGIJK^_`aabcdQSTUVWXZ",
    };
    for (expected, 0..) |want, mode| {
        @memcpy(im.data, "abcdefgh01234567ijklmnopABCDEFGH");
        var view = im;
        if (mode & 1 == 0) {
            view.data = im.data[1..];
            view.r.max.x -= 1;
        } else {
            view.data = im.data[im.stride..];
            view.r.max.y -= 1;
        }
        view.clipr = view.r;
        try memimagedraw(view, view.r, im, draw.ZP, if (mode >= 2) im else null, draw.ZP, .SoverD);
        try std.testing.expectEqualStrings(want, im.data);
    }
}

test "aliased source and mask starting on different destination rows" {
    // C unloadmemimage CRCs for views starting one and two rows
    // into a shared Memdata, with finite and replicated inputs.
    const channels = [_]u32{ draw.GREY1, draw.GREY8, draw.RGB16, draw.RGBA32 };
    const checksums = [_]u32{ 0xf63b63c7, 0x6606d197, 0x9891c76d, 0x5aa62f19 };
    for (channels, checksums) |chan, expected| {
        var crc = std.hash.Crc32.init();
        var dst = try Image.init(std.testing.allocator, draw.Rect(0, 0, 32, 6), chan);
        defer dst.deinit();
        for (0..4) |mode| {
            var src = dst;
            src.data = dst.data[dst.stride..];
            src.repl = mode & 1 != 0;
            src.r.max.y = if (src.repl) 2 else 5;
            src.clipr = draw.Rect(-40, -40, 40, 40);
            var mask = dst;
            mask.data = dst.data[2 * dst.stride ..];
            mask.repl = mode & 2 != 0;
            mask.r.max.y = if (mask.repl) 3 else 4;
            mask.clipr = src.clipr;
            for (0..12) |op| {
                for (dst.data, 0..) |*b, i| b.* = @intCast((13 + i * 53 + i / 19) % 128);
                try memimagedraw(dst, dst.r, src, draw.Pt(-1, -2), mask, draw.Pt(1, -1), @fromBackingInt(@intCast(op)));
                crc.update(dst.data);
            }
        }
        try std.testing.expectEqual(expected, crc.final());
    }
}

test "repeated palette views wrap within their rectangle for both inputs" {
    const a = std.testing.allocator;
    const r = draw.Rect(0, 0, 32, 10);
    var grey = try Image.init(a, r, draw.GREY8);
    defer grey.deinit();
    grey.fill(0xbbbbbbff);
    var rgb = try Image.init(a, r, draw.RGB16);
    defer rgb.deinit();
    // C unloadmemimage checksums for source and mask views over a
    // wider owner. The final pair draws into the owner itself.
    const cases = [_]struct { u32, [4]u32 }{
        .{ draw.strtochan("r8m8"), .{ 0x5aa4b682, 0x67428bfe, 0x7da8bf56, 0x600db3b9 } },
        .{ draw.strtochan("x8x8m8"), .{ 0x918ed245, 0xcd9607cb, 0xdef1512c, 0x56c25d74 } },
        .{ draw.strtochan("x8x8x8m8"), .{ 0xf7ec95d4, 0x62ea2b3e, 0xc82a540c, 0x555a9fed } },
    };
    for (cases) |case| {
        var pal = try Image.init(a, r, case[0]);
        defer pal.deinit();
        var tile = pal;
        tile.r.max = draw.Pt(5, 4);
        tile.repl = true;
        tile.clipr = draw.Rect(-40, -40, 40, 40);
        for (case[1], 0..) |expected, mode| {
            var dst = if (mode >= 2) pal else rgb;
            // C uses an RGB view of the same Memdata as the palette.
            dst.chan = switch (dst.depth) {
                16 => draw.RGB16,
                24 => draw.RGB24,
                32 => draw.XRGB32,
                else => unreachable,
            };
            const mask = mode % 2 != 0;
            for (pal.data, 0..) |*b, i| b.* = @truncate(i * 57 + 81);
            var crc = std.hash.Crc32.init();
            for (0..12) |op| {
                for (dst.data, 0..) |*b, i| b.* = @truncate(13 + i * 45);
                try memimagedraw(dst, r, if (mask) grey else tile, draw.Pt(3, 1), if (mask) tile else grey, draw.Pt(2, -1), @fromBackingInt(@intCast(op)));
                crc.update(dst.data);
            }
            try std.testing.expectEqual(expected, crc.final());
        }
    }
}

test "mixed palette destinations read indices before writing expanded channels" {
    const a = std.testing.allocator;
    const r = draw.Rect(0, 0, 32, 10);
    var grey = try Image.init(a, r, draw.GREY8);
    defer grey.deinit();
    grey.fill(0xbbbbbbff);
    var rgb = try Image.init(a, r, draw.RGB16);
    defer rgb.deinit();
    rgb.fill(0x795e37ff);
    // C unloadmemimage CRCs for clipped draws, including cases where
    // the destination supplies its own repeated source or mask.
    const cases = [_]struct { []const u8, u32 }{
        .{ "r8m8", 0x421c66a4 },   .{ "m8r8", 0xf9d1764a },
        .{ "g8m8", 0xd0e13e6d },   .{ "m8b8", 0x2d5e9934 },
        .{ "k8m8", 0xc970db67 },   .{ "m8k8", 0xcd73041a },
        .{ "r8m8b8", 0x55c73e67 }, .{ "m8r8g8b8", 0x1050e7b0 },
        .{ "r4b4m8", 0x785fb16b }, .{ "r8k8m8", 0x1555ffa6 },
    };
    for (cases) |case| {
        var dst = try Image.init(a, r, draw.strtochan(case[0]));
        defer dst.deinit();
        dst.clipr = draw.Rect(1, 0, 30, 10);
        var tile = dst;
        tile.r.max = draw.Pt(5, 4);
        tile.repl = true;
        tile.clipr = draw.Rect(-40, -40, 40, 40);
        var crc = std.hash.Crc32.init();
        for ([_]?Image{ grey, null, grey, tile }, 0..) |mask, mode| {
            const src = if (mode == 2) tile else rgb;
            for (0..12) |op| {
                for (dst.data, 0..) |*b, i| b.* = @intCast((13 + i * 45) % 128);
                try memimagedraw(dst, r, src, draw.Pt(-3, 1), mask, draw.Pt(2, -1), @fromBackingInt(@intCast(op)));
                crc.update(dst.data);
            }
        }
        try std.testing.expectEqual(case[1], crc.final());
    }
}

test "indexed alpha scanlines advance in byte pairs for wider pixels" {
    const a = std.testing.allocator;
    const r = draw.Rect(0, 0, 32, 4);
    var grey = try Image.init(a, r, draw.GREY8);
    defer grey.deinit();
    var rgb = try Image.init(a, r, draw.RGB16);
    defer rgb.deinit();
    // C unloadmemimage CRCs for clipped palette-to-color, palette-to-grey,
    // and masked and unmasked color-to-palette draws.
    const cases = [_]struct { []const u8, u32 }{
        .{ "m8a8x8", 0x4087a24 },    .{ "a8m8x8", 0xbba9e615 },
        .{ "x8m8a8", 0xc64127f1 },   .{ "k8m8a8", 0x825449f0 },
        .{ "m8k8a8", 0xe4f9f7d },    .{ "r8a8m8", 0xc329a799 },
        .{ "m8a8g8", 0x84bc6853 },   .{ "m8a8r8g8", 0x9099dc54 },
        .{ "r8m8a8b8", 0xccf9eb72 }, .{ "a8m8k8x8", 0xfbf50e4 },
        .{ "m8a4k4", 0x869cc61e },   .{ "k4a4m8", 0xacc82ea3 },
    };
    for (cases) |case| {
        var pal = try Image.init(a, r, draw.strtochan(case[0]));
        defer pal.deinit();
        var crc = std.hash.Crc32.init();
        for ([_]Image{ rgb, grey, pal, pal }, 0..) |dst, mode| {
            const src = if (mode >= 2) rgb else pal;
            for (0..12) |op| {
                grey.fill(0xbbbbbbff);
                for (src.data, 0..) |*b, i| b.* = @intCast((11 + i * 59) % 128);
                for (dst.data, 0..) |*b, i| b.* = @intCast((13 + i * 45) % 128);
                try memimagedraw(dst, draw.Rect(1, 0, 30, 4), src, draw.Pt(2, 1), if (mode % 2 == 0) grey else null, draw.Pt(2, -1), @fromBackingInt(@intCast(op)));
                crc.update(dst.data);
            }
        }
        try std.testing.expectEqual(case[1], crc.final());
    }
}

test "repeated indexed alpha reads wrap after the final byte pair" {
    const a = std.testing.allocator;
    var dst = try Image.init(a, draw.Rect(0, 0, 32, 4), draw.RGB16);
    defer dst.deinit();
    // Even row lengths and low field offsets keep C's reads in bounds.
    const cases = [_]struct { []const u8, u32 }{
        .{ "x8m8a8", 0x0fe2c092 }, .{ "x8x8a8m8", 0x54c65753 },
    };
    for (cases) |case| {
        var src = try Image.init(a, draw.Rect(0, 0, 6, 2), draw.strtochan(case[0]));
        defer src.deinit();
        src.repl = true;
        src.clipr = draw.Rect(-100, -100, 100, 100);
        for (src.data, 0..) |*b, i| b.* = @intCast((11 + i * 59) % 128);
        var crc = std.hash.Crc32.init();
        for (0..12) |op| {
            for (dst.data, 0..) |*b, i| b.* = @intCast((13 + i * 45) % 128);
            try memimagedraw(dst, draw.Rect(1, 0, 30, 4), src, draw.Pt(2, 1), null, draw.ZP, @fromBackingInt(@intCast(op)));
            crc.update(dst.data);
        }
        try std.testing.expectEqual(case[1], crc.final());
    }
}

test "drawclip wraps both inputs after clipping including the implicit opaque mask" {
    const a = std.testing.allocator;
    var dst = try Image.init(a, draw.Rect(0, 0, 8, 4), draw.GREY8);
    defer dst.deinit();
    dst.clipr = draw.Rect(1, 0, 7, 4);
    var src = try Image.init(a, draw.Rect(-4, -2, 0, 0), draw.GREY8);
    defer src.deinit();
    src.repl = true;
    src.clipr = draw.Rect(-6, -7, 9, 7);
    @memcpy(src.data, "abcdefgh");
    var mask = try Image.init(a, draw.Rect(4, 2, 8, 4), draw.GREY8);
    defer mask.deinit();
    mask.repl = true;
    mask.clipr = draw.Rect(-5, -6, 14, 6);
    mask.fill(0xffffffff);

    const area = draw.Rect(-1, -1, 8, 4);
    const sp = draw.Pt(-9, -8);
    const h = 0x3ffffff;
    // C drawclip rectangles and unloadmemimage bytes for shared and
    // distinct origins, then draws near each boundary of memopaque.
    const cases = [_]struct { P, R, R, R, []const u8 }{
        .{ sp, draw.Rect(3, 1, 7, 4), draw.Rect(-1, -2, 3, 1), draw.Rect(7, 2, 11, 5), "...........dabc....hefg....dabc." },
        .{ draw.Pt(6, -3), draw.Rect(2, 0, 7, 4), draw.Rect(-2, -1, 3, 3), draw.Rect(5, 2, 10, 6), "..ghefg...cdabc...ghefg...cdabc." },
        .{ draw.Pt(-h - 3, 0), draw.Rect(2, 0, 7, 4), draw.Rect(-2, -1, 3, 3), draw.Rect(0, 0, 5, 4), "..ghefg...cdabc...ghefg...cdabc." },
        .{ draw.Pt(h - 5, 0), draw.Rect(2, 0, 4, 4), draw.Rect(-2, -1, 0, 3), draw.Rect(0, 0, 2, 4), "..gh......cd......gh......cd...." },
        .{ draw.Pt(0, -h - 2), draw.Rect(2, 1, 7, 4), draw.Rect(-2, -2, 3, 1), draw.Rect(0, 0, 5, 3), "..........cdabc...ghefg...cdabc." },
        .{ draw.Pt(0, h - 3), draw.Rect(2, 0, 7, 2), draw.Rect(-2, -1, 3, 1), draw.Rect(0, 0, 5, 2), "..ghefg...cdabc................." },
    };
    for (cases, 0..) |case, i| {
        const m: ?Image = if (i < 2) mask else null;
        const clipped = drawclip(dst, area, src, sp, m, case[0]).?;
        try std.testing.expectEqual(case[1], clipped.dst);
        try std.testing.expectEqual(case[2], clipped.src);
        try std.testing.expectEqual(case[3], clipped.mask);
        @memset(dst.data, '.');
        try memimagedraw(dst, area, src, sp, m, case[0], .SoverD);
        try std.testing.expectEqualStrings(case[4], dst.data);
    }
    for ([_]P{ draw.Pt(h, 0), draw.Pt(-h - 10, 0) }) |mp| {
        try std.testing.expect(drawclip(dst, area, src, sp, null, mp) == null);
        @memset(dst.data, '.');
        try memimagedraw(dst, area, src, sp, null, mp, .SoverD);
        try std.testing.expectEqualStrings("................................", dst.data);
    }
}

test "clipped character draws fetch aliased mask bits a byte at a time" {
    const a = std.testing.allocator;
    const r = draw.Rect(0, 0, 32, 4);
    var src = try Image.init(a, draw.Rect(0, 0, 1, 1), draw.GREY8);
    defer src.deinit();
    src.fill(0xbbbbbbff);
    src.repl = true;
    src.clipr = draw.Rect(-100, -100, 100, 100);
    // C unloadmemimage CRCs for a GREY1 view sharing the destination's
    // Memdata and row width. S uses alphadraw, SoverD uses chardraw.
    const channels = [_]u32{ draw.GREY8, draw.RGB16, draw.RGB24, draw.XRGB32 };
    const checksums = [_]u32{ 0x1543b28c, 0x0e27b94f, 0x3669b050, 0x1584b726 };
    for (channels, checksums) |chan, expected| {
        var dst = try Image.init(a, r, chan);
        defer dst.deinit();
        var crc = std.hash.Crc32.init();
        for (0..3) |offset| {
            var mask = dst;
            mask.data = dst.data[offset..];
            mask.chan = draw.GREY1;
            mask.depth = 1;
            for ([_]i32{ 0, 1, 2, 3 }) |q| {
                dst.clipr = draw.Rect(q & 1, 0, 30, 4);
                mask.clipr = draw.Rect(q, 0, 32, 4);
                for ([_]Op{ .S, .SoverD }) |op| {
                    for (dst.data, 0..) |*b, i| b.* = @intCast((73 + i * 45 + i / 13) % 128);
                    try memimagedraw(dst, r, src, draw.ZP, mask, draw.Pt(q * 2 - 2, @divTrunc(q, 2)), op);
                    crc.update(dst.data);
                }
            }
        }
        try std.testing.expectEqual(expected, crc.final());
    }
}

test "square-ended axis lines use the source origin for memopaque" {
    const a = std.testing.allocator;
    const h = 0x3ffffff;
    var dst = try Image.init(a, draw.Rect(0, 0, 8, 4), draw.GREY8);
    defer dst.deinit();
    var src = try Image.init(a, draw.Rect(0, 0, 1, 1), draw.GREY8);
    defer src.deinit();
    src.fill(0x414141ff);
    src.repl = true;
    src.clipr = draw.Rect(-h - 100, -h - 100, h + 100, h + 100);
    // C memimageline rectangles at all four implicit mask boundaries,
    // including the original source point after endpoint reversal.
    const cases = [_]struct { P, P, P, []const u8 }{
        .{ draw.Pt(0, 1), draw.Pt(7, 1), draw.Pt(h - 3, 0), "AAA.....AAA.....AAA............." },
        .{ draw.Pt(7, 1), draw.Pt(0, 1), draw.Pt(-h - 2, 0), "..AAAAA...AAAAA...AAAAA........." },
        .{ draw.Pt(3, 0), draw.Pt(3, 3), draw.Pt(0, h - 2), "..AAA.....AAA..................." },
        .{ draw.Pt(3, 3), draw.Pt(3, 0), draw.Pt(0, -h - 1), "..........AAA.....AAA..........." },
        .{ draw.Pt(0, 1), draw.Pt(7, 1), draw.Pt(h, 0), "................................" },
        .{ draw.Pt(3, 0), draw.Pt(3, 3), draw.Pt(0, -h - 4), "................................" },
    };
    for (cases) |case| {
        @memset(dst.data, '.');
        try memline(dst, case[0], case[1], 0, 0, 1, src, case[2], .SoverD);
        try std.testing.expectEqualStrings(case[3], dst.data);
    }
}

test "line bounds include both endpoints and match C custom arrow sizes" {
    const t = std.testing;
    // C Endsquare, Enddisc, Endarrow and three ARROW encodings.
    const cases = [_]struct { u32, i32, R }{
        .{ 0, 0, draw.Rect(-6, -3, 8, 9) },          .{ 1, 0, draw.Rect(-6, -3, 8, 9) },
        .{ 2, 3, draw.Rect(-9, -6, 11, 12) },        .{ 0x06028102, 12, draw.Rect(-18, -15, 20, 21) },
        .{ 0x078280e2, 0, draw.Rect(-6, -3, 8, 9) }, .{ 0xff820142, 511, draw.Rect(-517, -514, 519, 520) },
    };
    for (cases) |case| {
        try t.expectEqual(case[1], memlineendsize(case[0]));
        try t.expectEqual(case[2], memlinebbox(draw.Pt(5, 6), draw.Pt(-4, -1), case[0], 0, 2));
        try t.expectEqual(case[2], memlinebbox(draw.Pt(-4, -1), draw.Pt(5, 6), 0, case[0], 2));
    }
    const pt = draw.Pt(4, 2);
    try t.expectEqual(draw.Rect(4, 2, 5, 3), memlinebbox(pt, pt, 0, 1, 0));
    try t.expectEqual(draw.Rect(2, 0, 7, 5), memlinebbox(pt, pt, 0, 1, -2));
    try t.expectEqual(draw.Rect(10000000, -10000022, 10000043, -10000000), memlinebbox(draw.Pt(10000010, -10000020), draw.Pt(10000040, -10000010), 0, 1, 2));
}

test "round line caps and polyline joins read overlapping image views" {
    const points = [_]P{ draw.Pt(6, 6), draw.Pt(24, 13), draw.Pt(13, 18), draw.Pt(3, 10) };
    const offsets = [_]P{ draw.Pt(-2, 0), draw.Pt(0, -1), draw.Pt(2, -2), draw.Pt(-4, 2) };
    // C unloadmemimage CRCs for Memimage views sharing the same Memdata.
    const cases = [_]struct { u32, u32, [6]u32 }{
        .{ draw.GREY8, draw.strtochan("m8"), .{ 0x9e0aa94e, 0x0f61b9a9, 0x363ebb84, 0x51ac6372, 0x2933d2c9, 0x8e15fc64 } },
        .{ draw.RGB16, draw.strtochan("x1r5g5b5"), .{ 0x89a9623e, 0xc0e9e012, 0x966b935d, 0xd6b4fc53, 0x02d57b45, 0x85f5d967 } },
        .{ draw.RGB24, draw.strtochan("b8g8r8"), .{ 0x7c158624, 0x9e61f31a, 0xbc809c33, 0xfb41a642, 0xfb90a462, 0xb36e1e01 } },
        .{ draw.XRGB32, draw.strtochan("x8b8g8r8"), .{ 0x56076306, 0xc136f169, 0x1c8de1e3, 0x2666cade, 0xd27bccef, 0x2a5ce251 } },
    };
    for (cases) |case| {
        var dst = try Image.init(std.testing.allocator, draw.Rect(0, 0, 32, 24), case[0]);
        defer dst.deinit();
        dst.clipr = draw.Rect(1, 1, 31, 23);
        for (case[2], 0..) |expected, mode| {
            var src = dst;
            switch (mode) {
                0 => {
                    src.data = dst.data[dst.depth / 8 ..];
                    src.r.max.x -= 1;
                },
                1 => {
                    src.data = dst.data[dst.stride..];
                    src.r.max.y -= 1;
                },
                2 => src.r = draw.rectsubpt(src.r, draw.Pt(0, 2)),
                3 => src.r.max.x -= 5,
                4 => src.chan = case[1],
                else => src.repl = true,
            }
            var crc = std.hash.Crc32.init();
            for (offsets) |d| {
                const sp = draw.addpt(points[0], d);
                for ([_]bool{ false, true }) |poly| {
                    for (dst.data, 0..) |*b, i| b.* = @intCast((73 + i * 45 + i / 13) % 128);
                    if (poly) try mempoly(dst, &points, 0, 1, 3, src, sp, .SoverD) else try memline(dst, points[0], points[1], 1, 1, 4, src, sp, .SoverD);
                    crc.update(dst.data);
                }
            }
            try std.testing.expectEqual(expected, crc.final());
        }
    }
}

fn checkRoundStrokes(dst: Image, src: Image, sp: P, crc: *std.hash.Crc32) !void {
    const points = [_]P{ draw.Pt(6, 6), draw.Pt(24, 13), draw.Pt(13, 18), draw.Pt(3, 10) };
    for ([_]bool{ false, true }) |poly| {
        for (dst.data, 0..) |*b, i| b.* = @intCast((73 + i * 45 + i / 13) % 128);
        if (poly) try mempoly(dst, &points, 0, 1, 3, src, sp, .SoverD) else try memline(dst, points[0], points[1], 1, 1, 4, src, sp, .SoverD);
        crc.update(dst.data);
    }
}

test "round caps repack transparent corners of mixed channel images" {
    const a = std.testing.allocator;
    const sp = draw.Pt(3, 1);
    // CRCs from C memimageline and mempoly over opaque and translucent
    // RGBA tiles. Only the single opaque pixel uses chardraw.
    const cases = [_]struct { []const u8, u32 }{
        .{ "m8", 0xcff61b79 },     .{ "m8a8", 0xebe818da },   .{ "a8m8", 0xb18fb9ea },
        .{ "r8m8", 0x118f7ddc },   .{ "m8r8", 0x256c08fe },   .{ "r8k8", 0x4986d292 },
        .{ "k8r8", 0x31615a7c },   .{ "k8a8r8", 0x401ebbd5 }, .{ "r8m8a8", 0x739c3cdf },
        .{ "a8k8m8", 0xa46086ca }, .{ "r8", 0xd369ad9c },     .{ "r8g8", 0xc5c74ef1 },
    };
    for (cases) |case| {
        var dst = try Image.init(a, draw.Rect(0, 0, 32, 24), draw.strtochan(case[0]));
        defer dst.deinit();
        dst.clipr = draw.Rect(1, 1, 30, 22);
        var crc = std.hash.Crc32.init();
        for ([_]i32{ 1, 2 }) |width| {
            var src = try Image.init(a, draw.Rect(0, 0, width, 1), draw.RGBA32);
            defer src.deinit();
            src.repl = true;
            src.clipr = draw.Rect(-100, -100, 100, 100);
            for ([_]u32{ 255, 128 }) |alpha| {
                src.fill(0x63534500 | alpha);
                try checkRoundStrokes(dst, src, sp, &crc);
            }
        }
        try std.testing.expectEqual(case[1], crc.final());
    }
}

test "palette sources start at the clipped disc rectangle on every scanline" {
    const a = std.testing.allocator;
    var dst = try Image.init(a, draw.Rect(0, 0, 32, 24), draw.RGB16);
    defer dst.deinit();
    dst.clipr = draw.Rect(1, 1, 30, 22);
    // C unloadmemimage CRCs for the same strokes with indexed sources.
    const cases = [_]struct { []const u8, u32 }{
        .{ "m8", 0xdf93fb2c },       .{ "m8a8", 0x782116d9 },   .{ "a8m8", 0xe85957f0 },
        .{ "r8m8", 0x36d682be },     .{ "m8r8", 0x36d682be },   .{ "x8x8m8", 0x1377c6a5 },
        .{ "m8x8x8x8", 0x3bfc1013 }, .{ "x8m8a8", 0xad64e77c }, .{ "m8a8x8", 0xb0b016ff },
        .{ "x8a8x8m8", 0xb2a34b3b },
    };
    for (cases) |case| {
        var src = try Image.init(a, dst.r, draw.strtochan(case[0]));
        defer src.deinit();
        for (src.data, 0..) |*b, i| b.* = @intCast((11 + i * 59) % 128);
        var crc = std.hash.Crc32.init();
        try checkRoundStrokes(dst, src, draw.Pt(5, 5), &crc);
        try std.testing.expectEqual(case[1], crc.final());
    }
}

test "packed round strokes retain the finite one-bit brush for solid sources" {
    const a = std.testing.allocator;
    const sp = draw.Pt(3, 1);
    // C memimageline, mempoly and memellipse CRCs. The two byte-aligned
    // controls use chardraw, while packed destinations use alphadraw.
    const cases = [_]struct { []const u8, u32 }{
        .{ "k1", 0x2be2ec9f }, .{ "k2", 0x7132cde4 },     .{ "k4", 0xd9234dae },
        .{ "r4", 0xbd702362 }, .{ "m4", 0x5ea8261d },     .{ "r2g2", 0x054e3c60 },
        .{ "k8", 0xfc514d6e }, .{ "r5g6b5", 0xd49f0979 },
    };
    for (cases) |case| {
        var dst = try Image.init(a, draw.Rect(0, 0, 32, 24), draw.strtochan(case[0]));
        defer dst.deinit();
        dst.clipr = draw.Rect(1, 1, 30, 22);
        var crc = std.hash.Crc32.init();
        for ([_][]const u8{ "r8", "g8", "r8k8", "k8r8", "r8g8b8a8", "k8" }) |name| {
            var src = try Image.init(a, draw.Rect(0, 0, 1, 1), draw.strtochan(name));
            defer src.deinit();
            src.repl = true;
            src.clipr = draw.Rect(-100, -100, 100, 100);
            src.fill(0x345621ff);
            try checkRoundStrokes(dst, src, sp, &crc);
            for (dst.data, 0..) |*b, i| b.* = @intCast((73 + i * 45 + i / 13) % 128);
            try memellipse(dst, draw.Pt(13, 10), 10, 2, 3, src, sp, .SoverD);
            crc.update(dst.data);
        }
        try std.testing.expectEqual(case[1], crc.final());
    }
}

test "brushed ellipses compose overlapping rows at different strides" {
    const area = draw.Rect(0, 0, 32, 24);
    const center = draw.Pt(8, 3);
    const offsets = [_]draw.Point{ draw.Pt(8, 3), draw.Pt(8, 4), draw.Pt(9, 3), draw.Pt(8, 6) };
    // C unloadmemimage CRCs with a half-stride source in the same
    // Memdata, then a repeated tile and a view shifted by one source row.
    const cases = [_]struct { u32, [3]u32 }{
        .{ draw.GREY2, .{ 0x667ed85d, 0x91979665, 0xfa85d99b } },
        .{ draw.GREY4, .{ 0x29cc1879, 0xdc16e4e0, 0xaa49b00f } },
        .{ draw.GREY8, .{ 0xdf372f9d, 0x3b7fe3fd, 0xc37fc99f } },
        .{ draw.RGB16, .{ 0x0666c503, 0x6ac8b482, 0xd2e5c482 } },
        .{ draw.XRGB32, .{ 0x19c4e285, 0xf48d2dce, 0x41b63a52 } },
        .{ draw.RGBA32, .{ 0x92d8427b, 0x0e708ad9, 0x2f2e8a1d } },
    };
    for (cases) |case| {
        var dst = try Image.init(std.testing.allocator, area, case[0]);
        defer dst.deinit();
        dst.clipr = draw.Rect(0, 0, 30, 22);
        for (case[1], 0..) |expected, mode| {
            var src = dst;
            src.r.max.x = 16;
            src.stride /= 2;
            if (mode == 1) {
                src.r.max = draw.Pt(8, 7);
                src.repl = true;
            }
            if (mode == 2) {
                src.data = dst.data[src.stride..];
                src.r.max.y -= 1;
            }
            var crc = std.hash.Crc32.init();
            for (offsets, 0..) |sp, q| {
                for (0..12) |op| {
                    for (dst.data, 0..) |*b, i| b.* = @intCast((73 + i * 45 + i / 13) % 128);
                    try memellipse(dst, center, if (q % 2 != 0) 2 else 10, if (q % 2 != 0) 9 else 2, 3, src, sp, @fromBackingInt(@intCast(op)));
                    crc.update(dst.data);
                }
            }
            try std.testing.expectEqual(expected, crc.final());
        }
    }
}

test "overlapping RGB24 samples can span two destination rows" {
    const a = std.testing.allocator;
    const area = draw.Rect(0, 0, 16, 16);
    const center = draw.Pt(7, 6);
    const origins = [_]P{ draw.Pt(4, 4), draw.Pt(8, 7), draw.Pt(3, 6), draw.Pt(8, 6), draw.Pt(5, 8), draw.Pt(7, 7), draw.Pt(7, 6), draw.Pt(4, 7) };
    var grey = try Image.init(a, area, draw.GREY8);
    defer grey.deinit();
    grey.fill(0xbbbbbbff);
    // C unloadmemimage CRCs over a 24-byte source stride. Each view
    // supplies both a brush pattern and a mask in separate draws.
    const cases = [_]struct { u32, bool, u32, u32 }{
        .{ draw.GREY8, true, 0x0d6267d9, 0xb311ccda },
        .{ draw.CMAP8, true, 0xfae11ae0, 0x4deacdd5 },
        .{ draw.RGB16, false, 0x4a818435, 0x77bd807d },
        .{ draw.RGB16, true, 0x0a99e8d9, 0x96d66673 },
        .{ draw.RGB24, false, 0x5ec2e585, 0x59b6252c },
    };
    for (cases) |case| {
        var dst = try Image.init(a, area, case[0]);
        defer dst.deinit();
        var view = dst;
        view.chan = draw.RGB24;
        view.depth = 24;
        view.r = draw.Rect(0, 0, 8, 10);
        view.stride = 24;
        view.repl = case[1];
        view.clipr = if (view.repl) draw.Rect(-50, -50, 50, 50) else view.r;
        var brush_crc = std.hash.Crc32.init();
        var mask_crc = std.hash.Crc32.init();
        var initial: [768]u8 = undefined;
        for (&initial, 0..) |*b, i| b.* = @intCast((73 + i * 45 + i / 13) % 128);
        for (origins, 0..) |sp, q| {
            for (0..12) |i| {
                const op: Op = @fromBackingInt(@intCast(i));
                @memcpy(dst.data, initial[0..dst.data.len]);
                try memellipse(dst, center, if (q % 2 != 0) 2 else 7, if (q % 2 != 0) 6 else 2, 3, view, sp, op);
                brush_crc.update(dst.data);
                @memcpy(dst.data, initial[0..dst.data.len]);
                try memimagedraw(dst, draw.Rect(0, 0, 16, 12), grey, draw.ZP, view, draw.subpt(sp, center), op);
                mask_crc.update(dst.data);
            }
        }
        try std.testing.expectEqual(case[2], brush_crc.final());
        try std.testing.expectEqual(case[3], mask_crc.final());
    }
}

test "shared palette and alpha views read packed bytes across destination scanlines" {
    // CRCs from plan9port memimagedraw, with a GREY8 backing image
    // and a palette view at byte offsets 0 and 1, finite and tiled.
    const cases = [_]PackedViewCase{
        .{ "x8m8", false, .{ 0x99e3a74c, 0xd42b82bf, 0xf45f4d55, 0x0b2b36cd } },
        .{ "x8m8", true, .{ 0xbc1b6f67, 0x1b1b5ccf, 0x1f64b057, 0x78998f64 } },
        .{ "x8x8m8", false, .{ 0xb87604da, 0xe8f55b0d, 0xeb022351, 0x42b4ec2c } },
        .{ "x8x8m8", true, .{ 0xb8091631, 0xb2546e67, 0x0602fd30, 0x6f99aebb } },
        .{ "x8m8a8", false, .{ 0xcb07e7bd, 0x9b6921ef, 0x70e490cc, 0x3b363d2f } },
        .{ "x8x8a8m8", false, .{ 0x0f2f746b, 0x75cfe25a, 0xf95f396b, 0xfae5be48 } },
    };
    try checkPackedViews(&cases, 8, 1);
    // Expanded alpha masks advance differently from the logical pixel.
    // A 13-byte offset puts the start of the view near a scanline end.
    const masks = [_]PackedViewCase{
        .{ "a2", true, .{ 0x75bd9113, 0x5ee57c97, 0x99c72692, 0x40431ca8 } },
        .{ "a4", true, .{ 0xf496c882, 0x87c17e14, 0x0a025c0b, 0x81ed715b } },
        .{ "a2k2", true, .{ 0x811c658e, 0x0aae50bf, 0x1d689904, 0xa67e7eeb } },
        .{ "a4k4", true, .{ 0xf81439e8, 0xab692ef8, 0x1f50440f, 0x292ecc08 } },
        .{ "k8a8", true, .{ 0x3b94fc7f, 0xcb608764, 0xcb6cdc62, 0x19a801f4 } },
        .{ "a8k8", true, .{ 0x7b0704ea, 0xac33d90d, 0x339c9833, 0x21c6cd37 } },
        .{ "k4a4x8", true, .{ 0xf89ea8c0, 0xa1668c84, 0xd177e4d3, 0x9d809858 } },
    };
    try checkPackedViews(&masks, 16, 13);
}
const PackedViewCase = struct { []const u8, bool, [4]u32 };
fn checkPackedViews(cases: []const PackedViewCase, width: i32, offset: usize) !void {
    var dst = try Image.init(std.testing.allocator, draw.Rect(0, 0, 16, 16), draw.GREY8);
    defer dst.deinit();
    var grey = try Image.init(std.testing.allocator, dst.r, draw.GREY8);
    defer grey.deinit();
    grey.fill(0xbbbbbbff);
    for (cases) |case| {
        const name, const use_mask, const checksums = case;
        for (checksums, 0..) |expected, mode| {
            var view = dst;
            view.chan = draw.strtochan(name);
            view.depth = draw.chantodepth(view.chan);
            view.r = draw.Rect(0, 0, width, 7);
            view.stride = @as(usize, @intCast(width)) * view.depth / 8;
            view.repl = mode & 1 != 0;
            view.clipr = if (view.repl) draw.Rect(-50, -50, 50, 50) else view.r;
            view.data = dst.data[(mode / 2) * offset ..];
            var crc = std.hash.Crc32.init();
            try updatePackedViews(&crc, dst, grey, view, use_mask, std.enums.values(Op));
            try std.testing.expectEqual(expected, crc.final());
        }
    }
}

fn updatePackedViews(crc: *std.hash.Crc32, dst: Image, grey: Image, view: Image, use_mask: bool, ops: []const Op) !void {
    const origins = [_]P{ draw.ZP, draw.Pt(2, 0), draw.Pt(4, 0), draw.Pt(0, 1), draw.Pt(0, 3), draw.Pt(2, 1) };
    for (origins, 0..) |sp, q| {
        for (ops) |op| {
            for (dst.data, 0..) |*b, i| b.* = @intCast((73 + i * 45 + i / 13) % 128);
            try memimagedraw(dst, draw.Rect(0, @intCast(q % 3), 16, 12), if (use_mask) grey else view, if (use_mask) draw.ZP else sp, if (use_mask) view else grey, if (use_mask) sp else draw.ZP, op);
            crc.update(dst.data);
        }
    }
}

test "finite alpha masks observe writes only with direct destination scanlines" {
    const cases = [_]struct { u32, u32 }{
        .{ draw.GREY4, 0xac169bc0 },
        .{ draw.CMAP8, 0xaee8b205 },
        .{ draw.RGB16, 0x08c94156 },
        .{ draw.RGB24, 0x059913b8 },
        .{ draw.XRGB32, 0x4fdebf5a },
        .{ draw.GREY8, 0x2b4c15b6 },
    };
    const r = draw.Rect(0, 0, 16, 32);
    var grey = try Image.init(std.testing.allocator, r, draw.GREY8);
    defer grey.deinit();
    grey.fill(0xbbbbbbff);
    for (cases) |case| {
        var dst = try Image.init(std.testing.allocator, r, case[0]);
        defer dst.deinit();
        try std.testing.expectEqual(case[1], try finiteMaskChecksum(dst, grey, std.enums.values(Op)));
    }
}
fn finiteMaskChecksum(dst: Image, source: Image, ops: []const Op) !u32 {
    var crc = std.hash.Crc32.init();
    for ([_][]const u8{ "a8", "k8a8", "a8k8" }) |name| {
        var view = dst;
        view.chan = draw.strtochan(name);
        view.depth = draw.chantodepth(view.chan);
        view.r = draw.Rect(0, 0, 16, 7);
        view.stride = 2 * view.depth;
        view.clipr = view.r;
        for ([_]usize{ 0, 13 }) |offset| {
            view.data = dst.data[offset..];
            try updatePackedViews(&crc, dst, source, view, true, ops);
        }
    }
    return crc.final();
}

test "word compositing updates padding visible to overlapping masks" {
    // Plan9port memimagedraw CRCs with matching and dissimilar
    // channel offsets, including expanded indexed alpha samples.
    // Exclude alphacalc2810 and alphacalc3679. Their word loops
    // advance the opaque destination alpha pointer past &ones.
    const ops = [_]Op{ .clear, .DoutS, .DinS, .D, .SoverD };
    const sources = [_][]const u8{ "r8g8b8", "x8r8g8b8", "a8r8g8b8", "x8b8g8r8", "r8g8b8a8", "a8m8", "r8x8b8g8" };
    const cases = [_]struct { []const u8, [sources.len]u32 }{
        .{ "x8r8g8b8", .{ 0xd7aeb962, 0xc57fa7c6, 0x946f8f3d, 0x1320fd11, 0xb030a4cf, 0x517ed8d5, 0x92204072 } },
        .{ "x8b8g8r8", .{ 0x10796911, 0x1320fd11, 0xb3c06602, 0xc57fa7c6, 0xd43d2aa7, 0x17597a90, 0x2346bf2a } },
        .{ "r8g8b8x8", .{ 0x67d13ba6, 0x7a71464c, 0x9f414763, 0xeff9b13b, 0xb966a88f, 0x93ffb181, 0x60b94e7f } },
        .{ "r8x8b8g8", .{ 0x4034eb52, 0xd1fddc72, 0x9f8320b1, 0xba1bc34a, 0xd26c0664, 0x441933e6, 0x7ec8dc15 } },
    };
    const r = draw.Rect(0, 0, 16, 16);
    for (cases) |case| {
        var dst = try Image.init(std.testing.allocator, r, draw.strtochan(case[0]));
        defer dst.deinit();
        for (sources, case[1]) |name, expected| {
            var source = try Image.init(std.testing.allocator, r, draw.strtochan(name));
            defer source.deinit();
            for (source.data, 0..) |*byte, i| byte.* = @intCast((41 + i * 33 + i / 17) % 128);
            try std.testing.expectEqual(expected, try finiteMaskChecksum(dst, source, &ops));
        }
    }
}

test "SoverD rounds matching padded destination words with separate masks" {
    // Pinned memimagedraw results with raw color bytes above alpha.
    const sources = [_][]const u8{ "a8r8g8b8", "a8b8g8r8", "r8g8b8a8", "a8m8", "r8a8b8g8" };
    const cases = [_]struct { []const u8, [sources.len]u32 }{
        .{ "x8r8g8b8", .{ 0xda13cc63, 0xcc5043f6, 0x598bcc77, 0xa33d9bf2, 0x38308406 } },
        .{ "x8b8g8r8", .{ 0xcc5043f6, 0xda13cc63, 0x180ba770, 0x5a7e49ab, 0x418291f2 } },
        .{ "r8g8b8x8", .{ 0x09c7ca56, 0x39e12e34, 0xe966eb74, 0x05a7cb03, 0x0f92b309 } },
        .{ "r8x8b8g8", .{ 0xd9fcd58e, 0x20377577, 0xcd368855, 0x97222445, 0x09473764 } },
    };
    const r = draw.Rect(0, 0, 32, 16);
    const a = std.testing.allocator;
    for (cases) |case| {
        var dst = try Image.init(a, r, draw.strtochan(case[0]));
        defer dst.deinit();
        for (sources, case[1]) |name, expected| {
            var crc = std.hash.Crc32.init();
            var source = try Image.init(a, r, draw.strtochan(name));
            defer source.deinit();
            for (source.data, 0..) |*byte, i| byte.* = @truncate(41 + i * 33 + i / 17);
            for ([_]bool{ false, true }) |repl| {
                source.repl = repl;
                if (repl) source.clipr = draw.Rect(-50, -50, 50, 50);
                for ([_]u32{ 0, draw.GREY8, draw.strtochan("a8") }) |ch| {
                    var mask = try Image.init(a, r, if (ch == 0) draw.GREY8 else ch);
                    defer mask.deinit();
                    for (mask.data, 0..) |*byte, i| byte.* = @truncate(i * 11 + i / 9);
                    for (dst.data, 0..) |*byte, i| byte.* = @truncate(73 + i * 45 + i / 13);
                    try memimagedraw(dst, draw.Rect(1, 1, 31, 14), source, if (repl) draw.Pt(8, 4) else draw.ZP, if (ch == 0) null else mask, draw.ZP, .SoverD);
                    crc.update(dst.data);
                }
            }
            try std.testing.expectEqual(expected, crc.final());
        }
    }
}

test "packed sources and masks preserve padded display scanlines" {
    // Plan9port memimagedraw CRCs include the unused byte of each
    // pixel and the untouched edges of the destination.
    const sources = [_][]const u8{ "k1", "k2", "k4", "r4g4b4a4", "a1r5g5b5", "a8r8g8b8" };
    const cases = [_]struct { u32, [sources.len]u32 }{
        .{ draw.XRGB32, .{ 0xba2563fd, 0x32029a91, 0xbcf8d9df, 0xccea1cd3, 0xf1df683d, 0xc66e9a32 } },
        .{ draw.strtochan("r8g8b8x8"), .{ 0xd5e23d8b, 0x03029cd7, 0xe17212c0, 0xe9ae60e6, 0xe6a8bb57, 0x956ef163 } },
    };
    const r = draw.Rect(0, 0, 32, 16);
    const a = std.testing.allocator;
    for (cases) |case| {
        var dst = try Image.init(a, r, case[0]);
        defer dst.deinit();
        for (sources, case[1]) |name, expected| {
            var crc = std.hash.Crc32.init();
            var source = try Image.init(a, r, draw.strtochan(name));
            defer source.deinit();
            for (source.data, 0..) |*byte, i| byte.* = @truncate(41 + i * 33 + i / 17);
            for ([_]u32{ draw.GREY1, draw.GREY2, draw.GREY4, draw.strtochan("a2") }) |ch| {
                var mask = try Image.init(a, r, ch);
                defer mask.deinit();
                for (mask.data, 0..) |*byte, i| byte.* = @truncate(i * 11 + i / 9);
                for (dst.data, 0..) |*byte, i| byte.* = @truncate(73 + i * 45 + i / 13);
                try memimagedraw(dst, draw.Rect(1, 1, 31, 14), source, draw.ZP, mask, draw.Pt(1, 0), .SoverD);
                crc.update(dst.data);
            }
            try std.testing.expectEqual(expected, crc.final());
        }
    }
}

test "matching missing RGB offsets use four-byte alpha calculations" {
    const channels = [_][]const u8{ "r8g8x8a8", "r8g8a8x8", "r8g8a8b8", "x8r8g8a8", "a8x8x8r8", "a8x8x8x8", "r8x8b8a8", "a8r8x8g8" };
    // Pinned memimagedraw CRCs indexed by destination then source.
    // Every destination has alpha, so its pointer stays in the row.
    const expected = [_][channels.len]u32{
        .{ 0x3ecaee21, 0xbd6c521c, 0xbd6c521c, 0x2a27ad4e, 0x8e35cdeb, 0x8e35cdeb, 0xc91bde66, 0xb7c209b0 },
        .{ 0x283c9809, 0x33c751bb, 0x33c751bb, 0x86dead67, 0x7060a90f, 0x7060a90f, 0xcc88bf85, 0xbb6d1242 },
        .{ 0x2691a4f4, 0x6a396495, 0x6a396495, 0x6d87abac, 0x92fa6744, 0x92fa6744, 0x6a694574, 0x59f7dc09 },
        .{ 0x04befefc, 0xf53559ad, 0xf53559ad, 0x1a9a0757, 0xe98a9c88, 0xe98a9c88, 0x28fb3938, 0x27811b5f },
        .{ 0x5046cdcf, 0x020c2ff1, 0x020c2ff1, 0x9ffdf388, 0xefe0d96a, 0xefe0d96a, 0xc1a923e5, 0xdbbc2833 },
        .{ 0x510f6d48, 0xf715bd12, 0xf715bd12, 0x510f6d48, 0x484749a5, 0x484749a5, 0x510f6d48, 0x484749a5 },
        .{ 0xa8a961e5, 0x18288c54, 0x18288c54, 0xc06f31b9, 0x217d02a6, 0x217d02a6, 0xf2151b78, 0x188ac6fd },
        .{ 0x9a186233, 0x30d83954, 0x30d83954, 0x2cacfd0b, 0x1566d986, 0x1566d986, 0xe96cbbc5, 0x9e1e6708 },
    };
    const r = draw.Rect(0, 0, 16, 16);
    const a = std.testing.allocator;
    for (channels, expected) |out, checksums| {
        var dst = try Image.init(a, r, draw.strtochan(out));
        defer dst.deinit();
        for (channels, checksums) |name, checksum| {
            var crc = std.hash.Crc32.init();
            var source = try Image.init(a, r, draw.strtochan(name));
            defer source.deinit();
            for (source.data, 0..) |*byte, i| byte.* = @truncate(41 + i * 33 + i / 17);
            for ([_]u32{ 0, draw.GREY2, draw.GREY8 }) |ch| {
                var mask = try Image.init(a, r, if (ch == 0) draw.GREY8 else ch);
                defer mask.deinit();
                for (mask.data, 0..) |*byte, i| byte.* = @truncate(i * 11 + i / 9);
                for (std.enums.values(Op)) |op| {
                    for (dst.data, 0..) |*byte, i| byte.* = @truncate(73 + i * 45 + i / 13);
                    try memimagedraw(dst, draw.Rect(1, 1, 15, 14), source, draw.ZP, if (ch == 0) null else mask, draw.Pt(1, 0), op);
                    crc.update(dst.data);
                }
            }
            try std.testing.expectEqual(checksum, crc.final());
        }
    }
}

test "incomplete opaque destinations update bytes seen by overlapping masks" {
    // Plan9port memimagedraw CRCs with matching and dissimilar
    // channel offsets, with both overlapping and independent masks.
    // Exclude alphacalc2810 and alphacalc3679. Their word loops
    // advance the opaque destination alpha pointer past &ones.
    const ops = [_]Op{ .clear, .DoutS, .DinS, .D, .SoverD };
    const sources = [_][]const u8{ "x8r8g8b8", "x8r8g8x8", "a8r8g8x8", "x8r8g8a8", "x8x8g8b8", "a8x8x8r8", "x8x8x8r8" };
    const cases = [_]struct { []const u8, [sources.len]u32, u32 }{
        .{ "x8r8g8b8", .{ 0xc57fa7c6, 0xc57fa7c6, 0x946f8f3d, 0xd53812bd, 0x18f9de9c, 0xa0dd59c7, 0xa58331ed }, 0x15bd600c },
        .{ "x8r8g8x8", .{ 0xa5b67eea, 0xa5b67eea, 0x02dbc012, 0x7e90c770, 0xd8f833a8, 0xc9f757e3, 0xfaf6646d }, 0x3e2810cf },
        .{ "x8x8g8b8", .{ 0xb8e861e8, 0xb8e861e8, 0x4edf291b, 0xedc6eae1, 0x5f485fd2, 0x4a3b99e9, 0x73db3580 }, 0x136aae43 },
        .{ "x8x8x8r8", .{ 0x3672aa6f, 0x3672aa6f, 0xbe1356b4, 0x2de41ed3, 0x6010157f, 0x34055776, 0x062077a2 }, 0x70f1d4e0 },
    };
    const r = draw.Rect(0, 0, 16, 16);
    for (cases) |case| {
        var dst = try Image.init(std.testing.allocator, r, draw.strtochan(case[0]));
        defer dst.deinit();
        var crc = std.hash.Crc32.init();
        for (sources, case[1]) |name, expected| {
            var source = try Image.init(std.testing.allocator, r, draw.strtochan(name));
            defer source.deinit();
            for (source.data, 0..) |*byte, i| byte.* = @intCast((41 + i * 33 + i / 17) % 128);
            try std.testing.expectEqual(expected, try finiteMaskChecksum(dst, source, &ops));
            for ([_]u32{ draw.strtochan("a8"), draw.GREY8, draw.GREY1 }) |ch| {
                var mask = try Image.init(std.testing.allocator, draw.Rect(0, 0, 16, 7), ch);
                defer mask.deinit();
                for (mask.data, 0..) |*b, i| b.* = @truncate(88 + i * 23 + i / 5);
                try updatePackedViews(&crc, dst, source, mask, true, &ops);
            }
        }
        try std.testing.expectEqual(case[2], crc.final());
    }
}
