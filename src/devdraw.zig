// Window system requests are big endian. Their embedded draw commands use
// the little-endian Plan 9 draw device format.
const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const Alloc = std.mem.Allocator;
const draw = @import("draw.zig");
const mem = @import("memdraw.zig");
const Image = mem.Image;
const layer = @import("memlayer.zig");
const Stack = struct { base: u32, state: layer.Screen, released: bool = false };
const View = struct { screen: u32, window: *layer.Layer };
const Rect = draw.Rectangle;
const Point = draw.Point;

fn number(r: *Io.Reader) !u32 {
    return r.takeInt(u32, .little);
}
fn point(r: *Io.Reader) !Point {
    const x = try r.takeInt(i32, .little);
    const y = try r.takeInt(i32, .little);
    if (x < -0x10000000 or x > 0x10000000 or y < -0x10000000 or y > 0x10000000) return error.InvalidPoint;
    return draw.Pt(x, y);
}
fn rectangle(r: *Io.Reader) !Rect {
    const min = try point(r);
    return draw.Rpt(min, try point(r));
}
fn clipRect(r: *Io.Reader) !Rect {
    const a = try r.takeInt(i32, .little);
    const b = try r.takeInt(i32, .little);
    const c = try r.takeInt(i32, .little);
    const d = try r.takeInt(i32, .little);
    return draw.Rect(a, b, c, d);
}
fn imageRect(r: Rect) !void {
    if (draw.Dx(r) <= 0 or draw.Dy(r) <= 0 or @as(i64, draw.Dx(r)) * draw.Dy(r) > 64 * 1024 * 1024) return error.InvalidRectangle;
}
fn string(r: *Io.Reader) !Str {
    const n = try r.takeInt(u32, .big);
    return r.take(n);
}
fn putString(out: *Io.Writer, s: Str) !void {
    try out.writeInt(u32, @intCast(s.len), .big);
    try out.writeAll(s);
}
fn copyPixels(dst: Image, src: Image, r: Rect) void {
    var y = r.min.y;
    while (y < r.max.y) : (y += 1) {
        var x = r.min.x;
        while (x < r.max.x) : (x += 1) {
            const p = draw.Pt(x, y);
            dst.put(p, src.pixel(p));
        }
    }
}
fn coord(r: *Io.Reader, previous: i32) !i32 {
    const low = try r.takeByte();
    if (low & 128 == 0) return previous + @as(i32, @as(i7, @bitCast(@as(u7, @truncate(low)))));
    const high = try r.takeInt(u16, .little);
    return @as(i23, @bitCast((@as(u23, high) << 7) | (low & 127)));
}

pub const Device = struct {
    a: Alloc,
    images: std.AutoHashMapUnmanaged(u32, Image) = .empty,
    views: std.AutoHashMapUnmanaged(u32, View) = .empty,
    flush: bool = false,
    screens: std.AutoHashMapUnmanaged(u32, Stack) = .empty,
    pending: std.ArrayList(u8) = .empty,
    snarf: std.ArrayList(u8) = .empty,
    native_pasteboard: bool = false,
    win_owner: ?std.os.windows.HWND = null,
    op: mem.Op = .SoverD,
    fonts: std.AutoHashMapUnmanaged(u32, Font) = .empty,
    const Char = struct { rect: Rect = draw.ZR, left: i8 = 0, width: u8 = 0 };
    const Font = struct {
        ascent: u8,
        chars: []Char,
        fn get(f: Font, index: u16) !*Char {
            if (index >= f.chars.len) return error.BadCharacter;
            return &f.chars[index];
        }
    };
    fn removeFont(d: *Device, id: u32) void {
        if (d.fonts.fetchRemove(id)) |entry| d.a.free(entry.value.chars);
    }
    fn initFont(d: *Device, r: *Io.Reader) !void {
        const id = try number(r);
        _ = try d.image(id);
        const n = try number(r);
        if (id == 0 or n == 0 or n > 4096) return error.BadFont;
        const ascent = try r.takeByte();
        const chars = try d.a.alloc(Char, n);
        errdefer d.a.free(chars);
        @memset(chars, .{});
        d.removeFont(id);
        try d.fonts.put(d.a, id, .{ .ascent = ascent, .chars = chars });
    }
    fn loadChar(d: *Device, r: *Io.Reader) !void {
        const id = try number(r);
        const dst = try d.image(id);
        const font = d.fonts.get(id) orelse return error.BadFont;
        const src = try d.image(try number(r));
        const ch = try font.get(try r.takeInt(u16, .little));
        const area = try rectangle(r);
        const sp = try point(r);
        const left = try r.takeInt(i8, .little);
        const width = try r.takeByte();
        if (!draw.rectinrect(area, dst.r) or draw.Dx(area) < 0 or draw.Dy(area) < 0) return error.BadCharacter;
        try mem.memimagedraw(dst.*, area, src.*, sp, null, draw.ZP, .S);
        ch.* = .{ .rect = area, .left = left, .width = width };
    }
    fn text(d: *Device, r: *Io.Reader, background: bool) !void {
        var dst = (try d.image(try number(r))).*;
        const src = try d.image(try number(r));
        const id = try number(r);
        const font = d.fonts.get(id) orelse return error.BadFont;
        const stencil = try d.image(id);
        var p = try point(r);
        p.y -= font.ascent;
        dst.clipr = try clipRect(r);
        var sp = try point(r);
        const count = try r.takeInt(u16, .little);
        const op = d.op;
        d.op = .SoverD;
        if (background) {
            const bg = try d.image(try number(r));
            const bp = try point(r);
            const indexes = try r.peek(@as(usize, count) * 2);
            var width: i32 = 0;
            for (0..count) |i| width += (try font.get(std.mem.readInt(u16, indexes[2 * i ..][0..2], .little))).width;
            const rect = draw.Rpt(p, draw.addpt(p, draw.Pt(width, draw.Dy(stencil.r))));
            try mem.memimagedraw(dst, rect, bg.*, bp, null, draw.ZP, op);
        }
        for (0..count) |_| {
            const ch = try font.get(try r.takeInt(u16, .little));
            const offset = draw.Pt(ch.left, ch.rect.min.y);
            const start = draw.addpt(p, offset);
            const area = draw.Rpt(start, draw.addpt(start, draw.subpt(ch.rect.max, ch.rect.min)));
            try mem.memimagedraw(dst, area, src.*, draw.addpt(sp, offset), stencil.*, ch.rect.min, op);
            p.x += ch.width;
            sp.x += ch.width;
        }
    }
    pub fn deinit(d: *Device) void {
        var fonts = d.fonts.valueIterator();
        while (fonts.next()) |font| d.a.free(font.chars);
        d.fonts.deinit(d.a);
        var it = d.images.valueIterator();
        while (it.next()) |im| im.deinit();
        d.images.deinit(d.a);
        var stacks = d.screens.valueIterator();
        while (stacks.next()) |s| s.state.deinit();
        d.screens.deinit(d.a);
        d.views.deinit(d.a);
        d.pending.deinit(d.a);
        d.snarf.deinit(d.a);
    }
    pub fn initScreen(d: *Device, size: Str) !void {
        var width: i32 = 800;
        var height: i32 = 600;
        var sizes = std.mem.tokenizeAny(u8, size, "xX, +-");
        if (sizes.next()) |s| width = std.fmt.parseInt(u16, s, 10) catch 800;
        if (sizes.next()) |s| height = std.fmt.parseInt(u16, s, 10) catch 600;
        const rect = draw.Rect(0, 0, width, height);
        try imageRect(rect);
        if (d.images.contains(0)) return error.AlreadyInitialized;
        var im = try Image.init(d.a, rect, draw.XRGB32);
        errdefer im.deinit();
        im.fill(0xffffffff);
        try d.images.put(d.a, 0, im);
    }
    fn image(d: *Device, id: u32) !*Image {
        if (d.views.get(id)) |v| return &v.window.image;
        return d.images.getPtr(id) orelse error.UnknownImage;
    }
    fn refresh(d: *Device, id: u32) void {
        var it = d.screens.valueIterator();
        while (it.next()) |s| {
            if (s.base != id) continue;
            var views = d.views.iterator();
            while (views.next()) |v| if (d.screens.get(v.value_ptr.screen).?.base == id) {
                d.refresh(v.key_ptr.*);
            };
            s.state.expose(s.state.image.r);
        }
    }
    fn isBase(d: *Device, id: u32) bool {
        var it = d.screens.valueIterator();
        while (it.next()) |s| if (s.base == id) return true;
        return false;
    }
    fn releaseScreen(d: *Device, id: u32) !void {
        const stack = d.screens.getPtr(id) orelse return error.UnknownScreen;
        if (stack.state.layers.items.len != 0) {
            stack.released = true;
            return;
        }
        stack.state.deinit();
        _ = d.screens.remove(id);
    }
    fn restack(d: *Device, r: *Io.Reader) !void {
        const front = try r.takeByte() != 0;
        const n = try r.takeInt(u16, .little);
        if (n == 0) return;
        const list = try d.a.alloc(View, n);
        defer d.a.free(list);
        for (list) |*v| {
            v.* = d.views.get(try number(r)) orelse return error.UnknownWindow;
            if (v.screen != list[0].screen) return error.MixedScreens;
        }
        const stack = &d.screens.getPtr(list[0].screen).?.state;
        var i = list.len;
        while (i > 0) {
            i -= 1;
            if (front) stack.toFront(list[i].window) else stack.toRear(list[i].window);
        }
    }
    fn info(d: *Device, id: u32) !void {
        const im = try d.image(id);
        var desc: [8]u8 = undefined;
        var raw: [144]u8 = undefined;
        var w = Io.Writer.fixed(&raw);
        try w.print("{d:>11} {d:>11} {s:>11} {d:>11} ", .{ 0, id, draw.chantostr(&desc, im.chan) orelse return error.BadChannel, @intFromBool(im.repl) });
        for ([_]Rect{ im.r, im.clipr }) |r| for ([_]i32{ r.min.x, r.min.y, r.max.x, r.max.y }) |n| {
            var buf: [16]u8 = undefined;
            try w.print("{s:>11} ", .{try std.fmt.bufPrint(&buf, "{d}", .{n})});
        };
        try d.pending.appendSlice(d.a, w.buffered());
    }
    fn transfer(d: *Device, r: *Io.Reader, op: u8) !void {
        const im = try d.image(try number(r));
        const area = try rectangle(r);
        try imageRect(area);
        if (!draw.rectinrect(area, im.r)) return error.BadRectangle;
        var tmp = try Image.init(d.a, area, im.chan);
        defer tmp.deinit();
        if (op == 'r') {
            var stacks = d.screens.valueIterator();
            while (stacks.next()) |s| if (s.state.image.data.ptr == im.data.ptr) {
                d.refresh(s.base);
                break;
            };
            copyPixels(tmp, im.*, area);
            try d.pending.appendSlice(d.a, tmp.data);
        } else {
            if (op == 'y') try r.readSliceAll(tmp.data) else r.toss(try mem.unpack(tmp.data, tmp.stride, r.buffered(), false));
            copyPixels(im.*, tmp, area);
        }
    }
    pub fn write(d: *Device, bytes: Str) !void {
        var r = Io.Reader.fixed(bytes);
        while (r.bufferedLen() != 0) {
            const cmd = try r.takeByte();
            switch (cmd) {
                'i' => try d.initFont(&r),
                'l' => try d.loadChar(&r),
                's', 'x' => try d.text(&r, cmd == 'x'),
                'J' => {},
                'v' => {
                    d.refresh(0);
                    d.flush = true;
                },
                't' => try d.restack(&r),
                'o' => {
                    const id = try number(&r);
                    _ = try d.image(id);
                    const logical = try point(&r);
                    const physical = try point(&r);
                    if (d.views.get(id)) |v| {
                        if (d.isBase(id)) return error.ImageInUse;
                        _ = try d.screens.getPtr(v.screen).?.state.origin(v.window, logical, physical);
                    }
                },
                'I' => try d.info(0),
                'D' => _ = try r.takeByte(),
                'q' => {
                    const count = try r.takeByte();
                    for (try r.take(count)) |key| {
                        if (key != 'd') return error.BadQuery;
                        try d.pending.appendSlice(d.a, "        100 ");
                    }
                },
                'A' => {
                    const screen = try number(&r);
                    const base = try number(&r);
                    const output = try d.image(base);
                    const fill = try d.image(try number(&r));
                    _ = try r.takeByte();
                    if (screen == 0 or d.screens.contains(screen) or d.isBase(base)) return error.ScreenExists;
                    var stack = try layer.Screen.init(d.a, output.*);
                    errdefer stack.deinit();
                    try mem.memimagedraw(stack.background, output.r, fill.*, draw.ZP, null, draw.ZP, .S);
                    try d.screens.put(d.a, screen, .{ .base = base, .state = stack });
                },
                'F' => try d.releaseScreen(try number(&r)),
                'b' => {
                    const id = try number(&r);
                    if (d.images.contains(id) or d.views.contains(id)) return error.ImageExists;
                    const screen = try number(&r);
                    if (screen != 0 and !d.screens.contains(screen)) return error.UnknownScreen;
                    _ = try r.takeByte();
                    const chan = try number(&r);
                    const repl = try r.takeByte() != 0;
                    const area = try rectangle(&r);
                    try imageRect(area);
                    const clip = try clipRect(&r);
                    const color = try number(&r);
                    if (screen != 0) {
                        const stack = d.screens.getPtr(screen).?;
                        if (stack.released or chan != stack.state.image.chan or repl) return error.BadWindow;
                        try d.views.ensureUnusedCapacity(d.a, 1);
                        const view = try stack.state.create(area, color);
                        view.image.clipr = clip;
                        d.views.putAssumeCapacity(id, .{ .screen = screen, .window = view });
                        continue;
                    }
                    var im = try Image.init(d.a, area, chan);
                    errdefer im.deinit();
                    im.clipr = clip;
                    im.repl = repl;
                    if (color != 0xffffff00) im.fill(color);
                    try d.images.put(d.a, id, im);
                },
                'f' => {
                    const id = try number(&r);
                    if (id != 0) {
                        if (d.isBase(id)) return error.ImageInUse;
                        if (d.views.fetchRemove(id)) |entry| {
                            const stack = d.screens.getPtr(entry.value.screen).?;
                            stack.state.delete(entry.value.window);
                            if (stack.released) try d.releaseScreen(entry.value.screen);
                            d.removeFont(id);
                            continue;
                        }
                        var item = d.images.fetchRemove(id) orelse return error.UnknownImage;
                        d.removeFont(id);
                        item.value.deinit();
                    }
                },
                'c' => {
                    const im = try d.image(try number(&r));
                    im.repl = try r.takeByte() != 0;
                    im.clipr = try clipRect(&r);
                },
                'O' => {
                    const n = try r.takeByte();
                    if (n > 11) return error.BadOperator;
                    d.op = @fromBackingInt(@intCast(n));
                },
                'L' => {
                    const dst = try d.image(try number(&r));
                    const from = try point(&r);
                    const to = try point(&r);
                    const left = try number(&r);
                    const right = try number(&r);
                    const radius = try r.takeInt(i32, .little);
                    const src = try d.image(try number(&r));
                    const sp = try point(&r);
                    const op = d.op;
                    d.op = .SoverD;
                    try mem.memline(dst.*, from, to, left, right, radius, src.*, sp, op);
                },
                'p', 'P' => {
                    const dst = try d.image(try number(&r));
                    const n = @as(usize, try r.takeInt(u16, .little)) + 1;
                    const left = try number(&r);
                    const right = try number(&r);
                    const radius = try r.takeInt(i32, .little);
                    const src = try d.image(try number(&r));
                    const sp = try point(&r);
                    const vertices = try d.a.alloc(Point, n);
                    defer d.a.free(vertices);
                    var last = draw.ZP;
                    for (vertices) |*p| {
                        last = draw.Pt(try coord(&r, last.x), try coord(&r, last.y));
                        p.* = last;
                    }
                    const op = d.op;
                    d.op = .SoverD;
                    if (cmd == 'P') try mem.memfillpoly(dst.*, vertices, @bitCast(left), src.*, sp, op) else try mem.mempoly(dst.*, vertices, left, right, radius, src.*, sp, op);
                },
                'e', 'E' => {
                    const dst = try d.image(try number(&r));
                    const src = try d.image(try number(&r));
                    const center = try point(&r);
                    const a = try r.takeInt(i32, .little);
                    const b = try r.takeInt(i32, .little);
                    const t = try r.takeInt(i32, .little);
                    if (t < 0) return error.InvalidEllipse;
                    const sp = try point(&r);
                    const alpha = try number(&r);
                    const sweep = try r.takeInt(i32, .little);
                    const op = d.op;
                    d.op = .SoverD;
                    if (alpha >> 31 != 0) {
                        const angle: i32 = @bitCast(if (alpha & 0x40000000 == 0) alpha & 0x7fffffff else alpha);
                        try mem.memarc(dst.*, center, a, b, if (cmd == 'E') -1 else t, src.*, sp, angle, sweep, op);
                        continue;
                    }
                    try mem.memellipse(dst.*, center, a, b, if (cmd == 'E') -1 else t, src.*, sp, op);
                },
                'd' => {
                    const dst = try d.image(try number(&r));
                    const src = try d.image(try number(&r));
                    const mask = try d.image(try number(&r));
                    const area = try rectangle(&r);
                    const sp = try point(&r);
                    const mp = try point(&r);
                    const op = d.op;
                    d.op = .SoverD;
                    try mem.memimagedraw(dst.*, area, src.*, sp, mask.*, mp, op);
                },
                'y', 'Y', 'r' => try d.transfer(&r, cmd),
                else => return error.BadDrawCommand,
            }
        }
    }
    fn request(d: *Device, kind: u8, body: Str, out: *Io.Writer) !void {
        var r = Io.Reader.fixed(body);
        switch (kind) {
            14 => {
                const size = try string(&r);
                _ = try string(&r);
                try d.initScreen(size);
            },
            16 => {
                if (@import("builtin").os.tag == .macos and d.native_pasteboard) {
                    const board = try @import("cocoa.zig").Pasteboard.init(false);
                    defer board.deinit();
                    try board.read(d.a, &d.snarf);
                }
                if (@import("builtin").os.tag == .windows and d.win_owner != null)
                    try @import("winclip.zig").snarf(d.a, &d.snarf);
                try putString(out, d.snarf.items);
            },
            18 => {
                const data = try string(&r);
                if (@import("builtin").os.tag == .macos and d.native_pasteboard) {
                    const board = try @import("cocoa.zig").Pasteboard.init(false);
                    defer board.deinit();
                    try board.write(data);
                }
                if (@import("builtin").os.tag == .windows and d.win_owner != null)
                    try @import("winclip.zig").write(d.a, d.win_owner.?, data);
                d.snarf.clearRetainingCapacity();
                try d.snarf.appendSlice(d.a, data);
            },
            20 => {
                const n = @min(try r.takeInt(u32, .big), d.pending.items.len);
                try out.writeInt(u32, @intCast(n), .big);
                try out.writeAll(d.pending.items[0..n]);
                d.pending.replaceRangeAssumeCapacity(0, n, &.{});
            },
            22 => {
                const len = try r.takeInt(u32, .big);
                try d.write(try r.take(len));
                try out.writeInt(u32, len, .big);
            },
            4, 6, 8, 12, 24, 28, 30 => {},
            else => return error.UnsupportedRequest,
        }
    }
};
const Window = @import("window.zig").Window;
const Env = std.process.Environ.Map;

const Display = struct { io: Io, env: *const Env };

fn Queue(comptime T: type) type {
    return struct {
        values: [64]T = undefined,
        start: usize = 0,
        count: usize = 0,
        fn add(q: *@This(), v: T) void {
            if (q.count == q.values.len) _ = q.pop();
            q.values[(q.start + q.count) % q.values.len] = v;
            q.count += 1;
        }
        fn pop(q: *@This()) T {
            const v = q.values[q.start];
            q.start = (q.start + 1) % q.values.len;
            q.count -= 1;
            return v;
        }
    };
}

const Events = struct {
    mouse: Queue(Window.Mouse) = .{},
    keys: Queue(u32) = .{},
    reads: Queue(u8) = .{},
    keyboard: Queue(struct { tag: u8, kind: u8 }) = .{},
    fn dispatch(e: *Events, out: *Io.Writer) !void {
        while (e.mouse.count != 0 and e.reads.count != 0) {
            const m = e.mouse.pop();
            try out.writeInt(u32, 23, .big);
            try out.writeAll(&.{ e.reads.pop(), 3 });
            try out.writeInt(i32, m.x, .big);
            try out.writeInt(i32, m.y, .big);
            try out.writeInt(u32, m.buttons, .big);
            try out.writeInt(u32, m.time, .big);
            try out.writeByte(0);
        }
        while (e.keys.count != 0 and e.keyboard.count != 0) {
            const req = e.keyboard.pop();
            const k = e.keys.pop();
            try out.writeInt(u32, if (req.kind == 10) 8 else 10, .big);
            try out.writeAll(&.{ req.tag, req.kind + 1 });
            if (req.kind == 10) try out.writeInt(u16, std.math.cast(u16, k) orelse 0xfffd, .big) else try out.writeInt(u32, k, .big);
        }
        try out.flush();
    }
};

pub fn serve(a: Alloc, in: *Io.Reader, out: *Io.Writer) !void {
    return loop(a, in, out, null);
}
fn loop(a: Alloc, in: *Io.Reader, out: *Io.Writer, display: ?Display) !void {
    var window: Window = undefined;
    var active = false;
    defer if (active) window.close();
    var events: Events = .{};
    var device = Device{ .a = a };
    defer device.deinit();
    while (true) {
        if (active and try window.ready(in.bufferedLen() != 0)) {
            switch (try window.event()) {
                .key => |k| events.keys.add(k),
                .mouse => |m| events.mouse.add(m),
                .expose => try window.present((try device.image(0)).*),
                .close => return,
                .ignored => {},
            }
            try events.dispatch(out);
            continue;
        }
        _ = in.peekByte() catch |err| if (err == error.EndOfStream) return else return err;
        const size = try in.takeInt(u32, .big);
        if (size < 6 or size > 32 * 1024 * 1024) return error.BadMessage;
        const tag = try in.takeByte();
        const kind = try in.takeByte();
        const body = try a.alloc(u8, size - 6);
        defer a.free(body);
        try in.readSliceAll(body);
        if (active and (kind == 2 or kind == 10 or kind == 32)) {
            if (kind == 2) events.reads.add(tag) else events.keyboard.add(.{ .kind = kind, .tag = tag });
            try events.dispatch(out);
            continue;
        }
        var reply = Io.Writer.Allocating.init(a);
        defer reply.deinit();
        var code = kind +% 1;
        device.request(kind, body, &reply.writer) catch |err| {
            code = 1;
            reply.writer.end = 0;
            try putString(&reply.writer, @errorName(err));
        };
        if (code != 1) {
            if (kind == 14 and display != null) {
                var fields = Io.Reader.fixed(body);
                _ = try string(&fields);
                const title = try string(&fields);
                const r = (try device.image(0)).r;
                try window.open(display.?.io, a, display.?.env, title, @intCast(r.max.x), @intCast(r.max.y));
                if (@import("builtin").os.tag == .macos) device.native_pasteboard = window == .cocoa;
                if (@import("builtin").os.tag == .windows) device.win_owner = window.hwnd;
                active = true;
            }
            if (active and kind == 12) {
                var fields = Io.Reader.fixed(body);
                try window.label(try string(&fields));
            }
            if (active and device.flush) {
                try window.present((try device.image(0)).*);
                device.flush = false;
            }
        }
        try out.writeInt(u32, @intCast(6 + reply.written().len), .big);
        try out.writeAll(&.{ tag, code });
        try out.writeAll(reply.written());
        try out.flush();
    }
}
pub fn run(io: Io, a: Alloc, env: *const Env, args: []const [:0]const u8, out: *Io.Writer) !u8 {
    for (args) |arg| if (!std.mem.eql(u8, arg, "-D") and !std.mem.eql(u8, arg, "-g") and !std.mem.eql(u8, arg, "-b") and !std.mem.eql(u8, arg, "-f")) {
        std.debug.print("usage: devdraw (don't run directly)\n", .{});
        return 1;
    };
    var buf: [8192]u8 = undefined;
    var input = Io.File.stdin().readerStreaming(io, &buf);
    const use_display = @import("window.zig").enabled(env);
    try loop(a, &input.interface, out, if (use_display) .{ .io = io, .env = env } else null);
    return 0;
}
test "draw image information, readback, malformed commands and dpi" {
    var d = Device{ .a = std.testing.allocator };
    defer d.deinit();
    try d.initScreen("32x24");
    try d.write("JIq\x01d");
    try std.testing.expectEqual(156, d.pending.items.len);
    try std.testing.expectEqualStrings("        100 ", d.pending.items[144..]);
    try std.testing.expectError(error.EndOfStream, d.write("b"));
    d.pending.clearRetainingCapacity();
    var packet: [21]u8 = @splat(0);
    packet[0] = 'r';
    packet[13] = 1;
    packet[17] = 1;
    try d.write(&packet);
    try std.testing.expectEqualSlices(u8, &.{ 255, 255, 255, 0 }, d.pending.items);
}
