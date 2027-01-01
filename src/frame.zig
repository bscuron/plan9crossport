// Rune-oriented text frame backed by a memory image.
const std = @import("std");
const Window = @import("window.zig").Window;
const draw = @import("draw.zig");
const Point = draw.Point;
const Rect = draw.Rectangle;
const Font = @import("font.zig").Font;
const Image = @import("memdraw.zig").Image;
const Alloc = std.mem.Allocator;
pub const Scroll = struct {
    call: *const fn (*Frame, i32, ?*anyopaque) anyerror!void,
    context: ?*anyopaque = null,
};
pub const Sweep = struct {
    start: usize,
    end: usize,
    color: u32,
};
pub const Palette = struct {
    // A temporary execute or look sweep overlays the primary selection.
    sweep: ?Sweep = null,
    tick_margin: bool = false,
    tick_scale: i32 = 1,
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
    // Includes clipped text on soft wraps. See lastLineFull for libframe semantics.
    full: bool = false,
    modified: bool = false,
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
    /// Start with a pressed button. Preserve the anchor when the selected
    /// range reverses and stop on release or the start of a button chord.
    /// The renderer presents the frame with redraw(*Frame). A scroll hook
    /// adjusts frame contents and selection, and receives zero after selection.
    pub fn trackSelection(f: *Frame, source: anytype, mouse: *Window.Mouse, renderer: anytype, scroll: ?Scroll) !void {
        const buttons = mouse.buttons;
        if (buttons == 0) return;
        var anchor = f.charOfPoint(draw.Pt(mouse.x, mouse.y));
        var target = anchor;
        f.modified = false;
        f.select(anchor, anchor);
        while (mouse.buttons == buttons) {
            const pt = draw.Pt(mouse.x, mouse.y);
            const lines = if (scroll == null) 0 else f.scrollLines(pt);
            if (lines != 0) {
                try scroll.?.call(f, lines, scroll.?.context);
                // From a caret, anchor the new range at the end in the
                // direction of scrolling. Otherwise preserve drag direction.
                anchor = if (target < anchor or (target == anchor and lines > 0)) f.p1 else f.p0;
            }
            target = f.charOfPoint(pt);
            f.select(anchor, target);
            f.modified = false;
            if (lines != 0) try scroll.?.call(f, 0, scroll.?.context);
            try renderer.redraw(f);
            // Continue auto-scrolling while the pointer is stationary.
            while (lines == 0 or try source.waitEvent(50)) {
                switch (try source.event()) {
                    .mouse => |m| {
                        mouse.* = m;
                        break;
                    },
                    .expose => try renderer.redraw(f),
                    .close => return error.WindowClosed,
                    else => {},
                }
            }
        }
    }
    pub fn scrollLines(f: *const Frame, pt: Point) i32 {
        if (pt.y < f.r.min.y) return -@divTrunc(f.r.min.y - pt.y, f.font.height) - 1;
        if (pt.y > f.r.max.y) return @divTrunc(pt.y - f.r.max.y, f.font.height) + 1;
        return 0;
    }
    /// Paint the background of a selection, including the unused width
    /// of wrapped lines. Both points are positions returned by pointOfChar.
    pub fn paintSelection(f: *const Frame, dst: Image, start: Point, end: Point, color: u32) void {
        if (start.y >= f.r.max.y or start.y > end.y) return;
        const height = f.font.height;
        if (start.y == end.y) {
            if (start.x < end.x) paint(dst, draw.Rect(start.x, start.y, end.x, end.y + height), color);
            return;
        }
        paint(dst, draw.Rect(@min(start.x, f.r.max.x - 1), start.y, f.r.max.x, start.y + height), color);
        if (end.y > start.y + height) paint(dst, draw.Rect(f.r.min.x, start.y + height, f.r.max.x, end.y), color);
        if (end.x > f.r.min.x and end.y < f.r.max.y) paint(dst, draw.Rect(f.r.min.x, end.y, end.x, end.y + height), color);
    }
    /// libframe's lastlinefull is set when the visible text advances
    /// past the last row. Rejected runes leave it unchanged.
    pub fn lastLineFull(f: *const Frame) bool {
        return f.count() != 0 and f.end.y >= f.r.max.y;
    }
    pub fn pointOfChar(f: *const Frame, n: usize) Point {
        return if (n < f.count()) f.cells.items[n].point else f.end;
    }
    pub fn charOfPoint(f: *const Frame, pt: Point) usize {
        // _frgrid rounds toward the first row on either side of its top.
        const y = @as(i64, pt.y) - @rem(@as(i64, pt.y) - f.r.min.y, f.font.height);
        const x = @min(pt.x, f.r.max.x);
        for (f.cells.items, 0..) |cell, i| {
            if (cell.point.y > y) return i;
            if (cell.point.y == y and (cell.rune == '\n' or x < cell.point.x + cell.width)) {
                if (f.join_crlf and cell.rune == '\n' and i != 0 and f.cells.items[i - 1].rune == '\r') return i - 1;
                return i;
            }
        }
        return f.count();
    }
    pub fn insert(f: *Frame, index: usize, text: []const u8) !void {
        if (index > f.count() or text.len == 0) return;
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
        f.modified = true;
    }
    pub fn delete(f: *Frame, start: usize, limit: usize) !usize {
        if (start >= f.count() or start == limit) return 0;
        if (start > limit) return error.InvalidAddress;
        const end = @min(limit, f.count());
        const lines = f.nlines;
        f.cells.replaceRangeAssumeCapacity(start, end - start, &.{});
        f.p0 -= @min(f.p0, end) -| start;
        f.p1 -= @min(f.p1, end) -| start;
        try f.layout();
        f.modified = true;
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
                // A rejected rune cannot advance frptofchar(nchars).
                if (p.y + f.font.height >= f.r.max.y or width > draw.Dx(f.r)) break;
                p = draw.Pt(f.r.min.x, p.y + f.font.height);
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
    fn paintRange(f: *const Frame, dst: Image, first: usize, limit: usize, color: u32) void {
        if (first >= limit) return;
        var end = f.pointOfChar(limit);
        // frdrawsel0 fills the unused end of a wrapped line only when
        // the final selected box is plain text. A tab keeps its own width.
        if (limit <= f.count()) {
            const last = f.cells.items[limit - 1];
            if (last.rune == '\t') end = draw.Pt(last.point.x + last.width, last.point.y);
        }
        var start = f.pointOfChar(first);
        // frdrawsel0 clips a newline to the remaining width. At the
        // right edge that is zero, so skip frselectpaint's one-pixel
        // marker and begin painting on the following row.
        if (start.x == f.r.max.x and start.y < end.y)
            start = draw.Pt(f.r.min.x, start.y + f.font.height);
        f.paintSelection(dst, start, end, color);
    }
    pub fn redraw(f: *Frame, dst: Image, colors: Palette, tick: bool) !void {
        paint(dst, f.r, colors.back);
        f.paintRange(dst, f.p0, f.p1, colors.high);
        if (colors.sweep) |s| f.paintRange(dst, s.start, s.end, s.color);
        for (f.cells.items, 0..) |c, i| {
            if (c.rune == '\n' or c.rune == '\t' or (f.join_crlf and c.rune == '\r' and c.width == 0)) continue;
            const swept = if (colors.sweep) |s| s.start <= i and i < s.end else false;
            const ink = if (swept) 0xffffffff else if (f.p0 <= i and i < f.p1) colors.htext else colors.text;
            if (try f.font.glyph(c.rune)) |g| g.render(dst, c.point, f.r, ink);
        }
        // Acme xselect replaces the normal tick with one at the
        // temporary point, even over a nonempty primary selection.
        const caret: ?usize = if (colors.sweep) |s|
            (if (s.start == s.end) s.start else null)
        else if (tick and f.p0 == f.p1) f.p0 else null;
        if (caret) |at| {
            const p = f.pointOfChar(at);
            if (!draw.ptinrect(p, f.r)) return;
            const scale = @max(1, colors.tick_scale);
            const size = 3 * scale;
            const x = if (colors.tick_margin) p.x - scale else @max(f.r.min.x, p.x - scale);
            const right = @min(x + size, f.r.max.x);
            const y = p.y + f.font.height;
            // libframe copies an opaque caret image. Glyphs underneath it
            // must not bleed into the gaps beside the vertical stem.
            paint(dst, draw.Rect(x, p.y, right, y), colors.back);
            paint(dst, draw.Rect(x, p.y, right, @min(y, p.y + size)), colors.text);
            paint(dst, draw.Rect(x + scale, p.y, @min(right, x + 2 * scale), y), colors.text);
            paint(dst, draw.Rect(x, @max(p.y, y - size), right, y), colors.text);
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

test "frdrawsel0 clips selected newlines to the available margin" {
    const t = std.testing;
    var font = try Font.open(t.io, t.allocator, "src/font/fixed/unicode.9x15.font");
    defer font.deinit();
    const rect = draw.Rect(3, 5, 30, 35);
    var frame = try Frame.init(t.allocator, &font, rect);
    defer frame.deinit();
    var image = try Image.init(t.allocator, rect, draw.XRGB32);
    defer image.deinit();
    for ([_][]const u8{ "   \n ", "  \n " }, [_]bool{ true, false }) |text, full| {
        frame.clear();
        try frame.insert(0, text);
        const newline = text.len - 2;
        frame.select(newline, text.len);
        for ([_]?u32{ null, 0xaa0000ff, 0x006600ff }) |color| {
            const sweep: ?Sweep = if (color) |c| .{ .start = newline, .end = text.len, .color = c } else null;
            try frame.redraw(image, .{ .sweep = sweep }, false);
            const highlight = (color orelse 0xccccffff) >> 8;
            try t.expectEqual(if (full) 0xffffff else highlight, image.pixel(draw.Pt(29, 5)));
            try t.expectEqual(highlight, image.pixel(draw.Pt(3, 20)));
        }
    }
}

test "frdrawsel0 leaves the wrapped margin clear after a final selected tab" {
    const t = std.testing;
    var font = try Font.open(t.io, t.allocator, "src/font/fixed/unicode.9x15.font");
    defer font.deinit();
    const rect = draw.Rect(0, 0, 33, 30);
    var frame = try Frame.init(t.allocator, &font, rect);
    defer frame.deinit();
    var image = try Image.init(t.allocator, rect, draw.XRGB32);
    defer image.deinit();
    for ([_][]const u8{ "  \t ", "    " }, [_]u32{ 0xffffff, 0xccccff }) |text, margin| {
        frame.clear();
        try frame.insert(0, text);
        try t.expectEqual(draw.Pt(0, 15), frame.pointOfChar(3));
        frame.select(2, 3);
        try frame.redraw(image, .{}, true);
        try t.expectEqual(0xccccff, image.pixel(draw.Pt(26, 1)));
        try t.expectEqual(margin, image.pixel(draw.Pt(27, 1)));
        frame.select(2, 4);
        try frame.redraw(image, .{}, true);
        try t.expectEqual(0xccccff, image.pixel(draw.Pt(27, 1)));
    }
}

test "Acme empty command and lookup sweeps temporarily draw a tick over the selection" {
    const t = std.testing;
    var font = try Font.open(t.io, t.allocator, "src/font/fixed/unicode.9x15.font");
    defer font.deinit();
    const rect = draw.Rect(0, 0, 90, 15);
    var frame = try Frame.init(t.allocator, &font, rect);
    defer frame.deinit();
    try frame.insert(0, "      ");
    frame.select(0, 6);
    var image = try Image.init(t.allocator, rect, draw.XRGB32);
    defer image.deinit();
    const p = frame.pointOfChar(3);
    for ([_]u32{ 0xaa0000ff, 0x006600ff }) |color| {
        for ([_]usize{ 3, 5, 3 }) |end| {
            try frame.redraw(image, .{ .sweep = .{ .start = 3, .end = end, .color = color } }, false);
            try t.expectEqual(if (end == 3) @as(u32, 0) else color >> 8, image.pixel(p));
        }
        try frame.redraw(image, .{}, true);
        try t.expectEqual(0xccccff, image.pixel(p));
    }
}

test "drag through anchor, scroll above frame, then stop at chord" {
    const Controller = struct {
        pending: []const Window.Event,
        frames: usize = 0,
        scrolls: usize = 0,
        fn event(self: *@This()) !Window.Event {
            const e = self.pending[0];
            self.pending = self.pending[1..];
            return e;
        }
        fn waitEvent(self: *@This(), _: i32) !bool {
            return self.scrolls > 1;
        }
        fn scroll(f: *Frame, lines: i32, context: ?*anyopaque) !void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            if (lines == 0) return;
            try std.testing.expectEqual(-2, lines);
            try f.insert(0, "q");
            self.scrolls += 1;
        }
        fn redraw(self: *@This(), f: *Frame) !void {
            const expected = [_][2]usize{ .{ 3, 3 }, .{ 3, 5 }, .{ 1, 3 }, .{ 0, 4 }, .{ 0, 5 } };
            try std.testing.expectEqual(expected[self.frames], [2]usize{ f.p0, f.p1 });
            self.frames += 1;
        }
    };
    var events = Controller{ .pending = &.{
        .{ .mouse = .{ .x = 45, .y = 0, .buttons = 1, .time = 1 } },
        .{ .mouse = .{ .x = 9, .y = 0, .buttons = 1, .time = 2 } },
        .{ .mouse = .{ .x = 9, .y = -16, .buttons = 1, .time = 3 } },
        .{ .mouse = .{ .x = 9, .y = -16, .buttons = 5, .time = 4 } },
    } };
    var font = try Font.open(std.testing.io, std.testing.allocator, "src/font/fixed/unicode.9x15.font");
    defer font.deinit();
    var f = try Frame.init(std.testing.allocator, &font, draw.Rect(0, 0, 120, 45));
    defer f.deinit();
    try f.insert(0, "abcdef");
    var mouse = Window.Mouse{ .x = 27, .y = 0, .buttons = 1, .time = 0 };
    try f.trackSelection(&events, &mouse, &events, .{ .call = Controller.scroll, .context = &events });
    try std.testing.expectEqual(5, events.frames);
    try std.testing.expectEqual(5, mouse.buttons);
}

test "frcharofpt rounds rows above and below a nonzero frame origin" {
    var font = try Font.open(std.testing.io, std.testing.allocator, "src/font/fixed/unicode.9x15.font");
    defer font.deinit();
    var f = try Frame.init(std.testing.allocator, &font, draw.Rect(3, 5, 48, 54));
    defer f.deinit();
    f.maxtab = 27;
    try f.insert(0, "ab\tcdx\npq");

    // frcharofpt from plan9port with fixed 9x15 metrics.
    const xs = [_]i32{ -5, 3, 11, 12, 21, 29, 30, 39, 48, 70 };
    const first = [10]usize{ 0, 0, 0, 1, 2, 2, 3, 4, 5, 5 };
    const cases = [_]struct { i32, [10]usize }{
        .{ -10, @splat(0) },
        .{ -9, first },
        .{ 4, first },
        .{ 19, first },
        .{ 20, .{ 5, 5, 5, 6, 6, 6, 6, 6, 6, 6 } },
        .{ 35, .{ 7, 7, 7, 8, 9, 9, 9, 9, 9, 9 } },
        .{ 50, @splat(9) },
    };
    for (cases) |case| for (xs, case[1]) |x, want|
        try std.testing.expectEqual(want, f.charOfPoint(draw.Pt(x, case[0])));
}

test "frselect scroll from caret and edits past visible text" {
    const Controller = struct {
        buttons: u32 = 1,
        fn event(self: *@This()) !Window.Event {
            defer self.buttons = 0;
            return .{ .mouse = .{ .x = 39, .y = 51, .buttons = @intCast(self.buttons), .time = 1 } };
        }
        fn waitEvent(_: *@This(), _: i32) !bool {
            return true;
        }
        fn scroll(f: *Frame, lines: i32, _: ?*anyopaque) !void {
            try std.testing.expect(!f.modified);
            if (lines == 0) {
                try std.testing.expectEqual([2]usize{ 4, 9 }, [2]usize{ f.p0, f.p1 });
                return;
            }
            try std.testing.expectEqual(1, lines);
            try std.testing.expectEqual([2]usize{ 1, 1 }, [2]usize{ f.p0, f.p1 });
            f.select(2, 4);
            f.modified = true;
        }
        fn redraw(_: *@This(), f: *Frame) !void {
            try std.testing.expect(!f.modified);
        }
    };
    var font = try Font.open(std.testing.io, std.testing.allocator, "src/font/fixed/unicode.9x15.font");
    defer font.deinit();
    var f = try Frame.init(std.testing.allocator, &font, draw.Rect(3, 5, 48, 54));
    defer f.deinit();
    f.maxtab = 27;
    try f.insert(0, "ab\tcdx\npq");
    try std.testing.expect(f.modified);
    var events = Controller{};
    var mouse = Window.Mouse{ .x = 12, .y = 5, .buttons = 1, .time = 0 };
    try f.trackSelection(&events, &mouse, &events, .{ .call = Controller.scroll, .context = null });
    try f.insert(99, "x");
    try f.insert(1, "");
    try std.testing.expectEqual(0, try f.delete(99, 100));
    try std.testing.expectEqual(0, try f.delete(2, 2));
    try std.testing.expect(!f.modified);
    try std.testing.expectEqual([2]usize{ 4, 9 }, [2]usize{ f.p0, f.p1 });
    f.select(1, 8);
    try std.testing.expectEqual(2, try f.delete(3, 100));
    try std.testing.expect(f.modified);
    try std.testing.expectEqual([2]usize{ 1, 3 }, [2]usize{ f.p0, f.p1 });
    try std.testing.expectEqual(draw.Pt(30, 5), f.end);
    try f.insert(1, "xy");
    try std.testing.expectEqual([2]usize{ 3, 5 }, [2]usize{ f.p0, f.p1 });
    try std.testing.expectEqual(draw.Pt(48, 5), f.end);
}

test "frptofchar keeps the caret on the last visible row after a clipped soft wrap" {
    var font = try Font.open(std.testing.io, std.testing.allocator, "src/font/fixed/unicode.9x15.font");
    defer font.deinit();
    // plan9port frinsert with two rows and a three-column tab stop.
    const cases = [_]struct { width: i32, text: []const u8, points: []const Point, lastlinefull: bool }{
        .{
            .width = 9,
            .text = "\t\t\t\t",
            .points = &.{ draw.Pt(3, 5), draw.Pt(3, 20), draw.Pt(12, 20) },
            .lastlinefull = false,
        },
        .{
            .width = 18,
            .text = "ab\tcdef",
            .points = &.{ draw.Pt(3, 5), draw.Pt(12, 5), draw.Pt(3, 20), draw.Pt(12, 20), draw.Pt(21, 20) },
            .lastlinefull = false,
        },
        .{
            .width = 18,
            .text = "ab\t\ncdef",
            .points = &.{ draw.Pt(3, 5), draw.Pt(12, 5), draw.Pt(3, 20), draw.Pt(12, 20), draw.Pt(3, 35) },
            .lastlinefull = true,
        },
        .{
            .width = 30,
            .text = "a\t\tbc",
            .points = &.{ draw.Pt(3, 5), draw.Pt(12, 5), draw.Pt(3, 20), draw.Pt(30, 20) },
            .lastlinefull = false,
        },
    };
    for (cases) |case| {
        var f = try Frame.init(std.testing.allocator, &font, draw.Rect(3, 5, 3 + case.width, 35));
        defer f.deinit();
        f.maxtab = 27;
        try f.insert(0, case.text);
        try std.testing.expect(f.full);
        try std.testing.expectEqual(case.lastlinefull, f.lastLineFull());
        try std.testing.expectEqual(2, f.nlines);
        try std.testing.expectEqual(case.points.len - 1, f.count());
        for (case.points, 0..) |pt, i| try std.testing.expectEqual(pt, f.pointOfChar(i));
    }
}
