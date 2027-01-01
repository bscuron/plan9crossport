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
