// Synchronous wsystype client over the devdraw stdin/stdout transport.
// A reply remains borrowed until the next request on this connection.
const std = @import("std");
const draw = @import("draw.zig");
const mem = @import("memdraw.zig");
const Io = std.Io;
const Str = []const u8;
const Alloc = std.mem.Allocator;
const Display = @This();

io: Io,
a: Alloc,
child: std.process.Child,
response: std.ArrayList(u8) = .empty,
tag: u8 = 0,
image_id: u32 = 0,
screen_id: u32 = 0,

pub fn open(io: Io, a: Alloc, argv: []const Str, env: ?*const std.process.Environ.Map, size: Str, title: Str) !Display {
    var d = Display{ .io = io, .a = a, .child = try std.process.spawn(io, .{ .argv = argv, .environ_map = env, .stdin = .pipe, .stdout = .pipe }) };
    errdefer d.close();
    var buf = Io.Writer.Allocating.init(a);
    defer buf.deinit();
    try putString(&buf.writer, size);
    try putString(&buf.writer, title);
    _ = try d.request(14, buf.written());
    return d;
}
pub fn close(d: *Display) void {
    d.response.deinit(d.a);
    d.child.kill(d.io);
    d.* = undefined;
}
fn putString(out: *Io.Writer, s: Str) !void {
    try out.writeInt(u32, std.math.cast(u32, s.len) orelse return error.TooLarge, .big);
    try out.writeAll(s);
}
pub fn request(d: *Display, kind: u8, body: Str) !Str {
    if (body.len > 32 * 1024 * 1024 - 6) return error.TooLarge;
    d.tag = if (d.tag == 254) 1 else d.tag + 1;
    var header: [6]u8 = undefined;
    std.mem.writeInt(u32, header[0..4], @intCast(6 + body.len), .big);
    header[4] = d.tag;
    header[5] = kind;
    const input = d.child.stdin.?;
    try input.writeStreamingAll(d.io, &header);
    try input.writeStreamingAll(d.io, body);
    var buf: [4096]u8 = undefined;
    var output = d.child.stdout.?.readerStreaming(d.io, &buf);
    try output.interface.readSliceAll(&header);
    const len = std.mem.readInt(u32, header[0..4], .big);
    if (len < 6 or len > 32 * 1024 * 1024 or header[4] != d.tag) return error.BadReply;
    try d.response.resize(d.a, len - 6);
    try output.interface.readSliceAll(d.response.items);
    if (header[5] == 1) return error.ServerError;
    if (header[5] != kind +% 1) return error.BadReply;
    return d.response.items;
}
fn sendData(d: *Display, kind: u8, s: Str) !Str {
    var buf = Io.Writer.Allocating.init(d.a);
    defer buf.deinit();
    try putString(&buf.writer, s);
    return d.request(kind, buf.written());
}
pub fn label(d: *Display, title: Str) !void {
    _ = try d.sendData(12, title);
}
pub fn writeSnarf(d: *Display, text: Str) !void {
    _ = try d.sendData(18, text);
}
fn payload(bytes: Str) !Str {
    if (bytes.len < 4 or std.mem.readInt(u32, bytes[0..4], .big) != bytes.len - 4) return error.BadReply;
    return bytes[4..];
}
pub fn readSnarf(d: *Display) !Str {
    return payload(try d.request(16, ""));
}
pub fn writeDraw(d: *Display, commands: Str) !void {
    const ack = try d.sendData(22, commands);
    if (ack.len != 4 or std.mem.readInt(u32, ack[0..4], .big) != commands.len) return error.ShortWrite;
}
pub fn readDraw(d: *Display, n: u32) !Str {
    var count: [4]u8 = undefined;
    std.mem.writeInt(u32, &count, n, .big);
    const data = try payload(try d.request(20, &count));
    if (data.len > n) return error.BadReply;
    return data;
}
pub fn flush(d: *Display) !void {
    try d.writeDraw("v");
}
fn transfer(d: *Display, id: u32, im: mem.Image, upload: bool) !void {
    const stride = draw.bytesperline(im.r, im.depth);
    if (stride == 0 or stride > 1024 * 1024) return error.InvalidStride;
    const batch = 1024 * 1024 / stride;
    var buf = Io.Writer.Allocating.init(d.a);
    defer buf.deinit();
    var y = im.r.min.y;
    while (y < im.r.max.y) {
        const end: i32 = @intCast(@min(@as(i64, y) + @as(i64, @intCast(batch)), im.r.max.y));
        const area = draw.Rect(im.r.min.x, y, im.r.max.x, end);
        const n = @as(usize, @intCast(end - y)) * stride;
        buf.writer.end = 0;
        try buf.writer.writeByte(if (upload) 'y' else 'r');
        try buf.writer.writeInt(u32, id, .little);
        for ([_]i32{ im.r.min.x, y, im.r.max.x, end }) |v| try buf.writer.writeInt(i32, v, .little);
        if (upload) _ = try mem.unloadmemimage(im, area, try buf.writer.writableSlice(n));
        try d.writeDraw(buf.written());
        if (!upload) {
            const reply = try d.readDraw(@intCast(n));
            if (reply.len != n) return error.ShortRead;
            _ = try mem.loadmemimage(im, area, reply);
        }
        y = end;
    }
}
pub fn loadImage(d: *Display, id: u32, im: mem.Image) !void {
    try d.transfer(id, im, true);
}
pub fn unloadImage(d: *Display, id: u32, im: mem.Image) !void {
    try d.transfer(id, im, false);
}
pub fn key(d: *Display) !u32 {
    const reply = try d.request(32, "");
    if (reply.len != 4) return error.BadReply;
    return std.mem.readInt(u32, reply[0..4], .big);
}
pub fn moveTo(d: *Display, p: draw.Point) !void {
    var body: [8]u8 = undefined;
    std.mem.writeInt(i32, body[0..4], p.x, .big);
    std.mem.writeInt(i32, body[4..8], p.y, .big);
    if ((try d.request(4, &body)).len != 0) return error.BadReply;
    try d.flush();
}
pub fn top(d: *Display) !void {
    if ((try d.request(24, "")).len != 0) return error.BadReply;
}
pub fn resize(d: *Display, rect: draw.Rectangle) !void {
    var body: [16]u8 = undefined;
    var out = Io.Writer.fixed(&body);
    for ([_]i32{ rect.min.x, rect.min.y, rect.max.x, rect.max.y }) |n| try out.writeInt(i32, n, .big);
    if ((try d.request(26, &body)).len != 0) return error.BadReply;
}
pub const Mouse = struct { xy: draw.Point, buttons: u32, time: u32, resized: bool };
pub fn mouse(d: *Display) !Mouse {
    return decodeMouse(try d.request(2, ""));
}
fn decodeMouse(reply: Str) !Mouse {
    if (reply.len != 17) return error.BadReply;
    // libdraw/drawfcall.c stores resized at wire byte 19. After removing
    // the six-byte header it overlaps the second byte of the timestamp.
    return .{
        .xy = draw.Pt(std.mem.readInt(i32, reply[0..4], .big), std.mem.readInt(i32, reply[4..8], .big)),
        .buttons = std.mem.readInt(u32, reply[8..12], .big),
        .time = std.mem.readInt(u32, reply[12..16], .big),
        .resized = reply[13] != 0,
    };
}

test "libdraw Rrdmouse reads resized inside msec and ignores the last byte" {
    // Pinned convW2M for Pt(-120,340), buttons 4 and msec 0x89abcd12.
    // The encoder leaves the final byte of the prefilled buffer untouched.
    const prefix = "\x00\x00\x00\x17\x03\x03\xff\xff\xff\x88\x00\x00\x01\x54\x00\x00\x00\x04";
    const ordinary = prefix ++ "\x89\x00\xcd\x12\xff";
    const resized = prefix ++ "\x89\x01\xcd\x12\x00";
    const m = try decodeMouse(ordinary[6..]);
    try std.testing.expect(!m.resized);
    try std.testing.expectEqual(draw.Pt(-120, 340), m.xy);
    try std.testing.expectEqual(4, m.buttons);
    try std.testing.expectEqual(0x8900cd12, m.time);
    const event = try decodeMouse(resized[6..]);
    try std.testing.expect(event.resized);
    try std.testing.expectEqual(0x8901cd12, event.time);
    try std.testing.expectError(error.BadReply, decodeMouse(resized[6..22]));
}

const cursor = @import("cursor.zig");
pub fn setCursor(d: *Display, small: ?cursor.Cursor, large: ?cursor.Cursor2) !void {
    _ = try d.request(28, &cursor.encode(small, large));
}

// Remote image handles own one reference on the display. Attachment by
// name creates another handle, even when the pixel storage is shared.
pub const Refresh = enum(u8) { backup, none, message };
pub const Image = struct {
    display: *Display,
    id: u32,
    chan: u32,
    repl: bool,
    r: draw.Rectangle,
    clipr: draw.Rectangle,
    window: bool = false,

    pub fn nameImage(im: Image, name: Str, publish: bool) !void {
        try im.display.nameRequest(im.id, name, publish);
    }
    pub fn free(im: Image) !void {
        try im.display.release('f', im.id, im.window);
    }
    pub fn origin(im: *Image, logical: draw.Point, physical: draw.Point) !void {
        var buf: [22]u8 = undefined;
        var w = Io.Writer.fixed(&buf);
        try w.writeByte('o');
        try w.writeInt(u32, im.id, .little);
        try writePoint(&w, logical);
        try writePoint(&w, physical);
        try w.writeByte('v');
        try im.display.writeDraw(w.buffered());
        const delta = draw.subpt(logical, im.r.min);
        im.r = draw.rectaddpt(im.r, delta);
        im.clipr = draw.rectaddpt(im.clipr, delta);
    }
};

pub const Screen = struct {
    display: *Display,
    id: u32,
    chan: u32,

    pub fn allocWindow(s: Screen, r: draw.Rectangle, refresh: Refresh, color: u32) !Image {
        return s.display.allocate(s.id, r, s.chan, false, refresh, color);
    }
    pub fn free(s: Screen) !void {
        try s.display.release('F', s.id, true);
    }
};

fn writePoint(w: *Io.Writer, p: draw.Point) !void {
    try w.writeInt(i32, p.x, .little);
    try w.writeInt(i32, p.y, .little);
}
fn release(d: *Display, op: u8, id: u32, visible: bool) !void {
    var buf: [6]u8 = undefined;
    buf[0] = op;
    std.mem.writeInt(u32, buf[1..5], id, .little);
    buf[5] = 'v';
    try d.writeDraw(buf[0..if (visible) @as(usize, 6) else 5]);
}
pub fn allocImage(d: *Display, r: draw.Rectangle, chan: u32, repl: bool, color: u32) !Image {
    return d.allocate(0, r, chan, repl, .backup, color);
}
fn allocate(d: *Display, screen: u32, r: draw.Rectangle, chan: u32, repl: bool, refresh: Refresh, color: u32) !Image {
    if (draw.chantodepth(chan) == 0) return error.BadChannel;
    const clip = if (repl) draw.Rect(-0x3fffffff, -0x3fffffff, 0x3fffffff, 0x3fffffff) else r;
    d.image_id = try std.math.add(u32, d.image_id, 1);
    var buf: [51]u8 = undefined;
    var w = Io.Writer.fixed(&buf);
    try w.writeByte('b');
    try w.writeInt(u32, d.image_id, .little);
    try w.writeInt(u32, screen, .little);
    try w.writeByte(@backingInt(refresh));
    try w.writeInt(u32, chan, .little);
    try w.writeByte(@intFromBool(repl));
    for ([_]draw.Rectangle{ r, clip }) |area| {
        try writePoint(&w, area.min);
        try writePoint(&w, area.max);
    }
    try w.writeInt(u32, color, .little);
    try d.writeDraw(w.buffered());
    return .{ .display = d, .id = d.image_id, .chan = chan, .r = r, .clipr = clip, .repl = repl, .window = screen != 0 };
}

fn nameRequest(d: *Display, id: u32, name: Str, publish: ?bool) !void {
    if (name.len > 255) return error.NameTooLong;
    var buf: [7 + 255]u8 = undefined;
    var w = Io.Writer.fixed(&buf);
    try w.writeByte(if (publish != null) 'N' else 'n');
    try w.writeInt(u32, id, .little);
    if (publish) |flag| try w.writeByte(@intFromBool(flag));
    try w.writeByte(@intCast(name.len));
    try w.writeAll(name);
    if (publish == null) try w.writeByte('I');
    try d.writeDraw(w.buffered());
}
pub fn namedImage(d: *Display, name: Str) !Image {
    d.image_id = try std.math.add(u32, d.image_id, 1);
    try d.nameRequest(d.image_id, name, null);
    errdefer d.release('f', d.image_id, false) catch {};
    return d.imageInfo(d.image_id);
}
pub fn screenImage(d: *Display) !Image {
    try d.writeDraw("JI");
    return d.imageInfo(0);
}
fn imageInfo(d: *Display, id: u32) !Image {
    const reply = try d.readDraw(144);
    if (reply.len != 144) return error.BadReply;
    const chan = draw.strtochan(reply[24..36]);
    if (draw.chantodepth(chan) == 0) return error.BadChannel;
    var values: [9]i32 = undefined;
    for (&values, 3..) |*v, i| {
        const field = std.mem.trim(u8, reply[12 * i ..][0..12], " ");
        v.* = std.fmt.parseInt(i32, field, 10) catch return error.BadReply;
    }
    return .{ .display = d, .id = id, .chan = chan, .repl = values[0] != 0, .r = draw.Rect(values[1], values[2], values[3], values[4]), .clipr = draw.Rect(values[5], values[6], values[7], values[8]) };
}

pub fn allocScreen(d: *Display, base: Image, fill: Image, public: bool) !Screen {
    if (base.display != d or fill.display != d) return error.DifferentDisplays;
    var buf: [14]u8 = undefined;
    buf[0] = 'A';
    std.mem.writeInt(u32, buf[5..9], base.id, .little);
    std.mem.writeInt(u32, buf[9..13], fill.id, .little);
    buf[13] = @intFromBool(public);
    // libdraw tries up to 25 screen IDs to avoid existing allocations.
    for (0..25) |_| {
        d.screen_id = try std.math.add(u32, d.screen_id, 1);
        std.mem.writeInt(u32, buf[1..5], d.screen_id, .little);
        d.writeDraw(&buf) catch |err| switch (err) {
            error.ServerError => continue,
            else => return err,
        };
        return .{ .display = d, .id = d.screen_id, .chan = base.chan };
    }
    return error.ServerError;
}
pub fn publicScreen(d: *Display, id: u32, chan: u32) !Screen {
    var buf: [9]u8 = undefined;
    buf[0] = 'S';
    std.mem.writeInt(u32, buf[1..5], id, .little);
    std.mem.writeInt(u32, buf[5..9], chan, .little);
    try d.writeDraw(&buf);
    return .{ .display = d, .id = id, .chan = chan };
}

pub fn stackWindows(d: *Display, windows: []const Image, top: bool) !void {
    if (windows.len == 0) return;
    const n = std.math.cast(u16, windows.len) orelse return error.TooLarge;
    var buf = Io.Writer.Allocating.init(d.a);
    defer buf.deinit();
    try buf.writer.writeByte('t');
    try buf.writer.writeByte(@intFromBool(top));
    try buf.writer.writeInt(u16, n, .little);
    for (windows) |im| {
        if (im.display != d) return error.DifferentDisplays;
        try buf.writer.writeInt(u32, im.id, .little);
    }
    try d.writeDraw(buf.written());
}
