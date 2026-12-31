// 9pserve. Each downstream client has its own fid space. Requests sharing
// one upstream stream are serialized, including encoding the borrowed reply.
const std = @import("std");
const Io = std.Io;
const Alloc = std.mem.Allocator;
const Str = []const u8;
const p = @import("ninep.zig");
const Msg = p.Message;
const lib = @import("lib9p.zig");
const post = @import("post9p.zig");
const client = @import("client.zig");

fn failure(reason: Str) Msg {
    return .{ .kind = .Rerror, .ename = reason };
}

pub const Bridge = struct {
    io: Io,
    a: Alloc,
    upstream: client.Client,
    next: u32 = 1,
    mutex: Io.Mutex = .init,
    noauth: bool = false,
    verbose: bool = false,
    broken: bool = false,

    pub fn negotiate(b: *Bridge, msize: ?u32) !void {
        const size = msize orelse blk: {
            const r = try b.upstream.call(.{ .kind = .Tversion, .version = "9P2000", .msize = 8192 });
            if (!std.mem.eql(u8, r.version, "9P2000") or r.msize > 8192) return error.BadVersion;
            break :blk r.msize;
        };
        if (size <= 24 or size > lib.max_frame) return error.BadVersion;
        b.upstream.limit = size;
    }

    fn rpc(b: *Bridge, t: Msg) !Msg {
        if (b.broken) return error.ConnectionClosed;
        errdefer b.broken = true;
        return b.upstream.exchange(t);
    }

    pub fn session(b: *Bridge, in: *Io.Reader, out: *Io.Writer) !void {
        var c = Connection{ .bridge = b };
        defer {
            b.mutex.lockUncancelable(b.io);
            defer b.mutex.unlock(b.io);
            c.reset();
        }
        try lib.serve(b.io, in, out, .{ .mutex = &b.mutex, .debug_name = if (b.verbose) "9pserve" else null }, &c, Connection.dispatch);
    }
};

const Connection = struct {
    bridge: *Bridge,
    fids: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    limit: u32 = 0,

    fn reset(c: *Connection) void {
        var it = c.fids.valueIterator();
        while (it.next()) |fid| _ = c.bridge.rpc(.{ .kind = .Tclunk, .fid = fid.* }) catch break;
        c.fids.deinit(c.bridge.a);
        c.fids = .empty;
        c.limit = 0;
    }

    fn dispatch(c: *Connection, t: *const Msg, _: Io) !Msg {
        const b = c.bridge;
        if (t.kind == .Tversion) {
            c.reset();
            if (t.msize <= 24 or !std.mem.startsWith(u8, t.version, "9P2000")) return failure("unknown 9P version");
            c.limit = @min(t.msize, b.upstream.limit);
            return .{ .kind = .Rversion, .version = "9P2000", .msize = c.limit };
        }
        if (c.limit == 0) return failure("version required");
        if (t.kind == .Tflush) return .{ .kind = .Rflush };
        var req = t.*;
        var bind: ?u32 = null;
        switch (t.kind) {
            .Tattach => {
                if (t.afid != p.nofid) req.afid = c.fids.get(t.afid) orelse return failure("unknown fid");
                bind = t.fid;
            },
            .Tauth => {
                if (b.noauth) return failure("authentication rejected");
                bind = t.afid;
            },
            .Twalk, .Tcreate, .Topen, .Tread, .Twrite, .Tclunk, .Tremove, .Tstat, .Twstat => {
                req.fid = c.fids.get(t.fid) orelse return failure("unknown fid");
                if (t.kind == .Twalk) {
                    if (t.newfid == t.fid) req.newfid = req.fid else bind = t.newfid;
                }
                if (t.kind == .Tread) req.count = @min(req.count, c.limit - 11);
                if (t.kind == .Tcreate and t.perm & 0x02b00000 != 0) return failure("unsupported file type");
            },
            else => return failure("unsupported request"),
        }
        if (bind) |id| {
            if (id == p.nofid or c.fids.contains(id)) return failure("duplicate fid");
            if (b.next == p.nofid) return failure("out of fids");
            try c.fids.ensureUnusedCapacity(b.a, 1);
            switch (t.kind) {
                .Tattach => req.fid = b.next,
                .Tauth => req.afid = b.next,
                .Twalk => req.newfid = b.next,
                else => unreachable,
            }
            b.next += 1;
        }
        var r = try b.rpc(req);
        if (t.kind == .Tclunk or t.kind == .Tremove) _ = c.fids.remove(t.fid);
        if (r.kind == .Rerror) return r;
        if (bind) |id| {
            if (t.kind != .Twalk or r.nwalk == t.nwalk) c.fids.putAssumeCapacity(id, b.next - 1);
        }
        if (r.kind == .Ropen or r.kind == .Rcreate) r.iounit = @min(r.iounit, c.limit - 24);
        return r;
    }
};

pub fn run(io: Io, a: Alloc, args: []const [:0]const u8, out: *Io.Writer) !u8 {
    var addr: ?Str = null;
    var msize: ?u32 = null;
    var noauth = false;
    var verbose: usize = 0;
    var i: usize = 0;
    while (i < args.len and std.mem.startsWith(u8, args[i], "-")) : (i += 1) {
        const arg = args[i];
        for (arg[1..], 2..) |flag, end| switch (flag) {
            'v' => verbose += 1,
            'n' => noauth = true,
            'u' => {},
            'c', 'M' => {
                const value = if (end < arg.len) arg[end..] else blk: {
                    i += 1;
                    if (i == args.len) return error.Usage;
                    break :blk args[i];
                };
                if (flag == 'c') addr = value else msize = std.fmt.parseInt(u32, value, 10) catch return error.Usage;
                break;
            },
            else => return error.Usage,
        };
    }
    if (args.len != i + 1 or !std.mem.startsWith(u8, args[i], "unix!")) return error.Usage;
    var service = try post.listenPath(io, a, args[i][5..]);
    defer service.deinit(io);
    var rb: [lib.max_frame]u8 = undefined;
    var wb: [lib.max_frame]u8 = undefined;
    var stdin = Io.File.stdin().readerStreaming(io, &rb);
    var bridge = Bridge{ .io = io, .a = a, .verbose = verbose > 0, .noauth = noauth, .upstream = .{ .reader = &stdin.interface, .writer = out, .debug = verbose > 1 } };
    const stream = if (addr) |address| try client.dial(io, address) else null;
    defer if (stream) |s| s.close(io);
    var reader: Io.net.Stream.Reader = undefined;
    var writer: Io.net.Stream.Writer = undefined;
    if (stream) |s| {
        reader = s.reader(io, &rb);
        writer = s.writer(io, &wb);
        bridge.upstream.reader = &reader.interface;
        bridge.upstream.writer = &writer.interface;
    }
    try bridge.negotiate(msize);
    try service.run(io, &bridge, Bridge.session);
    return 0;
}

test "clients using identical fid numbers get separate upstream fids and disconnect clunks" {
    const t = std.testing;
    var reply_buf: [128]u8 = undefined;
    var replies = Io.Writer.fixed(&reply_buf);
    var buf: [128]u8 = undefined;
    for ([_]Msg{
        .{ .kind = .Rattach, .tag = 0 },
        .{ .kind = .Rattach, .tag = 1 },
        .{ .kind = .Rclunk, .tag = 2 },
        .{ .kind = .Rclunk, .tag = 3 },
    }) |r| try replies.writeAll(try r.encode(&buf));
    var upstream = Io.Reader.fixed(replies.buffered());
    var requests: [256]u8 = undefined;
    var output = Io.Writer.fixed(&requests);
    var b = Bridge{ .io = t.io, .a = t.allocator, .upstream = .{ .reader = &upstream, .writer = &output } };
    var first = Connection{ .bridge = &b };
    var second = Connection{ .bridge = &b };
    for ([_]*Connection{ &first, &second }) |c| {
        _ = try c.dispatch(&.{ .kind = .Tversion, .version = "9P2000", .msize = 8192 }, t.io);
        const attach = Msg{ .kind = .Tattach, .fid = 7 };
        try t.expectEqual(.Rattach, (try c.dispatch(&attach, t.io)).kind);
        try t.expectEqual(.Rerror, (try c.dispatch(&attach, t.io)).kind);
    }
    second.reset();
    first.reset();
    var sent = Io.Reader.fixed(output.buffered());
    for ([_]u32{ 1, 2, 2, 1 }, 0..) |fid, i| {
        const req = (try lib.receive(&sent, &buf)).?;
        try t.expectEqual(fid, req.fid);
        try t.expectEqual(if (i < 2) p.Kind.Tattach else p.Kind.Tclunk, req.kind);
    }
}
