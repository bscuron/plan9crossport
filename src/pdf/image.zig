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
    const pos = index * bits;
    const shift: u3 = @intCast(8 - bits - pos % 8);
    const max = (@as(u32, 1) << @as(u5, @intCast(bits))) - 1;
    return (@as(u32, data[pos / 8] >> shift) & max) * 255 / max;
}
fn grey(pixels: Str, index: usize, bits: u8, samples: usize) u32 {
    const r = read(pixels, index, bits);
    if (samples == 1) return r;
    const g = read(pixels, index + 1, bits);
    const b = read(pixels, index + 2, bits);
    const value = (299 * r + 587 * g + 114 * b + 500) / 1000;
    if (samples == 4) return 255 -| value -| read(pixels, index + 3, bits);
    return value;
}
pub fn paint(p: anytype, obj: pdf.Object) !void {
    const meta = obj.value;
    const width = try std.fmt.parseInt(usize, get(meta, "/Width"), 10);
    const height = try std.fmt.parseInt(usize, get(meta, "/Height"), 10);
    if (width == 0 or height == 0 or width > 65536 or height > 65536) return error.InvalidImageSize;
    const mask = eq(get(meta, "/ImageMask"), "true");
    const bits = if (mask) 1 else try std.fmt.parseInt(u8, get(meta, "/BitsPerComponent"), 10);
    if (bits != 1 and bits != 2 and bits != 4 and bits != 8) return error.UnsupportedImageDepth;
    const space = p.doc.resolve(get(meta, "/ColorSpace"));
    const samples: usize = if (mask or eq(space, "/DeviceGray")) 1 else if (eq(space, "/DeviceRGB")) 3 else if (eq(space, "/DeviceCMYK")) 4 else return error.UnsupportedColorSpace;
    const stride = (width * samples * bits + 7) / 8;
    var filter = get(meta, "/Filter");
    if (pdf.starts(filter, "[")) {
        var filters = pdf.Lexer.array(filter);
        filter = filters.next() orelse "";
        if (filters.next() != null) return error.UnsupportedFilter;
    }
    var image: ?@import("../memdraw.zig").Image = null;
    defer if (image) |*im| im.deinit();
    const data = if (eq(filter, "/DCTDecode") or eq(filter, "/DCT")) blk: {
        if (bits != 8 or samples == 4) return error.UnsupportedColorSpace;
        image = try @import("../jpeg.zig").read(p.a, obj.stream orelse return error.MissingStream, .{ .chan = if (samples == 1) draw.GREY8 else draw.RGB24, .force_rgb = true }, .{});
        if (draw.Dx(image.?.r) != width or draw.Dy(image.?.r) != height) return error.InvalidImageSize;
        // Native RGB24 stores blue first. PDF's color sample order is RGB.
        const pixels = image.?.data;
        if (samples == 3) for (0..pixels.len / 3) |i| std.mem.swap(u8, &pixels[i * 3], &pixels[i * 3 + 2]);
        break :blk pixels;
    } else try obj.contents(p.a);
    if (data.len / stride < height) return error.TruncatedImage;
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
    var decode = pdf.Lexer.array(get(meta, "/Decode"));
    const invert = eq(decode.next() orelse "", "1");
    var y = top;
    while (y < bottom) : (y += 1) {
        var x = left;
        while (x < right) : (x += 1) {
            const u = (real(x) + 0.5) / scale - m.e;
            const v = (real(y) + 0.5) / scale - m.f;
            const tx = (u * m.d - v * m.c) / det;
            const ty = 1 - (v * m.a - u * m.b) / det;
            if (!(tx >= 0 and ty >= 0 and tx < 1 and ty < 1)) continue;
            const sx: usize = @intFromFloat(tx * real(width));
            const sy: usize = @intFromFloat(ty * real(height));
            const raw = grey(data[sy * stride ..], sx * samples, bits, samples);
            const value = if (invert) 255 - raw else raw;
            if ((!mask or value == 0) and @import("../scanclip.zig").visible(p.state.clip, x, y)) raster.image.put(draw.Pt(x, y), if (mask) p.state.fill else value);
        }
    }
}
