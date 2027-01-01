const std = @import("std");
const d = @import("draw.zig");
const mem = @import("memdraw.zig");
const flate = @import("flate.zig");
const Io = std.Io;
const Str = []const u8;
const Alloc = std.mem.Allocator;
const magic = "\x89PNG\r\n\x1a\n";
fn chunk(out: *Io.Writer, name: *const [4]u8, data: Str) !void {
    var crc: std.hash.Crc32 = .init();
    crc.update(name);
    crc.update(data);
    try out.writeInt(u32, @intCast(data.len), .big);
    try out.writeAll(name);
    try out.writeAll(data);
    try out.writeInt(u32, crc.final(), .big);
}
pub const Info = struct { comment: ?Str = null, gamma: ?u32 = null };
pub fn write(a: Alloc, out: *Io.Writer, im: mem.Image, info: Info, stamp: u32) !void {
    var buf: [13]u8 = @splat(0);
    var channel: [8]u8 = undefined;
    const has_alpha = std.mem.findScalar(u8, d.chantostr(&channel, im.chan).?, 'a') != null;
    std.mem.writeInt(u32, buf[0..4], @intCast(d.Dx(im.r)), .big);
    std.mem.writeInt(u32, buf[4..8], @intCast(d.Dy(im.r)), .big);
    buf[8] = 8;
    buf[9] = if (has_alpha) 6 else 2;
    try out.writeAll(magic);
    try chunk(out, "IHDR", &buf);
    const t = @import("calendar.zig").isoDate(stamp);
    std.mem.writeInt(u16, buf[0..2], 1900 + @as(u16, t[0]), .big);
    @memcpy(buf[2..7], t[1..6]);
    try chunk(out, "tIME", buf[0..7]);
    if (info.gamma) |g| {
        std.mem.writeInt(u32, buf[0..4], g, .big);
        try chunk(out, "gAMA", buf[0..4]);
    }
    if (info.comment) |comment| {
        const data = try std.mem.concat(a, u8, &.{ "Comment\x00", comment });
        defer a.free(data);
        try chunk(out, "tEXt", data);
    }
    var raw = Io.Writer.Allocating.init(a);
    defer raw.deinit();
    var y = im.r.min.y;
    while (y < im.r.max.y) : (y += 1) {
        try raw.writer.writeByte(0);
        var x = im.r.min.x;
        while (x < im.r.max.x) : (x += 1) {
            const rgba = im.rgba(d.Pt(x, y));
            const alpha = rgba & 255;
            for ([_]u5{ 24, 16, 8 }) |shift| {
                const c = (rgba >> shift) & 255;
                try raw.writer.writeByte(@intCast(if (has_alpha and alpha > 0) @min(c, alpha) * 255 / alpha else c));
            }
            if (has_alpha) try raw.writer.writeByte(@intCast(alpha));
        }
    }
    var input = Io.Reader.fixed(raw.written());
    var packed_bytes = try Io.Writer.Allocating.initCapacity(a, 32768);
    defer packed_bytes.deinit();
    _ = try flate.deflatezlib(a, &input, &packed_bytes.writer, 6);
    var rest: Str = packed_bytes.written();
    while (rest.len != 0) {
        const n = @min(20000, rest.len);
        try chunk(out, "IDAT", rest[0..n]);
        rest = rest[n..];
    }
    try chunk(out, "IEND", "");
}
fn usage() u8 {
    std.debug.print("usage: topng [-c 'comment'] [-g 'gamma'] [file]\n", .{});
    return 1;
}
pub fn topng(io: Io, a: Alloc, name: Str, argv: []const [:0]const u8, out: *Io.Writer) !u8 {
    var args = argv;
    var info: Info = .{};
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        const flag = args[0];
        args = args[1..];
        if (std.mem.eql(u8, flag, "--")) break;
        const options = std.mem.trimStart(u8, flag[1..], "t");
        if (options.len == 0) continue;
        const value: Str = if (options.len > 1) options[1..] else blk: {
            if (args.len == 0) return usage();
            const arg = args[0];
            args = args[1..];
            break :blk arg;
        };
        switch (options[0]) {
            'c' => info.comment = value,
            'g' => {
                const gamma = @import("atof.zig").atof(value);
                if (gamma == 0 or !std.math.isFinite(gamma * 100000)) return usage();
                info.gamma = @intFromFloat(@mod(@trunc(gamma * 100000), 4294967296.0));
            },
            else => return usage(),
        }
    }
    var im = try @import("ppm.zig").readConverterInput(io, a, name, if (args.len == 0) null else args[0], .png) orelse return 1;
    defer im.deinit();
    try write(a, out, im, info, @intCast(Io.Timestamp.now(io, .real).toSeconds()));
    return 0;
}

const ppm = @import("ppm.zig");
const Pixels = struct {
    rows: Str,
    stride: usize,
    channels: usize,
    depth: u8,
    palette: Str,
    indexed: bool,
    command: ?Str = null,
    fn component(p: Pixels, x: usize, y: usize, c: usize) u16 {
        const n = p.depth;
        const row = p.rows[1 + y * p.stride ..];
        if (n < 8) {
            const shift: u3 = @intCast(8 - n - x * n % 8);
            return (row[x * n / 8] >> shift) & ((@as(u8, 1) << @intCast(n)) - 1);
        }
        const start = (x * p.channels + c) * (n / 8);
        return if (n == 8) row[start] else std.mem.readInt(u16, row[start..][0..2], .big);
    }
    fn visible(p: Pixels, x: usize, y: usize, transparency: Str) bool {
        if (p.channels == 2 or p.channels == 4) return p.component(x, y, p.channels - 1) != 0;
        if (p.indexed) {
            const index = p.component(x, y, 0);
            return index >= transparency.len or transparency[index] != 0;
        }
        if (transparency.len != 2 * p.channels) return true;
        for (0..p.channels) |i| if (p.component(x, y, i) != std.mem.readInt(u16, transparency[2 * i ..][0..2], .big)) return true;
        return false;
    }
    pub fn pixel(p: Pixels, x: usize, y: usize) ![3]i32 {
        if (y * p.stride >= p.rows.len) return @splat(0);
        const row = p.rows[1 + y * p.stride ..];
        const n = p.depth;
        if (p.channels <= 2) {
            const v: u8 = if (n < 8) blk: {
                const shift: u3 = @intCast(8 - n - x * n % 8);
                break :blk (row[x * n / 8] >> shift) & ((@as(u8, 1) << @intCast(n)) - 1);
            } else row[x * p.channels * (n / 8)];
            if (!p.indexed) return @splat(if (n < 8) @intCast(@as(u32, v) * 255 / ((@as(u32, 1) << @intCast(n)) - 1)) else v);
            const off = @as(usize, v) * 3;
            if (off + 3 > p.palette.len) return problem(p.command, error.BadPalette, "index {d} out of bounds {d}", .{ v, p.palette.len / 3 });
            return .{ p.palette[off], p.palette[off + 1], p.palette[off + 2] };
        }
        const sep = n / 8;
        const off = x * p.channels * sep;
        return .{ row[off], row[off + sep], row[off + sep * 2] };
    }
};
fn paeth(left: u8, up: u8, corner: u8) u8 {
    const a = @as(i16, up) - corner;
    const b = @as(i16, left) - corner;
    const c = @abs(a + b);
    if (@abs(a) <= @abs(b) and @abs(a) <= c) return left;
    if (@abs(b) <= c) return up;
    return corner;
}
// readpng.c uses sysfatal. Keep library and ICO reads silent while
// letting the png command report the original diagnostic and stop.
fn problem(command: ?Str, err: anyerror, comptime fmt: Str, args: anytype) anyerror {
    const name = command orelse return err;
    std.debug.print("{s}: " ++ fmt ++ "\n", .{name} ++ args);
    return error.PngDiagnostic;
}
const Chunk = struct {
    id: Str,
    payload: Str,

    fn next(data: *Str, command: ?Str) !?Chunk {
        const bytes = data.*;
        if (bytes.len < 8) return null;
        const n: usize = std.mem.readInt(u32, bytes[0..4], .big);
        if (command != null and n > 1000000) return problem(command, error.TooLarge, "getchunk needed {d}, had 1000000", .{n});
        if (n > bytes.len - 8) return problem(command, error.Truncated, "getchunk read {d}, expected {d}", .{ bytes.len - 8, n });
        if (bytes.len - 8 - n < 4) return problem(command, error.Truncated, "getchunk tlr failed", .{});
        if (std.hash.Crc32.hash(bytes[4 .. 8 + n]) != std.mem.readInt(u32, bytes[8 + n ..][0..4], .big)) return problem(command, error.BadChecksum, "getchunk crc failed", .{});
        data.* = bytes[12 + n ..];
        return .{ .id = bytes[4..8], .payload = bytes[8 .. 8 + n] };
    }
};
pub fn read(a: Alloc, bytes: Str, opt: ppm.Options) !mem.Image {
    return decode(a, bytes, opt, .normal, null);
}
pub fn readCommand(a: Alloc, bytes: Str, opt: ppm.Options, command: Str) !mem.Image {
    return decode(a, bytes, opt, .normal, command);
}
const Mode = enum { normal, icon, mask };
pub fn readIcon(a: Alloc, bytes: Str, mask: bool) !mem.Image {
    return decode(a, bytes, .{ .chan = d.RGB24 }, if (mask) .mask else .icon, null);
}
fn decode(a: Alloc, bytes: Str, opt: ppm.Options, mode: Mode, command: ?Str) !mem.Image {
    if (!std.mem.startsWith(u8, bytes, magic)) return problem(command, error.BadSignature, "bad PNGmagic", .{});
    var data = bytes[magic.len..];
    const first = try Chunk.next(&data, command) orelse return problem(command, error.Truncated, "missing IHDR chunk", .{});
    const header = first.payload;
    if (!std.mem.eql(u8, first.id, "IHDR") or header.len < 13) return problem(command, error.UnsupportedFormat, "missing IHDR chunk", .{});
    const width = std.mem.readInt(u32, header[0..4], .big);
    const height = std.mem.readInt(u32, header[4..8], .big);
    if (width == 0 or height == 0 or width > 0x7fffffff or height > 0x7fffffff) return problem(command, error.BadDimensions, "impossible image size nrow={d} ncol={d}", .{ @as(i32, @bitCast(height)), @as(i32, @bitCast(width)) });
    if (opt.debug) std.debug.print("readpng nrow={d} ncol={d}\n", .{ height, width });
    if (mode != .normal and (width > 256 or height > 256)) return error.BadDimensions;
    const channels: usize = switch (header[9]) {
        0, 3 => 1,
        2 => 3,
        4 => 2,
        6 => 4,
        else => return problem(command, error.BadColor, "unsupported color scheme {d}", .{header[9]}),
    };
    if (header[10] != 0) return problem(command, error.UnsupportedFormat, "only deflate supported for now [{d}]", .{header[10]});
    if (header[11] != 0) return problem(command, error.UnsupportedFormat, "only FilterNone supported for now [{d}]", .{header[11]});
    // The final check in readpng.c reports h[-1], the filter byte.
    if (header[12] != 0) return problem(command, error.UnsupportedFormat, "only non-interlaced supported for now [{d}]", .{header[11]});
    const depth = header[8];
    switch (depth) {
        1, 2, 4 => if (channels != 1) return error.BadDepth,
        8, 16 => {},
        else => return error.BadDepth,
    }
    var palette: Str = "";
    var transparency: Str = "";
    var z: std.ArrayList(u8) = .empty;
    defer z.deinit(a);
    while (try Chunk.next(&data, command)) |c| {
        if (std.mem.eql(u8, c.id, "PLTE")) {
            const n = c.payload.len;
            if (n < 3 or n > 768 or n % 3 != 0) return problem(command, error.BadPalette, "invalid PLTE chunk len {d}", .{n});
            palette = c.payload;
        } else if (std.mem.eql(u8, c.id, "tRNS")) {
            transparency = c.payload;
        } else if (std.mem.eql(u8, c.id, "IDAT")) {
            try z.appendSlice(a, c.payload);
        } else if (std.mem.eql(u8, c.id, "IEND")) {
            break;
        } else if (command != null and c.id[0] & 32 == 0) {
            return problem(command, error.UnsupportedFormat, "unrecognized mandatory chunk {s}", .{c.id});
        }
    } else if (command == null) return error.Truncated;
    if (z.items.len == 0) return problem(command, error.Truncated, "inflatezlib input error\n", .{});
    const step = (depth * channels + 7) / 8;
    const stride = 1 + (try std.math.mul(usize, width, depth * channels) + 7) / 8;
    const rows = try a.alloc(u8, try std.math.mul(usize, stride, height));
    defer a.free(rows);
    const size = flate.inflatezlibblock(a, rows, z.items) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.EndOfStream => return problem(command, err, "inflatezlib input error\n", .{}),
        else => return problem(command, err, "inflatezlib corrupted data\n", .{}),
    };
    if (size != rows.len and command == null) return error.Truncated;
    // zwrite emits only complete rows. The remaining pixels in the
    // original pre-cleared output channels stay black.
    const complete = rows[0 .. size - size % stride];
    try unfilterRows(complete, stride, step, command);
    // readpng initializes a grey ramp for both grey and indexed images
    // and replaces it with PLTE if supplied.
    const pix = Pixels{ .rows = complete, .stride = stride, .channels = channels, .depth = depth, .indexed = if (command != null) channels <= 2 and palette.len != 0 else header[9] == 3, .palette = palette, .command = command };
    if (mode != .normal) {
        const im = if (mode == .mask) try mem.Image.init(a, d.Rect(0, 0, @intCast(width), @intCast(height)), d.GREY1) else try ppm.convert(a, width, height, false, opt, pix);
        for (0..height) |y| for (0..width) |x| {
            const point = d.Pt(@intCast(x), @intCast(y));
            const visible = pix.visible(x, y, transparency);
            if (mode == .mask) im.put(point, @intFromBool(visible)) else if (!visible) im.put(point, 0xffffff);
        };
        return im;
    }
    return ppm.convert(a, width, height, false, opt, pix);
}
test "PNG alpha conversion and chunk checksum" {
    const a = std.testing.allocator;
    var im = try mem.Image.init(a, d.Rect(0, 0, 1, 1), d.RGBA32);
    defer im.deinit();
    im.put(d.Pt(0, 0), 0x40201080);
    var buf = Io.Writer.Allocating.init(a);
    defer buf.deinit();
    try write(a, &buf.writer, im, .{}, 0);
    var result = try read(a, buf.written(), .{ .chan = d.RGB24 });
    defer result.deinit();
    try std.testing.expectEqual(0x7f3f1f, result.pixel(d.Pt(0, 0)));
    buf.written()[16] ^= 1;
    try std.testing.expectError(error.BadChecksum, read(a, buf.written(), .{}));
}

test "icon mask retains nonzero alpha and indexed PNG transparency" {
    const t = std.testing;
    var im = try mem.Image.init(t.allocator, d.Rect(0, 0, 2, 1), d.RGBA32);
    defer im.deinit();
    im.put(d.Pt(0, 0), 0);
    im.put(d.Pt(1, 0), 0x10203040);
    var bytes = Io.Writer.Allocating.init(t.allocator);
    defer bytes.deinit();
    try write(t.allocator, &bytes.writer, im, .{}, 0);
    var mask = try readIcon(t.allocator, bytes.written(), true);
    defer mask.deinit();
    try t.expectEqual(0, mask.pixel(d.Pt(0, 0)));
    try t.expectEqual(1, mask.pixel(d.Pt(1, 0)));
    const indexed = Pixels{ .rows = "\x00\x1b", .stride = 2, .channels = 1, .depth = 2, .palette = "", .indexed = true };
    try t.expect(!indexed.visible(1, 0, "\xff\x00"));
    try t.expect(indexed.visible(3, 0, "\xff\x00"));
}

pub fn unfilter(rows: []u8, stride: usize, step: usize) !void {
    return unfilterRows(rows, stride, step, null);
}
fn unfilterRows(rows: []u8, stride: usize, step: usize, command: ?Str) !void {
    for (0..rows.len / stride) |y| {
        const off = y * stride;
        for (1..stride) |i| {
            const left = if (i > step) rows[off + i - step] else 0;
            const up = if (y != 0) rows[off + i - stride] else 0;
            const corner = if (y != 0 and i > step) rows[off + i - stride - step] else 0;
            rows[off + i] +%= switch (rows[off]) {
                0 => @as(u8, 0),
                1 => left,
                2 => up,
                3 => @intCast((@as(u16, left) + up) / 2),
                4 => paeth(left, up, corner),
                else => return problem(command, error.BadFilter, "unknown filtering scheme {d}\n", .{rows[off]}),
            };
        }
    }
}
