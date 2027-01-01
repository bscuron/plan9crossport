// Native-window popup menu with libdraw's geometry and scroll tracking.
const d = @import("draw.zig");
const Font = @import("font.zig").Font;
const mem = @import("memdraw.zig");
const MenuLayout = @import("drawmenu.zig").Layout;
const Str = []const u8;
const Menu = @This();

layout: MenuLayout,
selected: ?i32,
outside: bool = false,

pub fn open(screen: mem.Image, font: *Font, names: []const Str, p: d.Point, last: i32) !Menu {
    var width: i32 = 0;
    for (names) |name| width = @max(width, try font.stringWidth(name));
    const layout = MenuLayout.init(screen.r, p, font.height, width, @intCast(names.len), last);
    return .{ .layout = layout, .selected = last - layout.offset };
}
pub fn motion(m: *Menu, p: d.Point) bool {
    const old = m.selected;
    // menuhit consumes the motion back into the text rectangle in
    // its scroll loop. menuscan selects on the following event.
    m.selected = if (m.outside) null else m.layout.select(p);
    m.outside = !d.ptinrect(p, m.layout.text);
    return m.layout.scroll(p) or m.selected != old;
}
fn item(m: Menu, screen: mem.Image, font: *Font, names: []const Str, row: i32, selected: bool) !void {
    const l = m.layout;
    const name = names[@intCast(l.offset + row)];
    const width = try font.stringWidth(name);
    var at = d.Pt(@divTrunc(l.text.min.x + l.text.max.x - width, 2), l.text.min.y + row * l.row);
    box(screen, l.item(row), if (selected) 0x448844 else 0xeaffea);
    for (name) |ch| {
        const glyph = try font.glyph(ch) orelse continue;
        glyph.render(screen, at, screen.r, if (selected) 0xeaffeaff else 0xff);
        at.x += glyph.advance;
    }
}
pub fn draw(m: Menu, screen: mem.Image, font: *Font, names: []const Str) !void {
    const l = m.layout;
    box(screen, l.box, 0x88cc88);
    box(screen, d.insetrect(l.box, 2), 0xeaffea);
    for (0..@intCast(l.shown)) |i| try m.item(screen, font, names, @intCast(i), false);
    if (l.shown != l.count) {
        const thumb = l.thumb();
        box(screen, thumb, 0x88cc88);
        box(screen, d.insetrect(thumb, 1), 0x448844);
    }
    if (m.selected) |row| try m.item(screen, font, names, row, true);
}

fn box(screen: mem.Image, area: d.Rectangle, rgb: u32) void {
    var r = area;
    if (!d.rectclip(&r, screen.r)) return;
    var y = r.min.y;
    while (y < r.max.y) : (y += 1) {
        var x = r.min.x;
        while (x < r.max.x) : (x += 1) screen.put(d.Pt(x, y), rgb);
    }
}
