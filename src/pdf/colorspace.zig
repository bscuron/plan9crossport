// Color conversions for the grayscale page raster. Calibrated spaces and
// ICC profiles use device equivalents, without applying color management.
const std = @import("std");
const pdf = @import("document.zig");
const Str = []const u8;
const eq = pdf.eq;
const get = pdf.get;
const Space = @This();
const Function = @import("function.zig").Function;

samples: usize = 1,
palette: ?Str = null,
tint: ?*const Function = null,

pub fn grey(v: []const u8) u32 {
    if (v.len == 1) return v[0];
    var rgb: [3]u32 = .{ v[0], v[1], v[2] };
    if (v.len == 4) for (&rgb) |*c| {
        c.* = 255 -| c.* -| v[3];
    };
    return (299 * rgb[0] + 587 * rgb[1] + 114 * rgb[2] + 500) / 1000;
}

fn channels(doc: *const pdf.Document, name: Str) !usize {
    if (eq(name, "/DeviceGray") or eq(name, "/G")) return 1;
    if (eq(name, "/DeviceRGB") or eq(name, "/RGB")) return 3;
    if (eq(name, "/DeviceCMYK") or eq(name, "/CMYK")) return 4;
    if (pdf.starts(name, "[")) {
        var it = pdf.Lexer.array(name);
        const kind = it.next() orelse return error.UnsupportedColorSpace;
        if (eq(kind, "/CalGray")) return 1;
        if (eq(kind, "/CalRGB")) return 3;
        if (eq(kind, "/ICCBased")) {
            const profile = doc.resolve(it.value() orelse return error.InvalidColorProfile);
            const n = try std.fmt.parseInt(usize, doc.resolve(get(profile, "/N")), 10);
            if (n != 1 and n != 3 and n != 4) return error.InvalidColorProfile;
            return n;
        }
    }
    return error.UnsupportedColorSpace;
}

pub fn resolve(p: anytype, key: Str) !Space {
    return resolveSpace(p, key, false);
}
fn resolveSpace(p: anytype, key: Str, base: bool) anyerror!Space {
    const doc = p.doc;
    const spaces = doc.resolve(get(p.resources, "/ColorSpace"));
    var space = doc.resolve(key);
    if (get(spaces, space).len != 0) space = doc.resolve(get(spaces, space));
    if (!pdf.starts(space, "[")) return .{ .samples = try channels(doc, space) };
    var it = pdf.Lexer.array(space);
    const kind = it.next() orelse return error.UnsupportedColorSpace;
    if (eq(kind, "/Pattern") and !base) return resolveSpace(p, it.value() orelse return error.UnsupportedColorSpace, true);
    if (eq(kind, "/Separation") or eq(kind, "/DeviceN")) {
        var count: usize = 1;
        var name = doc.resolve(it.value() orelse return error.InvalidColorSpace);
        if (eq(kind, "/DeviceN")) {
            var inks = pdf.Lexer.array(name);
            name = inks.next() orelse return error.InvalidColorSpace;
            while (inks.next()) |ink| {
                if (!pdf.starts(ink, "/") or count == 4) return error.UnsupportedColorSpace;
                count += 1;
            }
        }
        if (!pdf.starts(name, "/") or eq(name, "/None")) return error.UnsupportedColorSpace;
        const n = try channels(doc, doc.resolve(it.value() orelse return error.InvalidColorSpace));
        const tint = it.value() orelse return error.InvalidColorSpace;
        return .{ .samples = count, .tint = try Function.parseMulti(p, tint, count, n, 0) };
    }
    if (!eq(kind, "/Indexed") and !eq(kind, "/I")) return .{ .samples = try channels(doc, space) };
    const n = try channels(doc, doc.resolve(it.value() orelse return error.InvalidPalette));
    const high = try std.fmt.parseInt(u8, doc.resolve(it.value() orelse return error.InvalidPalette), 10);
    const lookup = it.value() orelse return error.InvalidPalette;
    const palette = try p.a.alloc(u8, @as(usize, high) + 1);
    if (pdf.ref(lookup)) |id| {
        const obj = doc.objects.get(id) orelse return error.InvalidPalette;
        if (obj.stream != null) {
            const data = try obj.contents(p.a);
            if (data.len < palette.len * n) return error.InvalidPalette;
            for (palette, 0..) |*c, i| c.* = @intCast(grey(data[i * n ..][0..n]));
            return .{ .palette = palette };
        }
    }
    var bytes = try pdf.ByteString.init(doc.resolve(lookup));
    for (palette) |*c| {
        var v: [4]u8 = undefined;
        for (v[0..n]) |*x| x.* = (try bytes.next()) orelse return error.InvalidPalette;
        c.* = @intCast(grey(v[0..n]));
    }
    return .{ .palette = palette };
}

pub fn shade(s: Space, parts: []const Str) !u32 {
    if (parts.len != s.samples) return error.InvalidColor;
    if (s.palette) |pal| {
        const value = try pdf.num(parts[0]);
        return pal[@intFromFloat(@round(std.math.clamp(value, 0, @as(f64, @floatFromInt(pal.len - 1)))))];
    }
    var c: [4]f64 = @splat(0);
    for (parts, 0..) |part, i| c[i] = std.math.clamp(try pdf.num(part), 0, 1);
    return s.convert(c);
}

pub fn initial(s: Space) !u32 {
    if (s.palette) |pal| return pal[0];
    if (s.tint != null) return s.convert(@splat(1));
    return 0;
}

pub fn convert(s: Space, components: [4]f64) !u32 {
    var c = components;
    var count = s.samples;
    if (s.tint) |function| {
        for (c[0..count]) |*v| v.* = std.math.clamp(v.*, 0, 1);
        c = try function.evalMulti(c[0..count]);
        count = function.count;
    }
    for (c[0..count]) |*v| v.* = std.math.clamp(v.*, 0, 1);
    if (count == 4) for (c[0..3]) |*v| {
        v.* = @max(0, 1 - c[3] - v.*);
    };
    const gray = if (count == 1) c[0] else (299 * c[0] + 587 * c[1] + 114 * c[2]) / 1000;
    return @intFromFloat(@round(gray * 255));
}
