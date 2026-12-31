// Mouse menus shared by page lists and fixed viewer commands.
const std = @import("std");
const Str = []const u8;
const Image = @import("memdraw.zig").Image;
const Font = @import("font.zig").Font;
const d = @import("draw.zig");
pub const Menu = struct {
    items: ?[]const Str,
    rect: d.Rectangle,
    row: i32,
    start: usize,
    count: usize,
    button: u32,
    selected: ?usize = null,
    pub fn open(s: Image, p: d.Point, button: u32, index: usize, n: usize, items: ?[]const Str, font: *Font) Menu {
        const height = font.height + 3;
        const max: usize = @intCast(@max(1, @divTrunc(d.Dy(s.r) - 2, height)));
        const count = @min(max, if (items) |names| names.len else n);
        const h: i32 = height * @as(i32, @intCast(count));
        const y = std.math.clamp(p.y - @divTrunc(height, 2), 0, @max(0, d.Dy(s.r) - h));
        const x = std.math.clamp(p.x - 55, 0, @max(0, d.Dx(s.r) - 110));
        var result = Menu{ .items = items, .rect = d.Rect(x, y, x + 110, y + h), .row = height, .start = if (items == null) @min(n - count, index -| count / 2) else 0, .count = count, .button = button };
        result.hit(p);
        return result;
    }
    pub fn hit(m: *Menu, p: d.Point) void {
        m.selected = if (d.ptinrect(p, m.rect)) m.start + @as(usize, @intCast(@divTrunc(p.y - m.rect.min.y, m.row))) else null;
    }
    pub fn draw(m: Menu, s: Image, font: *Font, index: usize) !void {
        var buf: [48]u8 = undefined;
        for (0..m.count) |i| {
            const k = i + m.start;
            const selected = m.selected == k;
            const y = m.rect.min.y + @as(i32, @intCast(i)) * m.row;
            const r = d.Rect(m.rect.min.x, y, m.rect.max.x, y + m.row);
            var row = y;
            while (row < @min(s.r.max.y, r.max.y)) : (row += 1) {
                var col = r.min.x;
                while (col < @min(s.r.max.x, r.max.x)) : (col += 1) {
                    s.put(d.Pt(col, row), if (selected) 0x006666 else 0xeaffff);
                }
            }
            const text = if (m.items) |items| items[k] else try std.fmt.bufPrint(&buf, "{c}page {d}", .{ if (index == k) @as(u8, '>') else ' ', k + 1 });
            var x = r.min.x + 4;
            var rest = text;
            while (@import("utf.zig").decode(rest)) |rune| {
                if (x >= r.max.x) break;
                rest = rest[rune.width..];
                const glyph = try font.glyph(rune.value) orelse continue;
                glyph.render(s, d.Pt(x, y + 1), r, if (selected) 0xffffffff else 0xff);
                x += glyph.advance;
            }
        }
    }
};
