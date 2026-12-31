// Transform each glyph through the text and page matrices. Inverse-map
// device samples to the embedded bitmap fonts, where rows grow down.
const std = @import("std");
const draw = @import("../draw.zig");
const clip = @import("../scanclip.zig");

fn real(n: anytype) f64 {
    return @floatFromInt(n);
}
const Subfont = @import("../font.zig").Subfont;
const Range = struct { low: u21, high: u21, bytes: []const u8 };
// Ranges from the pinned luc/unicode.16.font file.
const ranges = [_]Range{
    .{ .low = 0x0000, .high = 0x00ff, .bytes = @embedFile("../font/luc/latin1.16.1") },
    .{ .low = 0x0100, .high = 0x01f0, .bytes = @embedFile("../font/luc/EuroLatin.16.1") },
    .{ .low = 0x0250, .high = 0x02e9, .bytes = @embedFile("../font/luc/Phonetic.16.1") },
    .{ .low = 0x0300, .high = 0x03f2, .bytes = @embedFile("../font/luc/GenDiacrit.16.1") },
    .{ .low = 0x0401, .high = 0x04cc, .bytes = @embedFile("../font/luc/cyrillic.16.1") },
    .{ .low = 0x05b0, .high = 0x05f4, .bytes = @embedFile("../font/luc/Hebrew.16.1") },
    .{ .low = 0x2000, .high = 0x20aa, .bytes = @embedFile("../font/luc/GenPunct.16.1") },
    .{ .low = 0x2100, .high = 0x21ea, .bytes = @embedFile("../font/luc/Letterlike.16.1") },
    .{ .low = 0x2200, .high = 0x22f1, .bytes = @embedFile("../font/luc/MathOps1.16.1") },
    .{ .low = 0x2400, .high = 0x2424, .bytes = @embedFile("../font/luc/control.16.1") },
    .{ .low = 0x2500, .high = 0x25ee, .bytes = @embedFile("../font/luc/FormBlock.16.1") },
    .{ .low = 0xfb1e, .high = 0xfb1e, .bytes = @embedFile("../font/luc/Althebrew.16.1") },
};
pub const Fallback = [ranges.len]?Subfont;

pub fn bitmap(page: anytype, rune: u21, m: anytype) !void {
    if (rune == ' ') return;
    const r = page.raster;
    var code: usize = if (rune < 127) rune else '?';
    var em: f64 = 46;
    const font = blk: {
        if (rune >= 127) for (ranges, 0..) |range, i| {
            if (rune < range.low or rune > range.high) continue;
            const cached = &page.fallback[i];
            if (cached.* == null) cached.* = try Subfont.load(page.a, range.bytes);
            const index = rune - range.low;
            if ((index + 2) * 6 > cached.*.?.table.len or cached.*.?.table[index * 6 + 5] == 0) break;
            code = index;
            em = 32;
            break :blk cached.*.?;
        };
        break :blk try r.times(page.state.font.face);
    };
    const ch = font.table[code * 6 ..];
    const left = std.mem.readInt(u16, ch[0..2], .little);
    const right = std.mem.readInt(u16, ch[6..8], .little);
    const bearing = real(@as(i8, @bitCast(ch[4])));
    const ascent = real(font.ascent);
    const scale = real(r.dpi) / 72;
    const det = m.a * m.d - m.c * m.b;
    if (!std.math.isFinite(det)) return error.InvalidMatrix;
    if (@abs(det) < 1e-12 or right <= left or ch[2] >= ch[3]) return;
    switch (page.state.mode) {
        1, 2, 5, 6 => return outline(page, m, font, left, right, ch[2], ch[3], bearing, em),
        else => if (page.state.fill_pattern != null) return outline(page, m, font, left, right, ch[2], ch[3], bearing, em),
    }
    const w = real(r.image.r.max.x);
    const h = real(r.image.r.max.y);
    var x0 = w;
    var x1: f64 = 0;
    var y0 = h;
    var y1: f64 = 0;
    for ([_]f64{ bearing, bearing + real(right - left) }) |u| {
        for ([_]f64{ ascent - real(ch[2]), ascent - real(ch[3]) }) |v| {
            const pt = m.point(u / em, v / em).mul(scale);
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
                    const u = (m.d * px - m.c * py) * em / det - bearing;
                    const v = ascent - (m.a * py - m.b * px) * em / det;
                    if (u >= 0 and u < real(right - left) and v >= real(ch[2]) and v < real(ch[3])) {
                        density += font.bits.pixel(draw.Pt(@as(i32, left) + @as(i32, @intFromFloat(u)), @intFromFloat(v)));
                    }
                }
            }
            if (density != 0) try page.cover(x, y, density);
        }
    }
}

// Trace each exposed cell edge clockwise. Opposite edges between adjacent
// occupied cells cancel. A right turn at a diagonal contact keeps the
// contours separate and the reverse winding of interior holes intact.
fn outline(page: anytype, m: anytype, font: Subfont, left: i32, right: i32, top: i32, bottom: i32, bearing: f64, em: f64) !void {
    const a = page.raster.image.a;
    const stride: usize = @intCast(right - left + 1);
    const edges = try a.alloc(u4, stride * @as(usize, @intCast(bottom - top + 1)));
    defer a.free(edges);
    @memset(edges, 0);
    var y = top;
    while (y < bottom) : (y += 1) {
        var x = left;
        while (x < right) : (x += 1) {
            const sample = font.bits.pixel(draw.Pt(x, y));
            if (sample == 0 or (font.bits.depth == 2 and sample == 1)) continue;
            const i = @as(usize, @intCast(y - top)) * stride + @as(usize, @intCast(x - left));
            if (edges[i + 1] & 4 != 0) edges[i + 1] &= ~@as(u4, 4) else edges[i] |= 1;
            if (edges[i] & 2 != 0) edges[i] &= ~@as(u4, 2) else edges[i + stride] |= 8;
            edges[i + 1] |= 2;
            edges[i + stride + 1] |= 4;
        }
    }
    var path = @import("paths.zig").Path{};
    defer path.pts.deinit(a);
    defer path.ends.deinit(a);
    for (edges, 0..) |_, start| {
        while (edges[start] != 0) {
            var index = start;
            var dir: u2 = @intCast(@ctz(edges[start]));
            const first = path.pts.items.len;
            while (true) {
                const u = bearing + real(index % stride);
                const v = real(font.ascent) - real(top) - real(index / stride);
                try path.pts.append(a, m.point(u / em, v / em));
                edges[index] &= ~(@as(u4, 1) << dir);
                index = switch (dir) {
                    0 => index + 1,
                    1 => index + stride,
                    2 => index - 1,
                    3 => index - stride,
                };
                if (index == start) break;
                if (edges[index] == 0) return error.InvalidContour;
                const turn = dir +% 1;
                dir = if (edges[index] & (@as(u4, 1) << turn) != 0) turn else @intCast(@ctz(edges[index]));
            }
            try path.pts.append(a, path.pts.items[first]);
            try path.ends.append(a, path.pts.items.len);
        }
    }
    try path.glyph(page, a);
}
