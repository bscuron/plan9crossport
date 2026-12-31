// Acme's edit subscription lives independently of the 9P file service.
// Only the UI thread touches editor state. One queued message provides
// backpressure while an edit or a mouse gesture is in progress.
const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const Session = @import("client.zig").Session;
const alloc = std.heap.page_allocator;
pub const Message = @import("plumb.zig").Message;
const Plumbing = @This();

io: Io,
address: Str,
user: Str,
ready: std.atomic.Value(bool) = .init(false),
stopping: std.atomic.Value(bool) = .init(false),
queue: Io.Queue(Str),

pub fn run(p: *Plumbing) Io.Cancelable!void {
    while (!p.stopping.load(.acquire)) {
        p.listen() catch |err| if (err == error.Canceled) return;
        if (p.stopping.load(.acquire)) return;
        try p.io.sleep(.fromSeconds(2), .awake);
    }
}

pub fn stop(p: *Plumbing, task: *Io.Future(Io.Cancelable!void)) void {
    p.stopping.store(true, .release);
    task.cancel(p.io) catch {};
    var buf: [1]Str = undefined;
    if ((p.queue.get(p.io, &buf, 0) catch 0) != 0) alloc.free(buf[0]);
}

fn open(p: *Plumbing, session: *Session, name: Str, mode: u8) !void {
    try session.connect(p.io, p.address, p.user, "", false);
    errdefer session.close(p.io);
    session.client.quiet = true;
    try session.client.walk(name);
    try session.client.open(mode);
}

fn listen(p: *Plumbing) !void {
    var session: Session = undefined;
    try p.open(&session, "edit", 0);
    defer session.close(p.io);
    p.ready.store(true, .release);
    defer p.ready.store(false, .release);
    var pending: std.ArrayList(u8) = .empty;
    defer pending.deinit(alloc);
    var offset: u64 = 0;
    while (!p.stopping.load(.acquire)) {
        const part = try session.client.read(offset);
        if (part.len == 0) return;
        offset += part.len;
        try pending.appendSlice(alloc, part);
        var rest: Str = pending.items;
        while (rest.len > 0) {
            const before = rest;
            var arena = std.heap.ArenaAllocator.init(alloc);
            defer arena.deinit();
            _ = Message.unpack(arena.allocator(), &rest) catch |err| if (err == error.Incomplete) break else return err;
            const packed_msg = try alloc.dupe(u8, before[0 .. before.len - rest.len]);
            errdefer alloc.free(packed_msg);
            try p.queue.putOne(p.io, packed_msg);
        }
        if (rest.len > 1024 * 1024) return error.MessageTooLong;
        std.mem.copyForwards(u8, pending.items[0..rest.len], rest);
        pending.shrinkRetainingCapacity(rest.len);
    }
}

pub fn next(p: *Plumbing, arena: std.mem.Allocator) !?Message {
    var buf: [1]Str = undefined;
    if (try p.queue.get(p.io, &buf, 0) == 0) return null;
    defer alloc.free(buf[0]);
    var rest: Str = try arena.dupe(u8, buf[0]);
    return try Message.unpack(arena, &rest);
}

pub fn send(p: *Plumbing, dir: Str, text: Str, start: usize, end: usize) !bool {
    var a = start;
    var b = end;
    var msg: Message = .{ .src = "acme", .wdir = dir };
    var attr: [1]@import("plumb.zig").Attribute = undefined;
    var buf: [32]u8 = undefined;
    if (a == b) {
        while (a > 0 and std.mem.findScalar(u8, " \t\n", text[a - 1]) == null) a -= 1;
        while (b < text.len and std.mem.findScalar(u8, " \t\n", text[b]) == null) b += 1;
        const click = try std.unicode.utf8CountCodepoints(text[a..start]);
        attr[0] = .{ .name = "click", .value = try std.fmt.bufPrint(&buf, "{d}", .{click}) };
        msg.attrs = .fromOwnedSlice(&attr);
    }
    msg.data = text[a..b];
    if (msg.data.len == 0 or msg.data.len >= 32 * 1024 + 24 - 1024 or std.mem.findScalar(u8, dir, '\n') != null) return false;
    var bytes = Io.Writer.Allocating.init(alloc);
    defer bytes.deinit();
    try msg.pack(&bytes.writer);
    var session: Session = undefined;
    try p.open(&session, "send", 1);
    defer session.close(p.io);
    try session.client.write(0, bytes.written());
    return true;
}
