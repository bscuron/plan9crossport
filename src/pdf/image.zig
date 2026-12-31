// Sample image XObjects through the inverse page transform. A PDF image covers
// a unit square with the first row at its top edge.
const std = @import("std");
const pdf = @import("document.zig");
const draw = @import("../draw.zig");
const Str = []const u8;
const eq = pdf.eq;
const get = pdf.get;
fn real(n: anytype) f64 {
    return @floatFromInt(n);
}
fn read(data: Str, index: usize, bits: u8) u32 {
    if (bits == 16) return std.mem.readInt(u16, data[index * 2 ..][0..2], .big);
    const pos = index * bits;
    const shift: u3 = @intCast(8 - bits - pos % 8);
    const max = (@as(u32, 1) << @as(u5, @intCast(bits))) - 1;
    return @as(u32, data[pos / 8] >> shift) & max;
}

const space = @import("colorspace.zig");
const grey = space.grey;
const Color = struct {
    samples: usize = 1,
    bits: u8,
    palette: ?Str = null,
    tint: ?space = null,
    decode: [8]f64 = .{ 0, 1, 0, 1, 0, 1, 0, 1 },
    key: ?[8]u32 = null,

    fn load(p: anytype, meta: Str, mask: bool, bits: u8) !Color {
        const doc = p.doc;
        var result = Color{ .bits = bits };
        if (!mask) {
            const cs = try space.resolve(p, get(meta, "/ColorSpace"));
            result.samples = cs.samples;
            result.palette = cs.palette;
            if (cs.tint != null) result.tint = cs;
            if (cs.palette != null) result.decode[1] = real((@as(u32, 1) << @as(u5, @intCast(bits))) - 1);
        }
        const decode = doc.resolve(get(meta, "/Decode"));
        if (decode.len != 0) {
            var it = pdf.Lexer.array(decode);
            for (result.decode[0 .. 2 * result.samples]) |*d| d.* = try pdf.num(it.next() orelse return error.InvalidDecode);
            if (it.next() != null) return error.InvalidDecode;
        }
        const key = doc.resolve(get(meta, "/Mask"));
        if (pdf.starts(key, "[") and pdf.ref(get(meta, "/SMask")) == null) {
            result.key = @splat(0);
            var it = pdf.Lexer.array(key);
            for (result.key.?[0 .. 2 * result.samples]) |*k| k.* = try std.fmt.parseInt(u32, it.next() orelse return error.InvalidMask, 10);
            if (it.next() != null) return error.InvalidMask;
        }
        return result;
    }
    fn value(c: *const Color, row: Str, x: usize) !?u32 {
        const max = (@as(u32, 1) << @as(u5, @intCast(c.bits))) - 1;
        var transparent = c.key != null;
        var inks: [4]f64 = @splat(0);
        var v: [4]u8 = undefined;
        for (v[0..c.samples], 0..) |*component, i| {
            const raw = read(row, x * c.samples + i, c.bits);
            if (c.key) |k| transparent = transparent and raw >= k[2 * i] and raw <= k[2 * i + 1];
            const lo = c.decode[2 * i];
            const hi = c.decode[2 * i + 1];
            const decoded = lo + real(raw) * (hi - lo) / real(max);
            if (c.tint != null) {
                inks[i] = decoded;
                continue;
            }
            if (c.palette) |pal| {
                if (transparent) return null;
                return pal[@intFromFloat(@round(std.math.clamp(decoded, 0, real(pal.len - 1))))];
            }
            component.* = @intFromFloat(@round(std.math.clamp(decoded, 0, 1) * 255));
        }
        if (transparent) return null;
        if (c.tint) |ink| return try ink.convert(inks);
        return grey(v[0..c.samples]);
    }
};
fn expand(name: Str) Str {
    for ([_]struct { Str, Str }{
        .{ "/W", "/Width" },      .{ "/H", "/Height" },       .{ "/BPC", "/BitsPerComponent" }, .{ "/IM", "/ImageMask" },
        .{ "/F", "/Filter" },     .{ "/DP", "/DecodeParms" }, .{ "/D", "/Decode" },             .{ "/CS", "/ColorSpace" },
        .{ "/G", "/DeviceGray" }, .{ "/RGB", "/DeviceRGB" },  .{ "/CMYK", "/DeviceCMYK" },
    }) |pair| if (eq(name, pair[0])) return pair[1];
    return name;
}
pub fn inlineImage(p: anytype, l: *pdf.Lexer) !void {
    var meta = std.Io.Writer.Allocating.init(p.a);
    defer meta.deinit();
    try meta.writer.writeAll("<<");
    while (true) {
        const key = l.next() orelse return error.InvalidInlineImage;
        if (eq(key, "ID")) break;
        if (key[0] != '/') return error.InvalidInlineImage;
        const name = expand(key);
        const value = l.value() orelse return error.InvalidInlineImage;
        try meta.writer.print(" {s} {s}", .{ name, if (eq(name, "/ColorSpace")) expand(value) else value });
    }
    try meta.writer.writeAll(" >>");
    if (l.data.len == 0 or !std.ascii.isWhitespace(l.data[0])) return error.InvalidInlineImage;
    l.data = l.data[if (pdf.starts(l.data, "\r\n")) @as(usize, 2) else 1..];
    try paintData(p, .{ .value = meta.written(), .stream = l.data }, l);
}
pub fn paint(p: anytype, obj: pdf.Object) !void {
    return paintData(p, obj, null);
}
const Samples = struct {
    width: usize,
    height: usize,
    stride: usize,
    mask: bool,
    color: Color,
    data: Str,
    image: ?@import("../memdraw.zig").Image,

    fn load(p: anytype, obj: pdf.Object, tail: ?*pdf.Lexer) !Samples {
        const meta = obj.value;
        const width = try std.fmt.parseInt(usize, p.doc.resolve(get(meta, "/Width")), 10);
        const height = try std.fmt.parseInt(usize, p.doc.resolve(get(meta, "/Height")), 10);
        if (width == 0 or height == 0 or width > 65536 or height > 65536) return error.InvalidImageSize;
        const mask = eq(get(meta, "/ImageMask"), "true");
        const bits = if (mask) 1 else try std.fmt.parseInt(u8, p.doc.resolve(get(meta, "/BitsPerComponent")), 10);
        if (bits != 1 and bits != 2 and bits != 4 and bits != 8 and bits != 16) return error.UnsupportedImageDepth;
        const color = try Color.load(p, meta, mask, bits);
        const samples = color.samples;
        const stride = (width * samples * bits + 7) / 8;
        const result = try @import("filters.zig").decode(p.a, obj);
        var source = result.data;
        var image: ?@import("../memdraw.zig").Image = null;
        errdefer if (image) |*im| im.deinit();
        const data = if (result.jpeg) blk: {
            if (bits != 8 or (samples != 1 and samples != 3)) return error.UnsupportedColorSpace;
            image = try @import("../jpeg.zig").next(p.a, &source, .{ .chan = if (samples == 1) draw.GREY8 else draw.RGB24, .force_rgb = true }, .{});
            if (draw.Dx(image.?.r) != width or draw.Dy(image.?.r) != height) return error.InvalidImageSize;
            // Native RGB24 stores blue first. PDF's color sample order is RGB.
            const pixels = image.?.data;
            if (samples == 3) for (0..pixels.len / 3) |i| std.mem.swap(u8, &pixels[i * 3], &pixels[i * 3 + 2]);
            break :blk pixels;
        } else result.data;
        // Consume exactly the encoded stream. The byte sequence " EI " can
        // occur inside raw samples and must not terminate an inline image.
        if (tail) |l| {
            const n = result.encoded orelse if (result.jpeg)
                result.data.len - source.len
            else
                try std.math.mul(usize, stride, height);
            if (n > l.data.len) return error.TruncatedImage;
            l.data = l.data[n..];
            if (!eq(l.next() orelse return error.InvalidInlineImage, "EI")) return error.InvalidInlineImage;
        }
        if (data.len / stride < height) return error.TruncatedImage;

        return .{ .width = width, .height = height, .stride = stride, .mask = mask, .color = color, .data = data, .image = image };
    }
    fn deinit(s: *Samples) void {
        if (s.image) |*im| im.deinit();
    }
    fn sample(s: *const Samples, tx: f64, ty: f64) !?u32 {
        const sx: usize = @intFromFloat(tx * real(s.width));
        const sy: usize = @intFromFloat(ty * real(s.height));
        return s.color.value(s.data[sy * s.stride ..], sx);
    }
};

// Masks map independently to the image unit square. A soft mask replaces
// both explicit and color-key masks, even when it uses a different grid.
const Opacity = struct {
    samples: Samples,
    matte: ?u32 = null,
    fn load(p: anytype, meta: Str, color: *const Color) !?Opacity {
        const soft = pdf.ref(get(meta, "/SMask"));
        const source = get(meta, "/Mask");
        if (soft == null and pdf.starts(p.doc.resolve(source), "[")) return null;
        const id = soft orelse pdf.ref(source) orelse return null;
        const obj = p.doc.objects.get(id) orelse return error.InvalidMask;
        var result = Opacity{ .samples = try Samples.load(p, obj, null) };
        errdefer result.samples.deinit();
        if (result.samples.color.samples != 1 or result.samples.color.palette != null or result.samples.color.tint != null or result.samples.mask != (soft == null)) return error.InvalidMask;
        const matte = p.doc.resolve(get(obj.value, "/Matte"));
        if (soft != null and matte.len != 0) {
            var it = pdf.Lexer.array(matte);
            var v: [4]u8 = undefined;
            var inks: [4]f64 = @splat(0);
            for (v[0..color.samples], 0..) |*component, i| {
                const x = try pdf.num(it.next() orelse return error.InvalidMatte);
                inks[i] = x;
                component.* = @intFromFloat(@round(std.math.clamp(x, 0, 1) * 255));
            }
            result.matte = if (color.tint) |ink| try ink.convert(inks) else grey(v[0..color.samples]);
        }
        return result;
    }
    fn blend(o: *const Opacity, tx: f64, ty: f64, src: u32, dst: u32) !u32 {
        const alpha = try o.samples.sample(tx, ty) orelse return dst;
        if (o.samples.mask) return if (alpha == 0) src else dst;
        if (alpha == 0) return dst;
        // With Matte the source already contains a background contribution.
        const premult = if (o.matte) |matte| src * 255 -| matte * (255 - alpha) else src * alpha;
        return @min(255, (premult + dst * (255 - alpha) + 127) / 255);
    }
};

fn paintData(p: anytype, obj: pdf.Object, tail: ?*pdf.Lexer) !void {
    var samples = try Samples.load(p, obj, tail);
    defer samples.deinit();
    var opacity = try Opacity.load(p, obj.value, &samples.color);
    defer if (opacity) |*o| o.samples.deinit();
    const raster = p.raster;
    const scale = real(raster.dpi) / 72;
    const m = p.state.ctm;
    const det = m.a * m.d - m.b * m.c;
    if (@abs(det) < 1e-12) return;
    if (!std.math.isFinite(det)) return error.InvalidMatrix;
    const w = raster.image.r.max.x;
    const h = raster.image.r.max.y;
    var left = w;
    var right: i32 = 0;
    var top = h;
    var bottom: i32 = 0;
    for (0..4) |index| {
        const pt = m.point(real(index & 1), real(index >> 1));
        if (!std.math.isFinite(pt.x) or !std.math.isFinite(pt.y)) return error.InvalidMatrix;
        const x = std.math.clamp(pt.x * scale, 0, real(w));
        const y = std.math.clamp(pt.y * scale, 0, real(h));
        left = @min(left, @as(i32, @intFromFloat(x)));
        right = @max(right, @as(i32, @intFromFloat(@ceil(x))));
        top = @min(top, @as(i32, @intFromFloat(y)));
        bottom = @max(bottom, @as(i32, @intFromFloat(@ceil(y))));
    }
    var y = top;
    while (y < bottom) : (y += 1) {
        var x = left;
        while (x < right) : (x += 1) {
            const u = (real(x) + 0.5) / scale - m.e;
            const v = (real(y) + 0.5) / scale - m.f;
            const tx = (u * m.d - v * m.c) / det;
            const ty = 1 - (v * m.a - u * m.b) / det;
            if (!(tx >= 0 and ty >= 0 and tx < 1 and ty < 1)) continue;
            if (!@import("../scanclip.zig").visible(p.state.clip, x, y)) continue;
            const value = try samples.sample(tx, ty) orelse continue;
            if (samples.mask and value != 0) continue;
            const src = if (samples.mask) p.state.fill else value;
            const pt = draw.Pt(x, y);
            raster.image.put(pt, if (opacity) |*o| try o.blend(tx, ty, src, raster.image.pixel(pt)) else src);
        }
    }
}
