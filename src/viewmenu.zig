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
        const y = std.math.clamp(p.y - @divTrunc(height, 2), s.r.min.y, @max(s.r.min.y, s.r.max.y - h));
        var width: i32 = 110;
        if (items) |labels| for (labels) |label| {
            width = @max(width, 8 +| (font.stringWidth(label) catch continue));
            if (width >= d.Dx(s.r)) break;
        };
        width = @min(width, d.Dx(s.r));
        const x = std.math.clamp(p.x - @divTrunc(width, 2), s.r.min.x, s.r.max.x - width);
        var result = Menu{ .items = items, .rect = d.Rect(x, y, x + width, y + h), .row = height, .start = if (items == null) @min(n - count, index -| count / 2) else 0, .count = count, .button = button };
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
            // Keep the distinguishing filename visible when multiple paths
            // share a prefix wider than the window.
            if (std.mem.findAny(u8, text, "/\\") != null and try font.stringWidth(text) > d.Dx(r) - 8) {
                var available = d.Dx(r) - 8 - try font.stringWidth("...");
                var start = text.len;
                while (start != 0) {
                    var pos = start - 1;
                    while (pos != 0 and text[pos] & 0xc0 == 0x80) pos -= 1;
                    available -= try font.stringWidth(text[pos..start]);
                    if (available < 0) break;
                    start = pos;
                }
                rest = text[start..];
                if (try font.glyph('.')) |dot| for (0..3) |_| {
                    dot.render(s, d.Pt(x, y + 1), r, if (selected) 0xffffffff else 0xff);
                    x += dot.advance;
                };
            }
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

test "menu rows measure full Unicode labels and clip long paths to the screen" {
    const t = std.testing;
    var font = try Font.open(t.io, t.allocator, "src/font/fixed/unicode.9x15.font");
    defer font.deinit();
    var screen = try Image.init(t.allocator, d.Rect(0, 0, 230, 100), d.XRGB32);
    defer screen.deinit();
    const name = "report λφδ 2026.txt";
    const short = Menu.open(screen, d.Pt(220, 10), 4, 0, 0, &.{name}, &font);
    try t.expectEqual(8 + try font.stringWidth(name), d.Dx(short.rect));
    try t.expectEqual(230, short.rect.max.x);
    const long = Menu.open(screen, d.Pt(100, 20), 4, 0, 0, &.{"/this/is/a/long/shared/path/report λφδ 2026.txt"}, &font);
    try t.expectEqual(230, d.Dx(long.rect));
    try long.draw(screen, &font, 0);
    try t.expectEqual(0, long.selected.?);
}
