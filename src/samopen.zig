// B and E send a single packed plumbing message to the local graphical sam.
// Only file locations reach the UI. Never feed these bytes to the command pane.
const std = @import("std");
const Io = std.Io;
const Alloc = std.mem.Allocator;
const Env = std.process.Environ.Map;
const Str = []const u8;
const Message = @import("plumb.zig").Message;
const post = @import("post9p.zig");

fn endpoint(io: Io, a: Alloc, user: Str, env: *const Env) !Str {
    if (@import("builtin").os.tag == .windows and env.get("NAMESPACE") == null) {
        const dir = env.get("LOCALAPPDATA") orelse return error.NamespaceNotSet;
        return std.fs.path.join(a, &.{ dir, "Temp", "sam.open" });
    }
    const ns = try @import("namespace.zig").getns(io, a, user, env.get("NAMESPACE"), env.get("DISPLAY"));
    defer a.free(ns);
    if (ns.len == 0) return error.NamespaceNotSet;
    return std.fs.path.join(a, &.{ ns, "sam.open" });
}

pub fn send(io: Io, a: Alloc, user: Str, env: *const Env, file: Str) !bool {
    if (!Io.net.has_unix_sockets) return false;
    const path = endpoint(io, a, user, env) catch return false;
    defer a.free(path);
    const addr = Io.net.UnixAddress.init(path) catch return false;
    const stream = addr.connect(io) catch return false;
    defer stream.close(io);
    var buf: [4096]u8 = undefined;
    var w = stream.writer(io, &buf);
    try (Message{ .src = "B", .dst = "edit", .data = file }).pack(&w.interface);
    try w.interface.flush();
    try stream.shutdown(io, .send);
    var r = stream.reader(io, &buf);
    if (try r.interface.takeByte() != '1') return error.OpenRejected;
    return true;
}

pub const Request = struct {
    storage: [4096]u8 = undefined,
    len: usize,
    pub fn file(r: *const Request) Str {
        return r.storage[0..r.len];
    }
};

const Queue = Io.Queue(Request);
pub const Inbox = struct {
    io: Io,
    a: Alloc,
    queue: Queue,
    service: ?post.Service = null,
    group: Io.Group = .init,

    pub fn start(in: *Inbox, env: *const Env) void {
        if (!Io.net.has_unix_sockets) return;
        const path = endpoint(in.io, in.a, env.get("USER") orelse env.get("USERNAME") orelse "none", env) catch return;
        defer in.a.free(path);
        in.service = post.listenPath(in.io, in.a, path) catch return;
        in.group.concurrent(in.io, serve, .{in}) catch {
            in.service.?.deinit(in.io);
            in.service = null;
        };
    }
    pub fn deinit(in: *Inbox) void {
        in.group.cancel(in.io);
        if (in.service) |*s| s.deinit(in.io);
    }
    fn serve(in: *Inbox) Io.Cancelable!void {
        in.service.?.run(in.io, in, receive) catch return;
    }
    fn receive(in: *Inbox, r: *Io.Reader, w: *Io.Writer) !void {
        var arena = std.heap.ArenaAllocator.init(in.a);
        defer arena.deinit();
        const a = arena.allocator();
        var input: Str = try r.allocRemaining(a, .limited(8192));
        const m = try Message.unpack(a, &input);
        var req = Request{ .len = m.data.len };
        if (input.len != 0 or !std.mem.eql(u8, m.dst, "edit") or !std.fs.path.isAbsolute(m.data) or m.data.len > req.storage.len or std.mem.findAny(u8, m.data, "\x00\n\r") != null) return w.writeByte('0');
        @memcpy(req.storage[0..req.len], m.data);
        try in.queue.putOne(in.io, req);
        try w.writeByte('1');
    }
};

test "open requests reject command text, relative paths, and embedded newlines" {
    const t = std.testing;
    var storage: [1]Request = undefined;
    var inbox = Inbox{ .a = t.allocator, .io = t.io, .queue = .init(&storage) };
    defer inbox.deinit();
    for ([_]Str{ "!echo not-a-file", "relative", if (@import("builtin").os.tag == .windows) "C:\\file\nq" else "/file\nq" }) |data| {
        var msg = Io.Writer.Allocating.init(t.allocator);
        defer msg.deinit();
        try (Message{ .dst = "edit", .data = data }).pack(&msg.writer);
        var r = Io.Reader.fixed(msg.written());
        var buf: [1]u8 = undefined;
        var w = Io.Writer.fixed(&buf);
        try inbox.receive(&r, &w);
        try t.expectEqualStrings("0", w.buffered());
    }
}
