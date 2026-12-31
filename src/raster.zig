// Rasterize troff glyphs on a white page using pinned Plan 9 Times subfonts.
// The font image is followed by three 12-byte decimal fields and n+1 Fontchars.
const std = @import("std");
const mem = @import("memdraw.zig");
const draw = @import("draw.zig");
const Str = []const u8;
const Alloc = std.mem.Allocator;
const Subfont = @import("font.zig").Subfont;
fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}
fn substitute(s: Str) u8 {
    if (s.len == 1 and s[0] < 127) return s[0];
    for ([_]struct { Str, u8 }{
        .{ "hy", '-' }, .{ "en", '-' }, .{ "em", '-' }, .{ "mi", '-' },  .{ "\\-", '-' },
        .{ "—", '-' },
        .{ "–", '-' },
        .{ "lq", '"' }, .{ "rq", '"' },
        .{ "“", '"' },
        .{ "”", '"' },
        .{ "‘", '\'' },
        .{ "’", '\'' },
        .{ "bu", '*' },
        .{ "•", '*' },
        .{ "ru", '_' }, .{ "ul", '_' }, .{ "sl", '/' }, .{ "rs", '\\' },
    }) |pair| if (eq(s, pair[0])) return pair[1];
    return '?';
}
pub const Raster = struct {
    image: mem.Image,
    dpi: i32,
    clip: @import("scanclip.zig").Mask = null,
    ink: u32 = 0,
    fonts: [4]?Subfont = @splat(null),
    pub fn init(a: Alloc, width: i32, height: i32, dpi: i32) !Raster {
        if (dpi < 1 or dpi > 9600) return error.InvalidResolution;
        const image = try mem.Image.init(a, draw.Rect(0, 0, width, height), draw.GREY8);
        @memset(image.data, 255);
        return .{ .image = image, .dpi = dpi };
    }
    pub fn deinit(r: *Raster) void {
        for (&r.fonts) |*font| if (font.*) |*f| f.bits.deinit();
        r.image.deinit();
    }
    pub fn glyph(r: *Raster, code: Str, face: Str, size: i64, x: i64, y: i64) !void {
        try r.glyphInto(r, code, face, size, x, y);
    }
    pub fn cover(r: *Raster, i: i32, j: i32, density: u32) !void {
        const pt = draw.Pt(i, j);
        r.image.put(pt, (r.image.pixel(pt) * (27 - density) + r.ink * density) / 27);
    }
    /// The returned mask is borrowed until the raster is released.
    pub fn times(r: *Raster, face: Str) !Subfont {
        const index: usize = if (eq(face, "I") or eq(face, "HI")) 1 else if (eq(face, "B") or eq(face, "HB")) 2 else if (eq(face, "BI")) 3 else 0;
        if (r.fonts[index] == null) {
            const faces = [_]Str{ @embedFile("font/times/R.23.1"), @embedFile("font/times/I.23.1"), @embedFile("font/times/B.23.1"), @embedFile("font/times/BI.23.1") };
            r.fonts[index] = try Subfont.load(r.image.a, faces[index]);
        }
        return r.fonts[index].?;
    }
    /// Send nonzero coverage samples (1..27) to a renderer or clip builder.
    pub fn glyphInto(r: *Raster, target: anytype, code: Str, face: Str, size: i64, x: i64, y: i64) !void {
        const c = substitute(code);
        if (c == ' ' or size <= 0) return;
        const f = try r.times(face);
        const ch = f.table[@as(usize, c) * 6 ..];
        const left: i32 = std.mem.readInt(u16, ch[0..2], .little);
        const right: i32 = std.mem.readInt(u16, ch[6..8], .little);
        const bearing: i32 = @as(i8, @bitCast(ch[4]));
        const scale = @as(f64, @floatFromInt(@min(size, 10000))) * @as(f64, @floatFromInt(r.dpi)) / (144 * 23);
        const factor = @as(f64, @floatFromInt(r.dpi)) / 720;
        const x0 = @as(f64, @floatFromInt(x)) * factor + @as(f64, @floatFromInt(bearing)) * scale;
        const y0 = @as(f64, @floatFromInt(y)) * factor - @as(f64, @floatFromInt(f.ascent)) * scale;
        const width: f64 = @floatFromInt(r.image.r.max.x);
        const height: f64 = @floatFromInt(r.image.r.max.y);
        const x1 = x0 + scale * @as(f64, @floatFromInt(right - left));
        const y1 = y0 + scale * @as(f64, @floatFromInt(ch[3]));
        if (x0 >= width or y0 >= height or x1 <= 0 or y1 <= 0) return;
        var j: i32 = @intFromFloat(@max(0, y0));
        while (j < @as(i32, @intFromFloat(@min(height, @ceil(y1))))) : (j += 1) {
            var i: i32 = @intFromFloat(@max(0, x0));
            while (i < @as(i32, @intFromFloat(@min(width, @ceil(x1))))) : (i += 1) {
                var density: u32 = 0;
                // Average coverage at nine evenly spaced subpixel locations.
                for ([_]f64{ 1.0 / 6.0, 0.5, 5.0 / 6.0 }) |sy| {
                    const v: i32 = @intFromFloat(@floor((@as(f64, @floatFromInt(j)) + sy - y0) / scale));
                    if (v < ch[2] or v >= ch[3]) continue;
                    for ([_]f64{ 1.0 / 6.0, 0.5, 5.0 / 6.0 }) |sx| {
                        const u = left + @as(i32, @intFromFloat(@floor((@as(f64, @floatFromInt(i)) + sx - x0) / scale)));
                        if (u >= left and u < right) density += f.bits.pixel(draw.Pt(u, v));
                    }
                }
                if (density != 0 and @import("scanclip.zig").visible(r.clip, i, j)) try target.cover(i, j, density);
            }
        }
    }
};
test "Times masks preserve white background and clip to the page" {
    var r = try Raster.init(std.testing.allocator, 64, 64, 144);
    defer r.deinit();
    for ([_]Str{ "R", "I", "B", "BI" }, 0..) |face, i| {
        try r.glyph("A", face, 10, @as(i64, @intCast(i)) * 80, 100);
        try r.glyph("T", face, 10, -15, -50);
    }
    try std.testing.expectEqual(255, r.image.pixel(draw.Pt(0, 63)));
    try std.testing.expect(std.mem.min(u8, r.image.data) < 64);
}
