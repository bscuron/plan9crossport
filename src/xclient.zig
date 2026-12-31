// Synchronous X11 queries on a separate connection without event selections.
// Window IDs may disappear between QueryTree and any subsequent request.
const std = @import("std");
const Alloc = std.mem.Allocator;
const Str = []const u8;
const Window = @import("xwindow.zig");
pub const Message = [32]u8;
pub fn word(msg: Str, i: usize) u32 {
    return std.mem.readInt(u32, msg[i..][0..4], .little);
}
pub fn half(msg: Str, i: usize) u16 {
    return std.mem.readInt(u16, msg[i..][0..2], .little);
}
pub fn signed(msg: Str, i: usize) i32 {
    return @as(i16, @bitCast(half(msg, i)));
}
pub const Rect = struct {
    x: i32,
    y: i32,
    width: i32,
    height: i32,
    pub fn configure(r: Rect, w: *Window, id: u32) !void {
        if (r.width <= 0 or r.height <= 0 or r.width > 65535 or r.height > 65535) return error.BadSize;
        try w.request(12, 0, &.{ id, 15, @bitCast(r.x), @bitCast(r.y), @intCast(r.width), @intCast(r.height) }, "");
    }
};
pub const Client = struct {
    id: u32,
    frame: u32,
    name: Str,
    instance: ?Str,
    class: ?Str,
    rect: Rect,
};
const Reply = struct { msg: Message, data: Str };
pub const Query = struct {
    w: *Window,
    a: Alloc,
    pub fn ask(q: Query, op: u8, words: []const u32, data: Str) !Reply {
        try q.w.request(op, 0, words, data);
        try q.w.output.interface.flush();
        var msg: Message = undefined;
        while (true) {
            try q.w.input.interface.readSliceAll(&msg);
            if (msg[0] == 0) return error.WindowGone;
            if (msg[0] == 1) break;
        }
        const n = word(&msg, 4);
        if (n > 65536) return error.BadReply;
        const body = try q.a.alloc(u8, 4 * n);
        try q.w.input.interface.readSliceAll(body);
        return .{ .msg = msg, .data = body };
    }
    pub fn sync(q: Query) !void {
        _ = try q.ask(43, &.{}, "");
    }
    pub fn intern(q: Query, name: Str) !u32 {
        const reply = try q.ask(16, &.{@intCast(name.len)}, name);
        return word(&reply.msg, 8);
    }
    pub fn property(q: Query, id: u32, atom: u32) !Str {
        const r = try q.ask(20, &.{ id, atom, 0, 0, 100 }, "");
        const n = @as(usize, word(&r.msg, 16)) * (r.msg[1] / 8);
        if (n > r.data.len) return error.BadReply;
        return r.data[0..n];
    }
    pub fn children(q: Query, id: u32) !Str {
        return (try q.ask(15, &.{id}, "")).data;
    }
    pub fn attributes(q: Query, id: u32) !Message {
        return (try q.ask(3, &.{id}, "")).msg;
    }
    pub fn dimensions(q: Query, id: u32) !Message {
        return (try q.ask(14, &.{id}, "")).msg;
    }
    pub fn geometry(q: Query, id: u32) !Rect {
        const g = try q.dimensions(id);
        const t = (try q.ask(40, &.{ id, q.w.root, 0 }, "")).msg;
        return .{ .x = signed(&t, 12), .y = signed(&t, 14), .width = half(&g, 16), .height = half(&g, 18) };
    }
    fn named(q: Query, frame: u32, id: u32, net: u32, depth: u8) anyerror!?Client {
        if (depth == 64) return null;
        var name: Str = if (net != 0) try q.property(id, net) else "";
        if (name.len == 0) name = try q.property(id, 39);
        if (name.len == 0 or name[0] == 0) {
            var ids = try q.children(id);
            while (ids.len >= 4) : (ids = ids[4..]) {
                if (try q.named(frame, word(ids, 0), net, depth + 1)) |c| return c;
            }
            return null;
        }
        const attr = try q.attributes(id);
        if (attr[26] != 2 or attr[27] != 0) return null;
        const raw = try q.property(id, 67);
        var fields = std.mem.splitScalar(u8, raw, 0);
        const inst = fields.next().?;
        return .{ .id = id, .frame = frame, .name = std.mem.sliceTo(name, 0), .instance = if (raw.len > 0) inst else null, .class = fields.next(), .rect = try q.geometry(id) };
    }
    pub fn list(q: Query, net: u32) ![]Client {
        var ids = try q.children(q.w.root);
        var result: std.ArrayList(Client) = .empty;
        while (ids.len >= 4) : (ids = ids[4..]) {
            const id = word(ids, 0);
            if (q.named(id, id, net, 0) catch |err| switch (err) {
                error.WindowGone => continue,
                else => return err,
            }) |c| try result.append(q.a, c);
        }
        return result.items;
    }
};
