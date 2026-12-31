// Window system requests are big endian. Their embedded draw commands use
// the little-endian Plan 9 draw device format.
const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const Alloc = std.mem.Allocator;
const draw = @import("draw.zig");
const mem = @import("memdraw.zig");
const Image = mem.Image;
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
pub const Device = struct {
    a: Alloc,
    images: std.AutoHashMapUnmanaged(u32, Image) = .empty,
    screens: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    pending: std.ArrayList(u8) = .empty,
    snarf: std.ArrayList(u8) = .empty,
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
        d.screens.deinit(d.a);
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
        return d.images.getPtr(id) orelse error.UnknownImage;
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
                'J', 'v' => {},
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
                    _ = try d.image(base);
                    _ = try d.image(try number(&r));
                    _ = try r.takeByte();
                    try d.screens.put(d.a, screen, base);
                },
                'F' => _ = d.screens.remove(try number(&r)),
                'b' => {
                    const id = try number(&r);
                    if (d.images.contains(id)) return error.ImageExists;
                    const screen = try number(&r);
                    if (screen != 0 and !d.screens.contains(screen)) return error.UnknownScreen;
                    _ = try r.takeByte();
                    const chan = try number(&r);
                    const repl = try r.takeByte() != 0;
                    const area = try rectangle(&r);
                    try imageRect(area);
                    const clip = try clipRect(&r);
                    const color = try number(&r);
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
            16 => try putString(out, d.snarf.items),
            18 => {
                const data = try string(&r);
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
pub fn serve(a: Alloc, in: *Io.Reader, out: *Io.Writer) !void {
    var device = Device{ .a = a };
    defer device.deinit();
    while (true) {
        _ = in.peekByte() catch |err| if (err == error.EndOfStream) return else return err;
        const size = try in.takeInt(u32, .big);
        if (size < 6 or size > 32 * 1024 * 1024) return error.BadMessage;
        const tag = try in.takeByte();
        const kind = try in.takeByte();
        const body = try a.alloc(u8, size - 6);
        defer a.free(body);
        try in.readSliceAll(body);
        var reply = Io.Writer.Allocating.init(a);
        defer reply.deinit();
        var code = kind +% 1;
        device.request(kind, body, &reply.writer) catch |err| {
            code = 1;
            reply.writer.end = 0;
            try putString(&reply.writer, @errorName(err));
        };
        try out.writeInt(u32, @intCast(6 + reply.written().len), .big);
        try out.writeAll(&.{ tag, code });
        try out.writeAll(reply.written());
        try out.flush();
    }
}
pub fn run(io: Io, a: Alloc, args: []const [:0]const u8, out: *Io.Writer) !u8 {
    for (args) |arg| if (!std.mem.eql(u8, arg, "-D") and !std.mem.eql(u8, arg, "-g") and !std.mem.eql(u8, arg, "-b") and !std.mem.eql(u8, arg, "-f")) {
        std.debug.print("usage: devdraw (don't run directly)\n", .{});
        return 1;
    };
    var buf: [8192]u8 = undefined;
    var input = Io.File.stdin().readerStreaming(io, &buf);
    try serve(a, &input.interface, out);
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
