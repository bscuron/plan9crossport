// Transform each glyph through the text and page matrices. Inverse-map
// device samples to the embedded 46-pixel Times em, where rows grow down.
const std = @import("std");
const draw = @import("../draw.zig");
const clip = @import("../scanclip.zig");

fn real(n: anytype) f64 {
    return @floatFromInt(n);
}
pub fn bitmap(page: anytype, code: u8, m: anytype) !void {
    if (code == ' ') return;
    const r = page.raster;
    const font = try r.times(page.state.font.face);
    const ch = font.table[@as(usize, code) * 6 ..];
    const left = std.mem.readInt(u16, ch[0..2], .little);
    const right = std.mem.readInt(u16, ch[6..8], .little);
    const bearing = real(@as(i8, @bitCast(ch[4])));
    const ascent = real(font.ascent);
    const scale = real(r.dpi) / 72;
    const det = m.a * m.d - m.c * m.b;
    if (!std.math.isFinite(det)) return error.InvalidMatrix;
    if (@abs(det) < 1e-12 or right <= left or ch[2] >= ch[3]) return;
    const w = real(r.image.r.max.x);
    const h = real(r.image.r.max.y);
    var x0 = w;
    var x1: f64 = 0;
    var y0 = h;
    var y1: f64 = 0;
    for ([_]f64{ bearing, bearing + real(right - left) }) |u| {
        for ([_]f64{ ascent - real(ch[2]), ascent - real(ch[3]) }) |v| {
            const pt = m.point(u / 46, v / 46).mul(scale);
            if (!std.math.isFinite(pt.x) or !std.math.isFinite(pt.y)) return error.InvalidMatrix;
            x0 = @min(x0, @max(0, @floor(pt.x)));
            x1 = @max(x1, @min(w, @ceil(pt.x)));
            y0 = @min(y0, @max(0, @floor(pt.y)));
            y1 = @max(y1, @min(h, @ceil(pt.y)));
        }
    }
    const offsets = [_]f64{ 1.0 / 6.0, 0.5, 5.0 / 6.0 };
    var y: i32 = @intFromFloat(y0);
    while (real(y) < y1) : (y += 1) {
        var x: i32 = @intFromFloat(x0);
        while (real(x) < x1) : (x += 1) {
            if (!clip.visible(page.state.clip, x, y)) continue;
            var density: u32 = 0;
            for (offsets) |dy| {
                const py = (real(y) + dy) / scale - m.f;
                for (offsets) |dx| {
                    const px = (real(x) + dx) / scale - m.e;
                    const u = (m.d * px - m.c * py) * 46 / det - bearing;
                    const v = ascent - (m.a * py - m.b * px) * 46 / det;
                    if (u >= 0 and u < real(right - left) and v >= real(ch[2]) and v < real(ch[3])) {
                        density += font.bits.pixel(draw.Pt(@as(i32, left) + @as(i32, @intFromFloat(u)), @intFromFloat(v)));
                    }
                }
            }
            if (density != 0) try page.cover(x, y, density);
        }
    }
}
