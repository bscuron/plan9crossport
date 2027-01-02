// 9pserve. Each downstream client has its own fid space. Requests sharing
// one upstream stream are serialized, including encoding the borrowed reply.
const std = @import("std");
const Io = std.Io;
const Alloc = std.mem.Allocator;
const Str = []const u8;
const p = @import("ninep.zig");
const Msg = p.Message;
const lib = @import("lib9p.zig");
const fdpass = @import("openfd.zig");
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
    detail: bool = false,
    log: ?Io.File = null,
    broken: bool = false,
    descriptors: ?*Io.Group = null,

    fn trace(b: *Bridge, comptime format: Str, args: anytype) void {
        if (!b.verbose) return;
        const file = b.log orelse Io.File.stderr();
        const calendar = @import("calendar.zig");
        const now = Io.Timestamp.now(b.io, .real);
        const date = calendar.Civil.localTime(b.io, null, now.toSeconds());
        const millis: u16 = @intCast(@mod(now.toMilliseconds(), 1000));
        var buf: [256]u8 = undefined;
        const line = std.fmt.bufPrint(&buf, "{s} {d:>2} {d:0>2}:{d:0>2}:{d:0>2}.{d:0>3} " ++ format ++ "\n", .{
            calendar.months[date.month - 1][0..3], date.day, date.time.getHoursIntoDay(), date.time.getMinutesIntoHour(), date.time.getSecondsIntoMinute(), millis,
        } ++ args) catch return;
        file.writeStreamingAll(b.io, line) catch {};
    }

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
        const reply = try b.upstream.exchange(t);
        if (b.detail) b.trace("* {s} -> {s} tag {d}", .{ @tagName(t.kind), @tagName(reply.kind), reply.tag });
        return reply;
    }

    pub fn publish(b: *Bridge, user: Str, env: *const std.process.Environ.Map, name: Str) !void {
        var listener = post.Listener{ .unix = try post.listen(b.io, b.a, user, env, name) };
        defer listener.deinit(b.io);
        try b.listen(&listener);
    }

    fn listen(b: *Bridge, service: *post.Listener) !void {
        var descriptors: Io.Group = .init;
        defer descriptors.cancel(b.io);
        if (fdpass.supported and service.* == .unix) b.descriptors = &descriptors;
        defer b.descriptors = null;
        try service.run(b.io, b, session);
    }

    pub fn session(b: *Bridge, in: *Io.Reader, out: *post.SessionWriter) !void {
        b.trace("incoming call", .{});
        defer b.trace("eof, flushing connection", .{});
        var c = Connection{ .bridge = b };
        defer if (c.pending) |end| end.close(b.io);
        defer {
            b.mutex.lockUncancelable(b.io);
            defer b.mutex.unlock(b.io);
            c.reset();
        }
        try lib.serve(b.io, in, post.output(out), .{
            .descriptor = if (fdpass.supported) .{ .writer = out, .pending = &c.pending } else null,
            .mutex = &b.mutex,
            .debug_name = if (b.verbose and b.log == null and !b.detail) "9pserve" else null,
        }, &c, Connection.dispatch);
    }
};

// The descriptor continues to own this upstream fid independently of
// the connection which opened it. Serialize RPCs through the bridge and
// release the lock before any local socket I/O.
const Descriptor = struct {
    bridge: *Bridge,
    stream: Io.net.Stream,
    fid: u32,
    unit: u32,
    mode: u8,

    fn run(d: Descriptor) Io.Cancelable!void {
        const b = d.bridge;
        defer d.stream.close(b.io);
        defer {
            b.mutex.lockUncancelable(b.io);
            defer b.mutex.unlock(b.io);
            _ = b.rpc(.{ .kind = .Tclunk, .fid = d.fid }) catch {};
        }
        var tasks: Io.Group = .init;
        defer tasks.cancel(b.io);
        if (d.mode == 2) tasks.concurrent(b.io, read, .{d}) catch return;
        if (d.mode == 0 or d.mode == 3) return d.read();
        try d.write();
        try tasks.await(b.io);
    }

    fn read(d: Descriptor) Io.Cancelable!void {
        const b = d.bridge;
        defer d.stream.shutdown(b.io, .send) catch {};
        var out = d.stream.writer(b.io, &.{});
        var offset: u64 = 0;
        var buf: [lib.max_frame]u8 = undefined;
        while (true) {
            const data = blk: {
                try b.mutex.lock(b.io);
                defer b.mutex.unlock(b.io);
                const r = b.rpc(.{ .kind = .Tread, .fid = d.fid, .count = d.unit, .offset = offset }) catch return;
                if (r.kind == .Rerror or r.data.len == 0 or r.data.len > d.unit) return;
                @memcpy(buf[0..r.data.len], r.data);
                break :blk buf[0..r.data.len];
            };
            out.interface.writeAll(data) catch return;
            offset += data.len;
        }
    }

    fn write(d: Descriptor) Io.Cancelable!void {
        const b = d.bridge;
        var offset: u64 = 0;
        var buf: [1024]u8 = undefined;
        var slices = [_][]u8{buf[0..@min(buf.len, d.unit)]};
        while (true) {
            const n = d.stream.read(b.io, &slices) catch return;
            if (n == 0) return;
            try b.mutex.lock(b.io);
            defer b.mutex.unlock(b.io);
            const r = b.rpc(.{ .kind = .Twrite, .fid = d.fid, .offset = offset, .data = buf[0..n] }) catch return;
            if (r.kind == .Rerror or r.count != n) return;
            offset += n;
        }
    }
};

const Connection = struct {
    bridge: *Bridge,
    fids: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    limit: u32 = 0,
    pending: ?Io.net.Stream = null,

    fn reset(c: *Connection) void {
        var it = c.fids.valueIterator();
        while (it.next()) |fid| _ = c.bridge.rpc(.{ .kind = .Tclunk, .fid = fid.* }) catch break;
        c.fids.deinit(c.bridge.a);
        c.fids = .empty;
        c.limit = 0;
    }

    fn dispatch(c: *Connection, t: *const Msg, _: Io) !Msg {
        const b = c.bridge;
        if (b.detail) b.trace("{s} tag {d}", .{ @tagName(t.kind), t.tag });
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
            .Topenfd => if (fdpass.supported and b.descriptors != null) {
                if (c.limit < 28) return failure("too large");
                if (t.mode & ~@as(u8, 0x13) != 0) return failure("bad openfd mode");
                req.kind = .Topen;
                req.fid = c.fids.get(t.fid) orelse return failure("unknown fid");
            } else return failure("unsupported request"),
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
        if (fdpass.supported and t.kind == .Topenfd) {
            const streams = fdpass.pair(b.io) catch return failure("cannot create socket pair");
            const d = Descriptor{
                .bridge = b,
                .stream = streams[0],
                .fid = req.fid,
                .unit = if (r.iounit == 0) c.limit - 24 else r.iounit,
                .mode = t.mode & 3,
            };
            b.descriptors.?.concurrent(b.io, Descriptor.run, .{d}) catch {
                for (streams) |stream| stream.close(b.io);
                return failure("cannot start openfd");
            };
            _ = c.fids.remove(t.fid);
            c.pending = streams[1];
            r.kind = .Ropenfd;
        }
        return r;
    }
};

fn openLog(io: Io, address: Str) !Io.File {
    const base = if (std.mem.startsWith(u8, address, "unix!")) address[5..] else address;
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, "{s}.log", .{base});
    const cwd = Io.Dir.cwd();
    return cwd.createFile(io, path, .{ .exclusive = true }) catch |err| {
        if (err != error.PathAlreadyExists) return err;
        const file = try cwd.openFile(io, path, .{ .mode = .write_only, .follow_symlinks = false });
        errdefer file.close(io);
        try file.setLength(io, 0);
        return file;
    };
}

pub fn run(io: Io, a: Alloc, verbosity: ?Str, args: []const [:0]const u8, out: *Io.Writer) !u8 {
    var addr: ?Str = null;
    var msize: ?u32 = null;
    var noauth = false;
    var logging = false;
    var verbose = std.fmt.parseInt(usize, verbosity orelse "0", 10) catch 0;
    var i: usize = 0;
    while (i < args.len and std.mem.startsWith(u8, args[i], "-")) : (i += 1) {
        const arg = args[i];
        for (arg[1..], 2..) |flag, end| switch (flag) {
            'v' => verbose +|= 1,
            'l' => logging = true,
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
    if (args.len != i + 1) return error.Usage;
    var service = try post.Listener.init(io, a, args[i]);
    defer service.deinit(io);
    var rb: [lib.max_frame]u8 = undefined;
    var wb: [lib.max_frame]u8 = undefined;
    var stdin = Io.File.stdin().readerStreaming(io, &rb);
    var bridge = Bridge{
        .io = io,
        .a = a,
        .verbose = verbose > 0,
        .detail = verbose > 1,
        .noauth = noauth,
        .upstream = .{ .reader = &stdin.interface, .writer = out },
        .log = if (logging) try openLog(io, args[i]) else null,
    };
    defer if (bridge.log) |file| file.close(io);
    bridge.trace("9pserve running", .{});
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
    try bridge.listen(&service);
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
