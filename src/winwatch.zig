const std = @import("std");
const X = @import("xclient.zig");
const native = @import("builtin").os.tag == .windows;
const Window = if (native) @import("win32window.zig") else @import("xwindow.zig");
const Win = @import("winclients.zig");
const Id = if (native) usize else u32;
const Str = []const u8;
const utf = @import("utf.zig");
const d = @import("draw.zig");
const Image = @import("memdraw.zig").Image;
const Font = @import("font.zig").Font;
const regex = @import("regexp.zig");
const Item = struct {
    id: Id,
    frame: Id,
    label: Str,
    r: d.Rectangle = undefined,
    fn less(sort: bool, l: Item, r: Item) bool {
        if (!sort) return l.frame < r.frame;
        var left = l.label;
        var right = r.label;
        while (utf.decode(left)) |a| {
            const b = utf.decode(right) orelse return true;
            const x = utf.tolowerrune(a.value);
            const y = utf.tolowerrune(b.value);
            if (x != y) return x < y;
            left = left[a.width..];
            right = right[b.width..];
        }
        // The reference orders a prefix after longer matching labels.
        return false;
    }
    fn hit(items: []const Item, m: Window.Mouse) ?Id {
        for (items) |item| if (d.ptinrect(d.Pt(m.x, m.y), item.r)) return item.id;
        return null;
    }
};
fn layout(items: []Item, width: i32, height: i32, fh: i32) void {
    const rows = @max(1, @divTrunc(height - 7, fh + 3));
    const cols = @max(1, @divTrunc(@as(i32, @intCast(items.len)) + rows - 1, rows));
    const cw = @divTrunc(width - 7, cols);
    for (items, 0..) |*item, i| {
        const x = 5 + @divTrunc(@as(i32, @intCast(i)), rows) * cw;
        const y = 5 + @mod(@as(i32, @intCast(i)), rows) * (fh + 3);
        item.r = d.Rect(x, y, x + cw - 3, y + fh);
    }
}
fn render(items: []Item, im: Image, font: *Font) !void {
    im.fill(0xeaffffff);
    layout(items, d.Dx(im.r), d.Dy(im.r), font.height);
    for (items) |item| {
        const r = item.r;
        if (!d.rectinrect(r, im.r) or d.Dx(r) < 3) continue;
        var x = r.min.x;
        while (x < r.max.x) : (x += 1) {
            im.put(d.Pt(x, r.min.y), 0);
            im.put(d.Pt(x, r.max.y - 1), 0);
        }
        var y = r.min.y;
        while (y < r.max.y) : (y += 1) {
            im.put(d.Pt(r.min.x, y), 0);
            im.put(d.Pt(r.max.x - 1, y), 0);
        }
        var text = item.label;
        x = r.min.x + 2;
        while (utf.decode(text)) |rune| {
            if (x >= r.max.x) break;
            text = text[rune.width..];
            const glyph = try font.glyph(rune.value) orelse continue;
            glyph.render(im, d.Pt(x, r.min.y), r, 0xff);
            x += glyph.advance;
        }
    }
}
fn activate(w: *Window, active: u32, id: u32) !void {
    // Route EWMH activation to the manager, with XMapRaised as a fallback.
    try w.request(25, 0, &.{ w.root, 0x180000, 33 | (32 << 8), id, active, 0, 0, 0, 0, 0 }, "");
    try w.request(12, 0, &.{ id, 64, 0 }, "");
    try w.request(8, 0, &.{id}, "");
    try w.output.interface.flush();
}
pub fn run(io: std.Io, a: std.mem.Allocator, env: *const std.process.Environ.Map, args: []const [:0]const u8) !u8 {
    var sort = false;
    var titles = false;
    var fontname: Str = "/lib/font/bit/lucsans/unicode.8.font";
    var exclude: ?Str = null;
    var explicit_size = false;
    var spec = X.Rect{ .x = 0, .y = 0, .width = 240, .height = 320 };
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (arg.len < 2 or arg[0] != '-') return error.Usage;
        for (arg[1..], 2..) |c, j| switch (c) {
            's' => sort = true,
            'n' => titles = true,
            'f', 'W', 'e' => {
                const val = if (j < arg.len) arg[j..] else blk: {
                    i += 1;
                    if (i == args.len) return error.Usage;
                    break :blk args[i];
                };
                switch (c) {
                    'f' => fontname = val,
                    'e' => exclude = val,
                    else => {
                        spec = try @import("xshove.zig").geometry(val, spec);
                        explicit_size = true;
                    },
                }
                break;
            },
            else => return error.Usage,
        };
    }
    if (!native and !explicit_size) {
        const desktop = try @import("window.zig").initialSize(io, a, env);
        spec.width = desktop.w;
        spec.height = desktop.h;
    }
    var matcher = if (exclude) |s| try regex.Matcher.init(a, s, .{}) else null;
    defer if (matcher) |*m| m.deinit();
    var font = try Font.open(io, a, fontname);
    defer font.deinit();
    if (spec.width < 16 or spec.height < font.height + 10 or spec.width > 8192 or spec.height > 8192) return error.BadSize;
    var im = try Image.init(a, d.Rect(0, 0, spec.width, spec.height), d.XRGB32);
    defer im.deinit();
    var conn: if (native) void else Window = undefined;
    if (!native) try conn.openHidden(io, a, env);
    defer if (!native) conn.close();
    var w: Window = undefined;
    if (native) try w.openResizable(io, a, env, "winwatch", @intCast(spec.width), @intCast(spec.height)) else try w.open(io, a, env, "winwatch", @intCast(spec.width), @intCast(spec.height));
    defer w.close();
    if (spec.x != 0 or spec.y != 0) {
        if (native) try Win.position(w.hwnd, spec.x, spec.y) else try spec.configure(&w, w.id);
    }
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const q = if (native) Win.Query{ .a = arena.allocator() } else X.Query{ .w = &conn, .a = arena.allocator() };
    const name = if (native) 0 else try q.intern("_NET_WM_NAME");
    const active = if (native) 0 else try q.intern("_NET_ACTIVE_WINDOW");
    var pressed: ?Id = null;
    while (true) {
        _ = arena.reset(.retain_capacity);
        var items: std.ArrayList(Item) = .empty;
        const clients = try q.list(name);
        for (clients) |client| {
            const instance = client.instance orelse continue;
            if (matcher) |*m| if (try m.matches(instance)) continue;
            try items.append(q.a, .{ .id = client.id, .frame = client.frame, .label = if (titles) client.name else instance });
        }
        std.mem.sort(Item, items.items, sort, Item.less);
        try render(items.items, im, &font);
        try w.present(im);
        const refreshed = std.Io.Timestamp.now(io, .awake).toMilliseconds();
        while (true) {
            const elapsed = std.Io.Timestamp.now(io, .awake).toMilliseconds() - refreshed;
            if (elapsed >= 1000 or !try w.waitEvent(@intCast(1000 - elapsed))) break;
            switch (try w.event()) {
                .close => return 0,
                .key => |k| if (k == 'q' or k == 127) return 0,
                .expose => try w.present(im),
                .mouse => |m| {
                    const id = Item.hit(items.items, m);
                    if (m.buttons == 4 and pressed == null) pressed = id else if (m.buttons != 4) {
                        if (m.buttons == 0 and pressed != null and pressed == id) {
                            if (native) {
                                for (clients) |client| if (client.id == id.?) {
                                    client.activate();
                                    break;
                                };
                            } else try activate(&w, active, id.?);
                        }
                        pressed = null;
                    }
                    // winwatch also refreshes on mouse input, capped at 5 Hz.
                    if (std.Io.Timestamp.now(io, .awake).toMilliseconds() - refreshed >= 200) break;
                },
                .ignored => if (w.takeResize()) |dims| {
                    const frame = try Image.init(a, d.Rect(0, 0, dims.w, dims.h), d.XRGB32);
                    im.deinit();
                    im = frame;
                    break;
                },
            }
        }
    }
}
test "window list fills columns vertically and sorts label prefixes last" {
    var items = [_]Item{ .{ .id = 1, .frame = 1, .label = "a" }, .{ .id = 2, .frame = 2, .label = "AA" }, .{ .id = 3, .frame = 3, .label = "Z" } };
    std.mem.sort(Item, &items, true, Item.less);
    layout(&items, 207, 37, 12);
    try std.testing.expectEqual(2, items[0].id);
    try std.testing.expectEqual(105, items[2].r.min.x);
    try std.testing.expectEqual(20, items[1].r.min.y);
}

test "winwatch compares Unicode case-insensitive labels by rune" {
    const a = Item{ .id = 1, .frame = 1, .label = "Ωμέγα" };
    const b = Item{ .id = 2, .frame = 2, .label = "ω" };
    const c = Item{ .id = 3, .frame = 3, .label = "Ω" };
    try std.testing.expect(Item.less(true, a, b));
    try std.testing.expect(!Item.less(true, b, c) and !Item.less(true, c, b));
}
