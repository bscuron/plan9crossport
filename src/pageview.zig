// Interactive page operations over a native stream. Index compressed page
// boundaries and keep only the current page and display buffer decoded.
const std = @import("std");
const Io = std.Io;
const Alloc = std.mem.Allocator;
const Str = []const u8;
const d = @import("draw.zig");
const mem = @import("memdraw.zig");
const Image = mem.Image;
const Font = @import("font.zig").Font;
const Window = @import("window.zig").Window;
const View = @import("imageview.zig").View;
const Action = enum { restore, zoom, fit, rotate, upside, next, prev, reverse, discard, write, quit, shrink, jump };
const labels = [_]Str{ "orig size", "zoom in", "fit window", "rotate 90", "upside down", "next", "prev", "reverse", "discard", "write", "quit" };
const Menu = struct {
    rect: d.Rectangle,
    row: i32,
    start: usize,
    count: usize,
    button: u32,
    selected: ?usize = null,
    fn open(s: Image, p: d.Point, button: u32, index: usize, n: usize, font: *Font) Menu {
        const height = font.height + 3;
        const max: usize = @intCast(@max(1, @divTrunc(d.Dy(s.r) - 2, height)));
        const count = @min(max, if (button == 4) n else labels.len);
        const h: i32 = height * @as(i32, @intCast(count));
        const y = std.math.clamp(p.y - @divTrunc(height, 2), 0, @max(0, d.Dy(s.r) - h));
        const x = std.math.clamp(p.x - 55, 0, @max(0, d.Dx(s.r) - 110));
        var result = Menu{ .rect = d.Rect(x, y, x + 110, y + h), .row = height, .start = if (button == 4) @min(n - count, index -| count / 2) else 0, .count = count, .button = button };
        result.hit(p);
        return result;
    }
    fn hit(m: *Menu, p: d.Point) void {
        m.selected = if (d.ptinrect(p, m.rect)) m.start + @as(usize, @intCast(@divTrunc(p.y - m.rect.min.y, m.row))) else null;
    }
    fn draw(m: Menu, s: Image, font: *Font, index: usize) !void {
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
            const text = if (m.button == 4) try std.fmt.bufPrint(&buf, "{c}page {d}", .{ if (index == k) @as(u8, '>') else ' ', k + 1 }) else labels[k];
            var x = r.min.x + 4;
            for (text) |ch| {
                const glyph = try font.glyph(ch) orelse continue;
                glyph.render(s, d.Pt(x, y + 1), r, if (selected) 0xffffffff else 0xff);
                x += glyph.advance;
            }
        }
    }
};
const Pages = struct {
    offsets: std.ArrayList(usize) = .empty,
    index: usize = 0,
    fn build(p: *Pages, a: Alloc, bytes: Str) !void {
        var reader = Io.Reader.fixed(bytes);
        while (reader.bufferedLen() > 0) {
            try p.offsets.append(a, reader.seek);
            // Renderers all emit writememimage's compressed stream. Skip
            // block payloads here and decode just the page being viewed.
            const hdr = try reader.take(71);
            if (!std.mem.startsWith(u8, hdr, "compressed\n")) return error.InvalidHeader;
            var y = try std.fmt.parseInt(i32, std.mem.trim(u8, hdr[35..47], " "), 10);
            const stop = try std.fmt.parseInt(i32, std.mem.trim(u8, hdr[59..71], " "), 10);
            if (y >= stop) return error.InvalidRectangle;
            while (y < stop) {
                const block = try reader.take(24);
                const next = try std.fmt.parseInt(i32, std.mem.trim(u8, block[0..12], " "), 10);
                const len = try std.fmt.parseInt(usize, std.mem.trim(u8, block[12..], " "), 10);
                if (len == 0 or next <= y or next > stop) return error.InvalidBlock;
                try reader.discardAll(len);
                y = next;
            }
        }
    }
    fn load(p: *Pages, a: Alloc, bytes: Str) !Image {
        var reader = Io.Reader.fixed(bytes[p.offsets.items[p.index]..]);
        return mem.readmemimage(a, &reader);
    }
    fn reverse(p: *Pages) void {
        std.mem.reverse(usize, p.offsets.items);
        const n = p.offsets.items.len;
        if (p.index != 0 and p.index != n - 1) p.index = n - p.index - 1;
    }
    fn discard(p: *Pages) bool {
        _ = p.offsets.orderedRemove(p.index);
        if (p.offsets.items.len == 0) return false;
        p.index = @min(p.index, p.offsets.items.len - 1);
        return true;
    }
};
fn rotate(a: Alloc, im: Image, half: bool) !Image {
    const w = d.Dx(im.r);
    const h = d.Dy(im.r);
    const r = if (half) d.Rect(0, 0, w, h) else d.Rect(0, 0, h, w);
    const result = try Image.init(a, r, im.chan);
    for (0..@intCast(h)) |y| for (0..@intCast(w)) |x| {
        const i: i32 = @intCast(x);
        const j: i32 = @intCast(y);
        const dst = if (half) d.Pt(w - i - 1, h - j - 1) else d.Pt(h - j - 1, i);
        result.put(dst, im.pixel(d.addpt(im.r.min, d.Pt(i, j))));
    };
    return result;
}
fn save(io: Io, im: Image, base: Str, n: usize, buf: []u8) !Str {
    const stem = std.mem.sliceTo(std.fs.path.basename(base), '.');
    const label = if (stem.len == 0 or std.mem.eql(u8, stem, "-")) "page" else stem;
    var i: usize = 0;
    while (i < 1000) : (i += 1) {
        const name = if (i == 0) try std.fmt.bufPrint(buf, "{s}.{d}.bit", .{ label, n }) else try std.fmt.bufPrint(buf, "{s}.{d}.bit{d}", .{ label, n, i });
        const file = Io.Dir.cwd().createFile(io, name, .{ .exclusive = true }) catch |err| switch (err) {
            error.PathAlreadyExists => continue,
            else => return err,
        };
        defer file.close(io);
        var bytes: [8192]u8 = undefined;
        var writer = file.writerStreaming(io, &bytes);
        try mem.writememimage(im, &writer.interface);
        try writer.interface.flush();
        return name;
    }
    return error.PathAlreadyExists;
}
pub fn run(io: Io, a: Alloc, env: *const std.process.Environ.Map, title: Str, bytes: Str, args: []const [:0]const u8) !void {
    if (bytes.len == 0) return;
    var pages = Pages{};
    defer pages.offsets.deinit(a);
    try pages.build(a, bytes);
    var im = try pages.load(a, bytes);
    defer im.deinit();
    var font = try Font.open(io, a, "*default*");
    defer font.deinit();
    var win: Window = undefined;
    const width = std.math.clamp(d.Dx(im.r) +| 14, 240, 960);
    const height = std.math.clamp(d.Dy(im.r) +| 14, 240, 740);
    try win.openResizable(io, a, env, title, @intCast(width), @intCast(height));
    defer win.close();
    var screen = try Image.init(a, d.Rect(0, 0, width, height), d.XRGB32);
    defer screen.deinit();
    var view = View{};
    view.fit(screen, im);
    var menu: ?Menu = null;
    var number: usize = 0;
    var dirty = true;
    var primary: u32 = 0;
    var buttons: u32 = 0;
    while (true) {
        if (dirty) {
            view.draw(screen, im);
            if (menu) |m| try m.draw(screen, &font, pages.index);
            try win.present(screen);
            dirty = false;
        }
        const n = pages.offsets.items.len;
        var target: ?usize = null;
        var action: ?Action = null;
        switch (try win.event()) {
            .close => return,
            .expose => try win.present(screen),
            .ignored => if (win.takeResize()) |dims| {
                const next = try Image.init(a, d.Rect(0, 0, dims.w, dims.h), d.XRGB32);
                screen.deinit();
                screen = next;
                view.fit(screen, im);
                menu = null;
                dirty = true;
            },
            .key => |k| {
                if (k >= '0' and k <= '9') {
                    number = number *| 10 +| (k - '0');
                    continue;
                }
                action = switch (k) {
                    'q', 127, 4 => .quit,
                    'r' => .reverse,
                    'u' => .upside,
                    'd' => .discard,
                    'w' => .write,
                    'f', 27 => .fit,
                    '+', '=' => .zoom,
                    '_' => .shrink,
                    10 => if (number == 0) .next else .jump,
                    ' ', 'n', 0xf012, 0xf013, 0x80 => .next,
                    '-', 'p', 8, 0xf011, 0xf00f, 0xf00e => .prev,
                    else => null,
                };
                if (action == .jump and number <= n) target = number - 1;
                number = 0;
            },
            .mouse => |m| {
                if (m.buttons & 1 == 0) primary = 0 else if (primary == 0) primary = m.primary;
                const was = buttons;
                buttons = (m.buttons & ~@as(u32, 1)) | primary;
                const p = d.Pt(m.x, m.y);
                if (menu) |*popup| {
                    const total = if (popup.button == 4) n else labels.len;
                    if (buttons & 8 != 0) popup.start -|= 1;
                    if (buttons & 16 != 0) popup.start = @min(total - popup.count, popup.start + 1);
                    popup.hit(p);
                    if (buttons & 7 != popup.button) {
                        if (buttons == 0) if (popup.selected) |i| {
                            if (popup.button == 4) {
                                target = i;
                                action = .jump;
                            } else action = @fromBackingInt(@intCast(i));
                        };
                        menu = null;
                    }
                    dirty = true;
                } else if (was == 0 and (buttons == 2 or buttons == 4)) {
                    menu = Menu.open(screen, p, buttons, pages.index, n, &font);
                    dirty = true;
                } else if (buttons == 1) {
                    if (view.last) |last| view.offset = d.addpt(view.offset, d.subpt(p, last));
                    view.last = p;
                    dirty = true;
                } else {
                    view.last = null;
                    if (buttons & 8 != 0) action = .prev;
                    if (buttons & 16 != 0) action = .next;
                }
            },
        }
        const act = action orelse continue;
        dirty = true;
        switch (act) {
            .quit => return,
            .restore => target = pages.index,
            .fit => view.fit(screen, im),
            .zoom => view.factor = @min(512, view.factor * 2),
            .shrink => view.factor = @max(1, @divTrunc(view.factor, 2)),
            .rotate, .upside => {
                const next = try rotate(a, im, act == .upside);
                im.deinit();
                im = next;
            },
            .write => {
                var buf: [512]u8 = undefined;
                const base = if (args.len == 0) title else args[args.len - 1];
                const label = save(io, im, base, pages.index + 1, &buf) catch |err| @errorName(err);
                try win.label(label);
            },
            .next => if (pages.index + 1 < n) {
                target = pages.index + 1;
            },
            .prev => if (pages.index > 0) {
                target = pages.index - 1;
            },
            .jump => {},
            .reverse => {
                pages.reverse();
                target = pages.index;
            },
            .discard => {
                if (!pages.discard()) return;
                target = pages.index;
            },
        }
        if (target) |i| {
            pages.index = i;
            const next = try pages.load(a, bytes);
            im.deinit();
            im = next;
            if (act == .restore) view = .{} else view.fit(screen, im);
            try win.label(title);
        }
    }
}
test "rotate a nonzero-origin bitmap and reverse or discard page offsets" {
    const t = std.testing;
    var im = try Image.init(t.allocator, d.Rect(-3, 4, -1, 5), d.RGB24);
    defer im.deinit();
    im.put(im.r.min, 0xff0000);
    var rotated = try rotate(t.allocator, im, false);
    defer rotated.deinit();
    try t.expectEqual(1, d.Dx(rotated.r));
    try t.expectEqual(0xff0000, rotated.pixel(d.Pt(0, 0)));
    var half = try rotate(t.allocator, im, true);
    defer half.deinit();
    try t.expectEqual(0xff0000, half.pixel(d.Pt(1, 0)));
    var pages = Pages{};
    defer pages.offsets.deinit(t.allocator);
    try pages.offsets.appendSlice(t.allocator, &.{ 10, 20, 30 });
    pages.reverse();
    try t.expectEqual(30, pages.offsets.items[pages.index]);
    try t.expect(pages.discard());
    try t.expectEqual(20, pages.offsets.items[pages.index]);
}

test "index compressed blocks without decoding preceding pages" {
    const t = std.testing;
    var stream = Io.Writer.Allocating.init(t.allocator);
    defer stream.deinit();
    var im = try Image.init(t.allocator, d.Rect(-1, -2, 8, 25), d.RGBA32);
    defer im.deinit();
    try mem.writememimage(im, &stream.writer);
    im.fill(0xff0000ff);
    try mem.writememimage(im, &stream.writer);
    var p = Pages{};
    defer p.offsets.deinit(t.allocator);
    try p.build(t.allocator, stream.written());
    try t.expectEqual(2, p.offsets.items.len);
    p.index = 1;
    var result = try p.load(t.allocator, stream.written());
    defer result.deinit();
    try t.expectEqual(0xff0000ff, result.rgba(result.r.min));
}
