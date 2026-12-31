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
const Action = enum { restore, zoom, fit, rotate, upside, next, prev, reverse, discard, write, quit, copy, shrink, jump, grow };
const labels = [_]Str{ "orig size", "zoom in", "fit window", "rotate 90", "upside down", "next", "prev", "reverse", "discard", "write", "quit", "zerox" };
const Menu = @import("viewmenu.zig").Menu;
const Selection = struct {
    start: ?d.Point = null,
    end: d.Point = d.ZP,
    fn rect(s: Selection, bounds: d.Rectangle) ?d.Rectangle {
        var r = d.canonrect(d.Rpt(s.start orelse return null, s.end));
        if (!d.rectclip(&r, bounds) or d.Dx(r) <= 0 or d.Dy(r) <= 0) return null;
        return r;
    }
    fn outline(s: Selection, screen: Image) void {
        const r = s.rect(screen.r) orelse return;
        const inner = d.insetrect(r, 1);
        var y = r.min.y;
        while (y < r.max.y) : (y += 1) {
            var x = r.min.x;
            while (x < r.max.x) : (x += 1) {
                const p = d.Pt(x, y);
                if (!d.ptinrect(p, inner)) screen.put(p, screen.pixel(p) ^ 0xffffff);
            }
        }
    }
    fn scale(n: i32, factor: i32) i32 {
        return @intCast(@min(std.math.maxInt(i32), @divTrunc(@as(i64, n) * factor + 7, 8)));
    }
    fn apply(s: Selection, v: *View, screen: d.Rectangle, image: d.Rectangle) void {
        var r = s.rect(screen) orelse return;
        const center = d.divpt(screen.max, 2);
        const c = d.addpt(center, v.offset);
        const half = d.divpt(d.Pt(d.Dx(image), d.Dy(image)), 2);
        const bounds = d.Rect(c.x -| scale(half.x, v.factor), c.y -| scale(half.y, v.factor), c.x +| scale(d.Dx(image) - half.x, v.factor), c.y +| scale(d.Dy(image) - half.y, v.factor));
        if (!d.rectclip(&r, bounds) or d.Dx(r) <= 0 or d.Dy(r) <= 0) return;
        const k = @min(512, @min(@divTrunc(d.Dx(screen) * v.factor, d.Dx(r)), @divTrunc(d.Dy(screen) * v.factor, d.Dy(r))));
        const delta = d.subpt(c, d.divpt(d.addpt(r.min, r.max), 2));
        v.offset = d.Pt(recenter(delta.x, k, v.factor), recenter(delta.y, k, v.factor));
        v.factor = k;
    }
    fn recenter(n: i32, k: i32, old: i32) i32 {
        return @intCast(std.math.clamp(@divTrunc(@as(i64, n) * k, old), -0x3fffffff, 0x3fffffff));
    }
};
fn reap(io: Io, proc: std.process.Child) Io.Cancelable!void {
    var child = proc;
    _ = child.wait(io) catch {};
}
fn zerox(io: Io, a: Alloc, env: *const std.process.Environ.Map, im: Image, children: *Io.Group) !void {
    const bin = try std.process.executableDirPathAlloc(io, a);
    defer a.free(bin);
    const nine = try std.fs.path.join(a, &.{ bin, if (@import("builtin").os.tag == .windows) "9.exe" else "9" });
    defer a.free(nine);
    var child = try std.process.spawn(io, .{ .argv = &.{ nine, "page", "-R" }, .environ_map = env, .stdin = .pipe, .stdout = .ignore });
    errdefer child.kill(io);
    var buf: [8192]u8 = undefined;
    var out = child.stdin.?.writerStreaming(io, &buf);
    try mem.writememimage(im, &out.interface);
    try out.interface.flush();
    child.stdin.?.close(io);
    child.stdin = null;
    try children.concurrent(io, reap, .{ io, child });
}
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
    var children: Io.Group = .init;
    defer children.await(io) catch {};
    var selection: ?Selection = null;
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
            if (selection) |sel| sel.outline(screen);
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
                selection = null;
                dirty = true;
            },
            .key => |k| {
                selection = null;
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
                    '+', '=' => .grow,
                    'z' => .zoom,
                    'x' => .copy,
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
                if (selection) |*sel| {
                    sel.end = p;
                    if (buttons == 2) {
                        if (sel.start == null) sel.start = p;
                    } else if (buttons != 0 or sel.start != null) {
                        if (buttons == 0) sel.apply(&view, screen.r, im.r);
                        selection = null;
                    }
                    dirty = true;
                } else if (menu) |*popup| {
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
                    menu = Menu.open(screen, p, buttons, pages.index, n, if (buttons == 4) null else &labels, &font);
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
            .copy => zerox(io, a, env, im, &children) catch |err| try win.label(@errorName(err)),
            .zoom => selection = .{},
            .grow => view.factor = @min(512, view.factor * 2),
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

test "rectangle zoom centers a clipped, reversed drag on a panned image" {
    const t = std.testing;
    var view = View{ .offset = d.Pt(10, 0) };
    const sel = Selection{ .start = d.Pt(60, 50), .end = d.Pt(0, 0) };
    sel.apply(&view, d.Rect(0, 0, 100, 100), d.Rect(-5, -5, 95, 95));
    try t.expectEqual(16, view.factor);
    try t.expectEqual(d.Pt(50, 50), view.offset);
    const outside = Selection{ .start = d.Pt(-20, -20), .end = d.Pt(-10, -10) };
    outside.apply(&view, d.Rect(0, 0, 100, 100), d.Rect(-5, -5, 95, 95));
    try t.expectEqual(16, view.factor);
}
