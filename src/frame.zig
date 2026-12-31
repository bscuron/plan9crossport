// Rune-oriented text frame backed by a memory image.
const std = @import("std");
const draw = @import("draw.zig");
const Point = draw.Point;
const Rect = draw.Rectangle;
const Font = @import("font.zig").Font;
const Image = @import("memdraw.zig").Image;
const Alloc = std.mem.Allocator;
pub const Palette = struct {
    back: u32 = 0xffffffff,
    high: u32 = 0xccccffff,
    text: u32 = 0x000000ff,
    htext: u32 = 0x000000ff,
};
const Cell = struct {
    rune: u21,
    point: Point = draw.ZP,
    width: i32 = 0,
};
pub const Frame = struct {
    a: Alloc,
    font: *Font,
    r: Rect,
    entire: Rect,
    cells: std.ArrayList(Cell) = .empty,
    p0: usize = 0,
    p1: usize = 0,
    maxtab: i32,
    maxlines: usize = 0,
    nlines: usize = 0,
    end: Point,
    full: bool = false,
    // Keep both rune positions addressable in clients that edit DOS files.
    join_crlf: bool = false,
    pub fn init(a: Alloc, font: *Font, rect: Rect) !Frame {
        var f = Frame{ .a = a, .font = font, .r = rect, .entire = rect, .end = rect.min, .maxtab = @max(1, 8 * try font.runeWidth('0')) };
        try f.setRects(rect);
        return f;
    }
    pub fn deinit(f: *Frame) void {
        f.cells.deinit(f.a);
        f.* = undefined;
    }
    pub fn setRects(f: *Frame, r: Rect) !void {
        if (r.min.x > r.max.x or r.min.y > r.max.y) return error.InvalidRectangle;
        f.entire = r;
        f.r = r;
        f.r.max.y -= @mod(draw.Dy(r), f.font.height);
        f.maxlines = @intCast(@divTrunc(draw.Dy(r), f.font.height));
        try f.layout();
    }
    pub fn clear(f: *Frame) void {
        f.cells.clearRetainingCapacity();
        f.end = f.r.min;
        f.p0 = 0;
        f.p1 = 0;
        f.nlines = 0;
        f.full = false;
    }
    pub fn count(f: *const Frame) usize {
        return f.cells.items.len;
    }
    pub fn select(f: *Frame, anchor: usize, point: usize) void {
        f.p0 = @min(anchor, point, f.count());
        f.p1 = @min(@max(anchor, point), f.count());
    }
    pub fn pointOfChar(f: *const Frame, n: usize) Point {
        return if (n < f.count()) f.cells.items[n].point else f.end;
    }
    pub fn charOfPoint(f: *const Frame, pt: Point) usize {
        if (pt.y < f.r.min.y) return 0;
        const y = pt.y - @mod(pt.y - f.r.min.y, f.font.height);
        for (f.cells.items, 0..) |cell, i| {
            if (cell.point.y > y) return i;
            if (cell.point.y == y and (cell.rune == '\n' or pt.x < cell.point.x + cell.width)) {
                if (f.join_crlf and cell.rune == '\n' and i != 0 and f.cells.items[i - 1].rune == '\r') return i - 1;
                return i;
            }
        }
        return f.count();
    }
    pub fn insert(f: *Frame, index: usize, text: []const u8) !void {
        if (index > f.count()) return error.InvalidAddress;
        var added: std.ArrayList(Cell) = .empty;
        defer added.deinit(f.a);
        var rest = text;
        while (@import("utf.zig").decode(rest)) |r| {
            try added.append(f.a, .{ .rune = r.value });
            rest = rest[r.width..];
        }
        try f.cells.insertSlice(f.a, index, added.items);
        if (f.p0 >= index) f.p0 += added.items.len;
        if (f.p1 >= index) f.p1 += added.items.len;
        try f.layout();
    }
    pub fn delete(f: *Frame, start: usize, end: usize) !usize {
        if (start > end or end > f.count()) return error.InvalidAddress;
        const lines = f.nlines;
        f.cells.replaceRangeAssumeCapacity(start, end - start, &.{});
        f.p0 -= @min(f.p0, end) -| start;
        f.p1 -= @min(f.p1, end) -| start;
        try f.layout();
        return lines -| f.nlines;
    }
    fn layout(f: *Frame) !void {
        var p = f.r.min;
        const space = try f.font.runeWidth(' ');
        f.nlines = 0;
        var n: usize = 0;
        for (f.cells.items) |*cell| {
            if (p.y >= f.r.max.y) break;
            const width = switch (cell.rune) {
                '\n' => 0,
                '\r' => if (f.join_crlf and n + 1 < f.count() and f.cells.items[n + 1].rune == '\n') 0 else try f.font.runeWidth(cell.rune),
                '\t' => space,
                else => try f.font.runeWidth(cell.rune),
            };
            if (width > f.r.max.x - p.x) {
                p = draw.Pt(f.r.min.x, p.y + f.font.height);
                if (p.y >= f.r.max.y or width > draw.Dx(f.r)) break;
            }
            f.nlines = @intCast(1 + @divTrunc(p.y - f.r.min.y, f.font.height));
            cell.point = p;
            cell.width = width;
            if (cell.rune == '\n') {
                cell.width = f.r.max.x - p.x;
                p = draw.Pt(f.r.min.x, p.y + f.font.height);
            } else {
                if (cell.rune == '\t' and f.maxtab > 0) {
                    const tab = f.maxtab - @mod(p.x - f.r.min.x, f.maxtab);
                    if (tab >= space and tab <= f.r.max.x - p.x) cell.width = tab;
                }
                p.x += cell.width;
            }
            n += 1;
        }
        f.full = n < f.count() or p.y >= f.r.max.y;
        f.cells.shrinkRetainingCapacity(n);
        f.select(f.p0, f.p1);
        f.end = p;
    }
    pub fn redraw(f: *Frame, dst: Image, colors: Palette, tick: bool) !void {
        paint(dst, f.r, colors.back);
        for (f.cells.items[f.p0..f.p1]) |c| paint(dst, draw.Rpt(c.point, draw.addpt(c.point, draw.Pt(c.width, f.font.height))), colors.high);
        for (f.cells.items, 0..) |c, i| {
            if (c.rune == '\n' or c.rune == '\t' or (f.join_crlf and c.rune == '\r' and c.width == 0)) continue;
            if (try f.font.glyph(c.rune)) |g| g.render(dst, c.point, f.r, if (f.p0 <= i and i < f.p1) colors.htext else colors.text);
        }
        if (tick and f.p0 == f.p1) {
            const p = f.pointOfChar(f.p0);
            if (!draw.ptinrect(p, f.r)) return;
            const x = @max(f.r.min.x, p.x - 1);
            const right = @min(x + 3, f.r.max.x);
            const y = p.y + f.font.height;
            paint(dst, draw.Rect(x, p.y, right, @min(y, p.y + 3)), colors.text);
            paint(dst, draw.Rect(x + 1, p.y, @min(right, x + 2), y), colors.text);
            paint(dst, draw.Rect(x, @max(p.y, y - 3), right, y), colors.text);
        }
    }
};
fn paint(dst: Image, rect: Rect, color: u32) void {
    var r = rect;
    if (!draw.rectclip(&r, dst.r) or !draw.rectclip(&r, dst.clipr)) return;
    const pixel = @import("memdraw.zig").encode(dst.chan, color);
    var y = r.min.y;
    while (y < r.max.y) : (y += 1) {
        var x = r.min.x;
        while (x < r.max.x) : (x += 1) dst.put(draw.Pt(x, y), pixel);
    }
}

test "frame wraps runes, snaps tabs, clips to full rows and maps selection" {
    var font = try Font.open(std.testing.io, std.testing.allocator, "src/font/fixed/unicode.9x15.font");
    defer font.deinit();
    const rect = draw.Rect(3, 5, 48, 54);
    var frame = try Frame.init(std.testing.allocator, &font, rect);
    defer frame.deinit();
    frame.maxtab = 27;
    try frame.insert(0, "A\tλβγ\nlast\nclipped");
    try std.testing.expectEqual(3, frame.maxlines);
    try std.testing.expectEqual(11, frame.count());
    try std.testing.expect(frame.full);
    try std.testing.expectEqual(draw.Pt(30, 5), frame.pointOfChar(2));
    try std.testing.expectEqual(draw.Pt(3, 20), frame.pointOfChar(4));
    for (0..frame.count()) |i| try std.testing.expectEqual(i, frame.charOfPoint(frame.pointOfChar(i)));
    frame.select(6, 3);
    _ = try frame.delete(1, 4);
    try std.testing.expectEqual(1, frame.p0);
    try std.testing.expectEqual(3, frame.p1);
    var image = try Image.init(std.testing.allocator, rect, draw.GREY8);
    defer image.deinit();
    try frame.redraw(image, .{}, false);
    try std.testing.expect(image.pixel(draw.Pt(47, 5)) < 255);
    frame.clear();
    try frame.redraw(image, .{}, true);
    try std.testing.expectEqual(0, image.pixel(rect.min));
}
