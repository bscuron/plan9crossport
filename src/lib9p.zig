// Synchronous 9P2000 request dispatch, usable on stdio or a posted stream.
const std = @import("std");
const Io = std.Io;
const p = @import("ninep.zig");
const Msg = p.Message;
pub const max_frame = 8192 + 24;
pub const Tree = @import("9ptree.zig").Tree;
pub const File = @import("9ptree.zig").File;
pub const Readdir = @import("9ptree.zig").Readdir;

pub const Options = struct {
    /// Override decoding of complete frames. Returning null skips a
    /// message without a reply. Framing and size errors still end the loop.
    decode: ?*const fn ([]u8) ?Msg = null,
    debug_name: ?[]const u8 = null,
    /// Protect shared state while handling the request and serializing any
    /// borrowed reply data. Transport reads and writes run outside the lock.
    mutex: ?*Io.Mutex = null,
    /// For Unix sockets, flush a complete Ropenfd before its control byte.
    descriptor: ?struct { writer: *Io.net.Stream.Writer, pending: *?Io.net.Stream } = null,
};

/// Background named-service branch of threadpostmountsrv. Post before
/// launching the worker and unpost after its last session exits. The
/// context and allocator must outlive the returned worker.
pub fn postService(io: Io, allocator: std.mem.Allocator, user: []const u8, env: *const std.process.Environ.Map, name: []const u8, context: anytype, comptime session: anytype) !Io.Future(anyerror!void) {
    const post = @import("post9p.zig");
    const Worker = struct {
        fn run(task_io: Io, posted: post.Service, ctx: @TypeOf(context)) anyerror!void {
            var service = posted;
            defer service.deinit(task_io);
            try service.run(task_io, ctx, session);
        }
    };
    var service = try post.listen(io, allocator, user, env, name);
    errdefer service.deinit(io);
    return io.concurrent(Worker.run, .{ io, service, context });
}

/// Returns null only on clean EOF between messages. Slices borrow buf.
pub fn receiveFrame(in: *Io.Reader, buf: []u8) !?[]const u8 {
    if (buf.len < 7) return error.InvalidLength;
    // Ropenfd clients use an unbuffered stream so the control byte that
    // follows the frame is left for recvmsg. takeByte needs a buffer.
    const n = try in.readSliceShort(buf[0..4]);
    if (n == 0) return null;
    if (n < 4) return error.EndOfStream;
    const size = std.mem.readInt(u32, buf[0..4], .little);
    if (size < 7 or size > buf.len) return error.InvalidLength;
    try in.readSliceAll(buf[4..size]);
    return buf[0..size];
}

pub fn receive(in: *Io.Reader, buf: []u8) !?Msg {
    return try Msg.decode(try receiveFrame(in, buf) orelse return null);
}

pub fn send(out: *Io.Writer, frame: []const u8) !void {
    try out.writeAll(frame);
    try out.flush();
}

/// respond(context, *const Message, io) returns !Message. It handles version
/// negotiation, including resetting its fids. The loop enforces the agreed
/// message size and sets the response tag to match the request.
pub fn serve(io: Io, in: *Io.Reader, out: *Io.Writer, options: Options, context: anytype, comptime respond: anytype) !void {
    var input: [max_frame]u8 = undefined;
    var output: [max_frame]u8 = undefined;
    var limit: u32 = max_frame;
    while (try receiveFrame(in, input[0..limit])) |bytes| {
        const t = if (options.decode) |decode| decode(input[0..bytes.len]) orelse continue else try Msg.decode(bytes);
        const frame = blk: {
            if (options.mutex) |m| try m.lock(io);
            defer if (options.mutex) |m| m.unlock(io);
            var r = try respond(context, &t, io);
            r.tag = t.tag;
            if (r.kind == .Rversion) {
                if (t.kind != .Tversion or r.msize < 24 or r.msize > @min(max_frame, t.msize)) return error.InvalidLength;
                limit = r.msize;
            }
            if (options.debug_name) |name| std.debug.print("{s} {d}: {s} -> {s}\n", .{ name, t.tag, @tagName(t.kind), @tagName(r.kind) });
            break :blk r.encode(output[0..limit]) catch {
                r = .{ .kind = .Rerror, .tag = t.tag, .ename = "too large" };
                break :blk try r.encode(output[0..limit]);
            };
        };
        try send(out, frame);
        const fdpass = @import("openfd.zig");
        if (fdpass.supported) if (options.descriptor) |fd| {
            if (fd.pending.*) |end| {
                fd.pending.* = null;
                defer end.close(io);
                try fdpass.send(fd.writer, end);
            }
        };
    }
}

test "distinguish clean EOF from truncated frame and enforce size" {
    const t = std.testing;
    var buf: [7]u8 = undefined;
    var r = Io.Reader.fixed("");
    try t.expect(try receive(&r, &buf) == null);
    r = .fixed("\x07\x00");
    try t.expectError(error.EndOfStream, receive(&r, &buf));
    r = .fixed("\x07\x00\x00\x00");
    try t.expectError(error.EndOfStream, receive(&r, &buf));
    r = .fixed("\x08\x00\x00\x00");
    try t.expectError(error.InvalidLength, receive(&r, &buf));
}

/// lib9p/intmap.c. Successful lookup retains a value under the shared
/// lock. Insertion transfers ownership to the map. Replacement and deletion
/// return the old value without adjusting its references.
pub fn Intmap(comptime Value: type) type {
    return struct {
        const Map = @This();
        const Node = struct { id: c_ulong, value: Value, next: ?*Node };
        const Hook = *const fn (Value) void;
        const buckets = 128;

        lock: Io.RwLock = .init,
        heads: [buckets]?*Node = @splat(null),
        inc: ?Hook = null,

        pub fn allocmap(inc: ?Hook) Map {
            return .{ .inc = inc };
        }

        fn find(map: *Map, id: c_ulong) *?*Node {
            var slot = &map.heads[id % buckets];
            while (slot.*) |node| {
                if (node.id == id) break;
                slot = &node.next;
            }
            return slot;
        }

        pub fn lookupkey(map: *Map, io: Io, id: c_ulong) ?Value {
            map.lock.lockSharedUncancelable(io);
            defer map.lock.unlockShared(io);
            const node = map.find(id).* orelse return null;
            if (map.inc) |retain| retain(node.value);
            return node.value;
        }

        fn add(map: *Map, a: std.mem.Allocator, id: c_ulong, value: Value) !void {
            const node = try a.create(Node);
            const head = &map.heads[id % buckets];
            node.* = .{ .id = id, .value = value, .next = head.* };
            head.* = node;
        }

        pub fn insertkey(map: *Map, io: Io, a: std.mem.Allocator, id: c_ulong, value: Value) !?Value {
            map.lock.lockUncancelable(io);
            defer map.lock.unlock(io);
            if (map.find(id).*) |node| {
                const old = node.value;
                node.value = value;
                return old;
            }
            try map.add(a, id, value);
            return null;
        }

        pub fn caninsertkey(map: *Map, io: Io, a: std.mem.Allocator, id: c_ulong, value: Value) !bool {
            map.lock.lockUncancelable(io);
            defer map.lock.unlock(io);
            if (map.find(id).* != null) return false;
            try map.add(a, id, value);
            return true;
        }

        pub fn deletekey(map: *Map, io: Io, a: std.mem.Allocator, id: c_ulong) ?Value {
            map.lock.lockUncancelable(io);
            defer map.lock.unlock(io);
            const slot = map.find(id);
            const node = slot.* orelse return null;
            defer a.destroy(node);
            slot.* = node.next;
            return node.value;
        }

        /// Detach all buckets before invoking callbacks outside the lock.
        pub fn freemap(map: *Map, io: Io, a: std.mem.Allocator, destroy: ?Hook) void {
            map.lock.lockUncancelable(io);
            const heads = map.heads;
            map.heads = @splat(null);
            map.lock.unlock(io);
            for (heads) |head| {
                var next = head;
                while (next) |node| {
                    next = node.next;
                    if (destroy) |drop| drop(node.value);
                    a.destroy(node);
                }
            }
        }
    };
}

test "lib9p intmap retains only lookups and preserves collision order on replacement" {
    const t = std.testing;
    const Hooks = struct {
        var trace: [5]u8 = undefined;
        var n: usize = 0;
        fn record(value: u8) void {
            trace[n] = value;
            n += 1;
        }
    };
    Hooks.n = 0;
    var map = Intmap(u8).allocmap(Hooks.record);
    defer map.freemap(t.io, t.allocator, null);
    try t.expect(try map.caninsertkey(t.io, t.allocator, 129, 'a'));
    try t.expect(!try map.caninsertkey(t.io, t.allocator, 129, 'b'));
    try t.expect(try map.insertkey(t.io, t.allocator, 1, 'c') == null);
    try t.expect(try map.insertkey(t.io, t.allocator, 128, 'd') == null);
    try t.expect(try map.insertkey(t.io, t.allocator, 257, 'e') == null);
    try t.expectEqual('a', (try map.insertkey(t.io, t.allocator, 129, 'f')).?);
    try t.expectEqual('f', map.lookupkey(t.io, 129).?);
    try t.expectEqual('c', map.deletekey(t.io, t.allocator, 1).?);
    try t.expect(map.lookupkey(t.io, 1) == null);
    try t.expect(map.deletekey(t.io, t.allocator, 1) == null);
    try t.expect(try map.insertkey(t.io, t.allocator, std.math.maxInt(c_ulong), 'g') == null);
    map.freemap(t.io, t.allocator, Hooks.record);
    try t.expectEqualStrings("fdefg", Hooks.trace[0..Hooks.n]);
}

/// lib9p fid pool. The map and each request hold separate references.
/// Pool operations synchronize membership and lifetime. The server remains
/// responsible for synchronizing updates to the per-fid value.
pub fn FidPool(comptime Value: type) type {
    return ReferencePool(.fid, Value);
}

/// Requests own each fid and old request reference assigned to their value.
/// A lookup or remove transfers one reference to its caller. Release it with
/// close, or assign it to one of the request's fields for automatic cleanup.
pub fn RequestPool(comptime Fid: type) type {
    return ReferencePool(.request, Fid);
}

fn ReferencePool(comptime kind: enum { fid, request }, comptime Value: type) type {
    const Key = if (kind == .fid) u32 else u16;
    return struct {
        const Pool = @This();
        const Destroy = *const fn (*Entry) void;
        pub const Fid = Entry;
        pub const Entry = struct {
            id: Key,
            value: if (kind == .fid) Value else struct {
                fid: ?*Value = null,
                newfid: ?*Value = null,
                afid: ?*Value = null,
                old: ?*Entry = null,
                kind: p.Kind = .Tversion,
                bytes: ?[]u8 = null,
                input: Msg = undefined,
                responded: bool = false,
                queued: bool = false,
                first: ?*Entry = null,
                last: ?*Entry = null,
                next: ?*Entry = null,
            } = .{},
            allocator: std.mem.Allocator,
            destroy: ?Destroy,
            context: ?*anyopaque = null,
            aux: ?*anyopaque = null,
            refs: std.atomic.Value(usize) = .init(1),

            pub fn retain(f: *Entry) *Entry {
                _ = f.refs.fetchAdd(1, .monotonic);
                return f;
            }
            pub fn close(f: *Entry) void {
                if (f.refs.fetchSub(1, .acq_rel) != 1) return;
                if (kind == .request) {
                    if (f.value.fid) |fid| fid.close();
                    if (f.value.newfid) |fid| fid.close();
                    if (f.value.afid) |fid| fid.close();
                    if (f.value.old) |old| old.close();
                }
                if (f.destroy) |drop| drop(f);
                if (kind == .request) if (f.value.bytes) |bytes| f.allocator.free(bytes);
                f.allocator.destroy(f);
            }
        };

        io: Io,
        allocator: std.mem.Allocator,
        destroy: ?Destroy = null,
        /// Copied into each entry, including a rejected duplicate. Keep
        /// this context alive until the final retained reference closes.
        context: ?*anyopaque = null,
        map: Intmap(*Entry) = .allocmap(increment),

        fn increment(entry: *Entry) void {
            _ = entry.retain();
        }

        /// On success the caller must close its reference. As in allocfid and allocreq,
        /// a duplicate destroys the unused blank entry and returns null.
        pub fn alloc(pool: *Pool, id: Key) !?*Entry {
            const f = try pool.allocator.create(Entry);
            f.* = .{ .id = id, .allocator = pool.allocator, .destroy = pool.destroy, .context = pool.context };
            // Reserve both the map and caller references before publishing.
            var inserted = false;
            defer if (!inserted) {
                f.close();
                f.close();
            };
            inserted = try pool.map.caninsertkey(pool.io, pool.allocator, id, f.retain());
            return if (inserted) f else null;
        }

        pub fn lookup(pool: *Pool, id: Key) ?*Entry {
            return pool.map.lookupkey(pool.io, id);
        }

        /// Return the map's reference. The number can be reused immediately.
        pub fn remove(pool: *Pool, id: Key) ?*Entry {
            return pool.map.deletekey(pool.io, pool.allocator, id);
        }

        /// Drop all map references outside the lock, leaving an empty pool.
        pub fn deinit(pool: *Pool) void {
            pool.map.freemap(pool.io, pool.allocator, Entry.close);
        }
    };
}

test "lib9p pool releases unpublished references when map allocation fails" {
    const t = std.testing;
    const Case = struct {
        fn run(a: std.mem.Allocator) !void {
            var pool = FidPool(struct {}){ .io = t.io, .allocator = a };
            defer pool.deinit();
            const first = (try pool.alloc(3)).?;
            defer first.close();
            const second = (try pool.alloc(131)).?;
            defer second.close();
            try t.expect(try pool.alloc(131) == null);
            const found = pool.lookup(3).?;
            defer found.close();
            try t.expect(first == found);
        }
    };
    try t.checkAllAllocationFailures(t.allocator, Case.run, .{});
}

/// Default Tauth for servers without authentication. Even a rejected auth
/// must attempt to allocate the afid first, as in lib9p sauth and rauth.
pub fn rejectAuth(pool: anytype, request: ?*RequestPool(@TypeOf(pool.*).Fid).Entry, t: *const Msg, comptime name: []const u8) !Msg {
    const afid = try pool.alloc(t.afid) orelse return .{ .kind = .Rerror, .ename = "duplicate fid" };
    defer if (request) |r| {
        r.value.afid = afid;
    } else afid.close();
    pool.remove(t.afid).?.close();
    return .{ .kind = .Rerror, .ename = name ++ ": authentication not required" };
}

/// Attach a default-initialized root fid. Check the optional authentication
/// fid after allocation and before reporting any server-specific rejection.
/// The request owns both references through response completion.
pub fn attachRoot(pool: anytype, request: ?*RequestPool(@TypeOf(pool.*).Fid).Entry, t: *const Msg, root: p.Qid, reject: ?[]const u8) !Msg {
    const fid = try pool.alloc(t.fid) orelse return .{ .kind = .Rerror, .ename = "duplicate fid" };
    const afid = if (t.afid != p.nofid) pool.lookup(t.afid) else null;
    defer if (request) |r| {
        r.value.fid = fid;
        r.value.afid = afid;
    } else {
        fid.close();
        if (afid) |a| a.close();
    };
    const reason = if (t.afid != p.nofid and afid == null) "unknown fid" else reject;
    if (reason) |err| {
        pool.remove(t.fid).?.close();
        return .{ .kind = .Rerror, .ename = err };
    }
    return .{ .kind = .Rattach, .qid = root };
}

/// lib9p walkandclone for synthetic fids. The caller allocates the
/// destination and rolls it back after an error or a partial walk.
/// Pass the source path by value and a pointer to the destination path.
/// Optional clone and required walk1 return null or a protocol error.
pub fn walkAndClone(t: *const Msg, source: anytype, dest: *@TypeOf(source), context: anytype, comptime hooks: anytype) !Msg {
    if (t.fid == t.newfid and t.nwalk > 1)
        return .{ .kind = .Rerror, .ename = "lib9p: unused documented feature not implemented" };
    dest.* = source;
    if (t.fid != t.newfid and @hasField(@TypeOf(hooks), "clone")) {
        if (try hooks.clone(context, source, dest)) |reason| return .{ .kind = .Rerror, .ename = reason };
    }
    var reply = Msg{ .kind = .Rwalk };
    for (t.names[0..t.nwalk]) |component| {
        if (try hooks.walk1(context, dest, component)) |reason| {
            if (reply.nwalk == 0) return .{ .kind = .Rerror, .ename = reason };
            break;
        }
        reply.qids[reply.nwalk] = hooks.qid(dest.*);
        reply.nwalk += 1;
    }
    return reply;
}

/// Response side of a lib9p server with outstanding requests. Call begin
/// in wire order. Handlers may respond concurrently. The caller owns any
/// input data it needs beyond begin, which retains only the kind and tag.
pub fn Responder(comptime Fid: type) type {
    return struct {
        const Self = @This();
        const Requests = RequestPool(Fid);
        pub const Request = Requests.Entry;

        requests: Requests,
        output: *Io.Writer,
        limit: u32 = max_frame,
        write_lock: Io.Mutex = .init,
        debug_name: ?[]const u8 = null,

        pub fn init(io: Io, allocator: std.mem.Allocator, output: *Io.Writer) Self {
            return .{ .requests = .{ .io = io, .allocator = allocator }, .output = output };
        }
        /// Stop handlers before dropping outstanding map references.
        pub fn deinit(s: *Self) void {
            s.requests.deinit();
            s.* = undefined;
        }

        /// Run the lib9p request loop. Optional start and end hooks receive
        /// (context, server). dispatch(context, server, request, message)
        /// returns a reply or null to take ownership of the pending request.
        /// The server handles negotiation and unknown flush tags. An optional
        /// flush(context, server, request, old) hook may return Rflush or
        /// take ownership by returning null. The old request is borrowed.
        /// The message and its strings remain valid until request.close().
        /// The end hook must join deferred handlers before deinit.
        pub fn serve(s: *Self, in: *Io.Reader, context: anytype, comptime hooks: anytype) !void {
            if (s.limit < 24 or s.limit > max_frame) return error.InvalidLength;
            if (@hasField(@TypeOf(hooks), "start")) try hooks.start(context, s);
            defer if (@hasField(@TypeOf(hooks), "end")) hooks.end(context, s);
            var input: [max_frame]u8 = undefined;
            while (try receiveFrame(in, input[0..s.limit])) |frame| {
                // getreq reserves a terminator for swrite. convM2S
                // supplies C strings without truncating binary payloads.
                const bytes = try s.requests.allocator.alloc(u8, frame.len + 1);
                var owned = true;
                defer if (owned) s.requests.allocator.free(bytes);
                @memcpy(bytes[0..frame.len], frame);
                var msg = (try Msg.convM2S(bytes[0..frame.len])).message;
                if (msg.kind == .Twrite) {
                    msg.count = ReadOnlyFid.readCount(msg.count, s.limit);
                    bytes[frame.len - msg.data.len + msg.count] = 0;
                    msg.data = msg.data[0..msg.count];
                } else if (msg.kind == .Tread and msg.count <= std.math.maxInt(i32)) {
                    // Leave negative counts for fid-specific error ordering.
                    msg.count = ReadOnlyFid.readCount(msg.count, s.limit);
                }
                const req = try s.accept(&msg, @hasField(@TypeOf(hooks), "flush")) orelse continue;
                req.value.bytes = bytes;
                req.value.input = msg;
                owned = false;
                if (msg.kind == .Tversion) {
                    // C sversion changes the buffer size without resetting
                    // open fids. Keep the bounded frame and error policy for
                    // sizes and versions that cannot encode a safe reply.
                    if (msg.msize < 24 or !std.mem.startsWith(u8, msg.version, "9P2000")) {
                        try s.respond(req, .{ .kind = .Rerror, .ename = "unknown 9P version" });
                    } else {
                        try s.respond(req, .{ .kind = .Rversion, .version = "9P2000", .msize = @min(msg.msize, max_frame) });
                    }
                    continue;
                }
                if (@hasField(@TypeOf(hooks), "flush") and msg.kind == .Tflush) {
                    const reply = hooks.flush(context, s, req, req.value.old.?) catch |err| {
                        req.close();
                        return err;
                    } orelse continue;
                    try s.respond(req, reply);
                    continue;
                }
                const reply = hooks.dispatch(context, s, req, &req.value.input) catch |err| {
                    req.close();
                    return err;
                } orelse continue;
                try s.respond(req, reply);
            }
        }

        /// Return null when the request was a duplicate or a flush, both
        /// handled here. Otherwise respond or close the caller's reference.
        pub fn begin(s: *Self, t: *const Msg) !?*Request {
            return s.accept(t, false);
        }

        fn queueFlush(old: *Request, req: *Request) void {
            // Map references keep these links live until the replies are
            // written or the connection is torn down.
            req.value.queued = true;
            if (old.value.last) |last| last.value.next = req else old.value.first = req;
            old.value.last = req;
        }

        fn accept(s: *Self, t: *const Msg, comptime has_flush: bool) !?*Request {
            if (@backingInt(t.kind) & 1 != 0) return error.BadType;
            const io = s.requests.io;
            try s.write_lock.lock(io);
            defer s.write_lock.unlock(io);
            const req = try s.requests.alloc(t.tag) orelse {
                var buf: [max_frame]u8 = undefined;
                try send(s.output, try s.encode(.{ .kind = .Rerror, .tag = t.tag, .ename = "duplicate tag" }, &buf));
                return null;
            };
            req.value.kind = t.kind;
            if (t.kind != .Tflush) return req;
            // Automatic flush replies also expose their input to destroyreq.
            // Tflush has no strings or byte slices to retain.
            req.value.input = t.*;
            if (t.oldtag == t.tag) {
                // C queues a self-flush indefinitely. Keep the tag pending
                // without creating a self-reference that would leak at EOF.
                req.value.queued = true;
                req.close();
                return null;
            }
            if (s.requests.lookup(t.oldtag)) |old| {
                if (has_flush) {
                    req.value.old = old;
                    return req;
                }
                queueFlush(old, req);
                old.close();
                req.close();
                return null;
            }
            defer req.close();
            try s.finish(req, .{ .kind = .Rflush });
            return null;
        }

        /// Consume the reference returned by begin. An Rerror overrides
        /// the normal reply type. The original request always sets the tag.
        pub fn respond(s: *Self, req: *Request, reply: Msg) !void {
            defer req.close();
            const io = s.requests.io;
            try s.write_lock.lock(io);
            defer s.write_lock.unlock(io);
            if (req.value.responded or req.value.queued) return;
            if (req.value.kind == .Tflush) {
                if (reply.kind != .Rflush) return error.InvalidFlushReply;
                if (req.value.old) |old| {
                    // The handler may have completed the old request or its
                    // tag may already have been reused. Check identity by
                    // retaining the original request through this point.
                    req.value.old = null;
                    defer old.close();
                    if (!old.value.responded) {
                        queueFlush(old, req);
                        return;
                    }
                }
            }
            if (reply.kind == .Rversion) {
                if (req.value.kind != .Tversion or reply.msize < 24 or reply.msize > max_frame) return error.InvalidLength;
                s.limit = reply.msize;
            }
            try s.finish(req, reply);
        }
        fn encode(s: *Self, msg: Msg, buf: *[max_frame]u8) ![]const u8 {
            if (s.limit > buf.len) return error.InvalidLength;
            const n = try msg.convS2M(buf[0..s.limit]);
            if (n == 0) return error.ShortBuffer;
            return buf[0..n];
        }

        fn finish(s: *Self, req: *Request, reply: Msg) !void {
            var buf: [max_frame]u8 = undefined;
            var pending: ?*Request = req;
            while (pending) |r| {
                var msg = if (r == req) reply else Msg{ .kind = .Rflush };
                msg.tag = r.id;
                if (msg.kind != .Rerror) msg.kind = @fromBackingInt(@backingInt(r.value.kind) + 1);

                // The payload may borrow memory released by closefid.
                const frame = s.encode(msg, &buf) catch blk: {
                    msg = .{ .kind = .Rerror, .tag = r.id, .ename = "too large" };
                    break :blk try s.encode(msg, &buf);
                };
                if (s.debug_name) |name| std.debug.print("{s} {d}: {s} -> {s}\n", .{ name, r.id, @tagName(r.value.kind), @tagName(msg.kind) });
                // C removes the tag while holding the output lock. A flush
                // for that tag must not get ahead of this response.
                const removed = s.requests.remove(r.id).?;
                defer removed.close();
                r.value.responded = true;
                if (r.value.fid) |fid| {
                    if (r.refs.load(.acquire) == 2) {
                        r.value.fid = null;
                        fid.close();
                    }
                }
                try send(s.output, frame);

                // Send nested flushes before later siblings, without
                // recursing on a client-controlled chain of Tflush messages.
                pending = r.value.next;
                if (r.value.last) |last| {
                    last.value.next = pending;
                    pending = r.value.first;
                }
                r.value.first = null;
                r.value.last = null;
                r.value.next = null;
            }
        }
    };
}

test "lib9p delayed flush ordering follows successful and failed replies across tag reuse" {
    const t = std.testing;
    var out = Io.Writer.Allocating.init(t.allocator);
    defer out.deinit();
    var server = Responder(FidPool(struct {}).Fid).init(t.io, t.allocator, &out.writer);
    defer server.deinit();
    const read = Msg{ .kind = .Tread, .tag = 7 };
    const request = (try server.begin(&read)).?;
    for ([_]u16{ 8, 9, 10, 11 }, [_]u16{ 7, 7, 8, 99 }) |tag, old| {
        try t.expect(try server.begin(&.{ .kind = .Tflush, .tag = tag, .oldtag = old }) == null);
    }
    try t.expectEqual(7, out.written().len);
    try server.respond(request, .{ .kind = .Rerror, .ename = "denied" });
    const reuse = (try server.begin(&read)).?;
    try t.expect(try server.begin(&.{ .kind = .Tflush, .tag = 12, .oldtag = 7 }) == null);
    try server.respond(reuse, .{ .kind = .Rread, .data = "xyz" });

    var in = Io.Reader.fixed(out.written());
    var buf: [128]u8 = undefined;
    for ([_]u16{ 11, 7, 8, 10, 9, 7, 12 }, [_]p.Kind{ .Rflush, .Rerror, .Rflush, .Rflush, .Rflush, .Rread, .Rflush }) |tag, kind| {
        const reply = (try receive(&in, &buf)).?;
        try t.expectEqual(kind, reply.kind);
        try t.expectEqual(tag, reply.tag);
        if (kind == .Rerror) try t.expectEqualStrings("denied", reply.ename);
        if (kind == .Rread) try t.expectEqualStrings("xyz", reply.data);
    }
    try t.expectEqual(0, in.bufferedLen());
}

test "fid removal releases the number before the last request releases its data" {
    const t = std.testing;
    const State = struct {
        generation: u8 = 0,
        var destroyed: [3]u8 = undefined;
        var n: usize = 0;
        fn destroy(f: *FidPool(@This()).Fid) void {
            destroyed[n] = f.value.generation;
            n += 1;
        }
    };
    State.n = 0;
    var pool = FidPool(State){ .io = t.io, .allocator = t.allocator, .destroy = State.destroy };
    const first = (try pool.alloc(4)).?;
    first.value.generation = 1;
    first.close();
    const pending = pool.lookup(4).?;
    try t.expect(try pool.alloc(4) == null);
    pool.remove(4).?.close();
    try t.expect(pool.lookup(4) == null);
    try t.expectEqual(1, State.n);
    const second = (try pool.alloc(4)).?;
    second.value.generation = 2;
    pending.close();
    second.close();
    pool.deinit();
    try t.expectEqualSlices(u8, &.{ 0, 1, 2 }, &State.destroyed);
}

/// lib9p dispatch for synthetic files with OREAD-only open callbacks and
/// no create, write or wstat handlers. Check after the fid lookup. Remove
/// still goes through the server so it can release the fid before replying.
pub const ReadOnlyFid = struct {
    opened: bool = false,
    dir: DirReader = .{},

    pub fn check(f: *ReadOnlyFid, t: *const Msg, directory: bool) ?[]const u8 {
        const botch = "9P protocol botch";
        switch (t.kind) {
            .Twalk => {
                if (f.opened) return "cannot clone open fid";
                if (t.nwalk != 0 and !directory) return "walk in non-directory";
            },
            .Topen => {
                if (f.opened) return botch;
                if (directory and t.mode & ~@as(u8, 64) != 0) return "is a directory";
                if (t.mode != 0) return "permission denied";
                f.opened = true;
                f.dir = .{};
            },
            .Tcreate => {
                if (f.opened) return botch;
                return if (directory) "create prohibited" else "create in non-directory";
            },
            .Tread => {
                // The C server accepts OEXEC reads, including omode -1 & 3.
                if (t.count > std.math.maxInt(i32)) return botch;
                if (t.offset > std.math.maxInt(i64)) return "bad offset";
                if (directory and t.offset != 0 and t.offset != f.dir.offset) return "bad offset";
            },
            .Twrite => {
                if (t.offset > std.math.maxInt(i64)) return botch;
                return if (f.opened) "write on fid with open mode 0x0" else "write on fid with open mode 0xffffffff";
            },
            .Twstat => return "wstat prohibited",
            else => {},
        }
        return null;
    }

    pub fn readCount(count: u32, msize: u32) u32 {
        return @min(count, msize -| 24);
    }
};

/// lib9p readbuf and readstr. Return a borrowed slice for Rread. The
/// caller supplies the negotiated count and keeps the data until encoding.
pub fn readBuf(data: []const u8, offset: u64, count: u32) []const u8 {
    if (offset >= data.len) return "";
    const rest = data[@intCast(offset)..];
    return rest[0..@min(rest.len, count)];
}

pub fn readStr(str: ?[]const u8, offset: u64, count: u32) []const u8 {
    return readBuf(std.mem.sliceTo(str orelse return "", 0), offset, count);
}

test "lib9p readbuf and readstr distinguish binary and nullable string data" {
    const t = std.testing;
    const data = "abc\x00def";
    try t.expectEqualStrings("c\x00d", readBuf(data, 2, 3));
    try t.expectEqualStrings("c", readStr(data, 2, 3));
    try t.expectEqualStrings("", readStr(null, 0, 9));
    try t.expectEqualStrings("", readBuf(data, std.math.maxInt(u64), 1));
    try t.expectEqualStrings("def", readBuf(data, 4, std.math.maxInt(u32)));
}

/// Per-open-directory position. A read at offset zero rewinds. A short
/// buffer never advances over an entry or splits a stat record.
pub const DirReader = struct {
    index: usize = 0,
    offset: u64 = 0,

    pub fn read(d: *DirReader, offset: u64, buf: []u8, context: anytype, comptime generate: anytype) ![]const u8 {
        if (offset == 0) d.* = .{} else if (offset != d.offset) return error.BadOffset;
        var used: usize = 0;
        while (used < buf.len) {
            const entry = generate(context, d.index) orelse break;
            const size = try entry.convD2M(buf[used..]);
            if (size <= 2) break;
            used += size;
            d.index += 1;
        }
        d.offset += used;
        return buf[0..used];
    }
};

test "directory reads resume only at record boundaries" {
    const Source = struct {
        fn generate(_: void, i: usize) ?p.Stat {
            if (i > 1) return null;
            return .{ .name = if (i == 0) "a" else "b" };
        }
    };
    var d = DirReader{};
    var buf: [64]u8 = undefined;
    const t = std.testing;
    try t.expectEqual(0, (try d.read(0, buf[0..12], {}, Source.generate)).len);
    const first = try d.read(0, &buf, {}, Source.generate);
    try t.expectEqualStrings("a", (try p.Stat.decode(first)).name);
    try t.expectError(error.BadOffset, d.read(1, &buf, {}, Source.generate));
    const second = try d.read(first.len, &buf, {}, Source.generate);
    try t.expectEqualStrings("b", (try p.Stat.decode(second)).name);
    try t.expectEqual(0, (try d.read(d.offset, &buf, {}, Source.generate)).len);
}

test "an unbuffered frame leaves the descriptor control byte unread" {
    const Source = struct {
        bytes: Io.Reader,
        reader: Io.Reader = .{ .vtable = &.{ .stream = stream }, .buffer = &.{}, .seek = 0, .end = 0 },
        fn stream(r: *Io.Reader, w: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
            const source: *@This() = @fieldParentPtr("reader", r);
            return source.bytes.stream(w, limit);
        }
    };
    const frame = "\x07\x00\x00\x00\x63\x01\x00";
    var source: Source = .{ .bytes = .fixed(frame ++ "\x00") };
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings(frame, (try receiveFrame(&source.reader, &buf)).?);
    try std.testing.expectEqualStrings("\x00", source.bytes.buffered());
}

test "request teardown releases fid and old request references before the destroy callback" {
    const t = std.testing;
    const Fids = FidPool(struct {});
    const Requests = RequestPool(Fids.Fid);
    const Log = struct {
        var ids: [6]u32 = undefined;
        var n: usize = 0;
        fn dropFid(f: *Fids.Fid) void {
            ids[n] = f.id;
            n += 1;
        }
        fn dropReq(r: *Requests.Entry) void {
            ids[n] = r.id;
            n += 1;
        }
    };
    Log.n = 0;
    var fids = Fids{ .io = t.io, .allocator = t.allocator, .destroy = Log.dropFid };
    defer fids.deinit();
    var requests = Requests{ .io = t.io, .allocator = t.allocator, .destroy = Log.dropReq };
    defer requests.deinit();
    const first = (try requests.alloc(10)).?;
    const second = (try requests.alloc(11)).?;
    try t.expect(try requests.alloc(10) == null);
    first.value.fid = (try fids.alloc(4)).?;
    second.value.newfid = (try fids.alloc(5)).?;
    second.value.afid = (try fids.alloc(6)).?;
    for (4..7) |id| fids.remove(@intCast(id)).?.close();
    second.value.old = requests.lookup(10).?;
    const held = requests.lookup(11).?;
    requests.remove(10).?.close();
    first.close();
    requests.remove(11).?.close();
    second.close();
    try t.expectEqualSlices(u32, &.{10}, Log.ids[0..Log.n]);
    held.close();
    try t.expectEqualSlices(u32, &.{ 10, 5, 6, 4, 10, 11 }, Log.ids[0..Log.n]);
}

test "duplicate tags and stale responders cannot replace a live request" {
    const t = std.testing;
    const Fids = FidPool(struct {});
    var out = Io.Writer.Allocating.init(t.allocator);
    defer out.deinit();
    var server = Responder(Fids.Fid).init(t.io, t.allocator, &out.writer);
    defer server.deinit();
    const request = Msg{ .kind = .Tread, .tag = 3 };
    const first = (try server.begin(&request)).?;
    const stale = first.retain();
    try t.expect(try server.begin(&request) == null);
    try server.respond(first, .{ .kind = .Rread, .data = "first" });
    const next = (try server.begin(&request)).?;
    try server.respond(stale, .{ .kind = .Rread, .data = "stale" });
    try server.respond(next, .{ .kind = .Rread, .data = "second" });
    var in = Io.Reader.fixed(out.written());
    var buf: [64]u8 = undefined;
    try t.expectEqualStrings("duplicate tag", (try receive(&in, &buf)).?.ename);
    try t.expectEqualStrings("first", (try receive(&in, &buf)).?.data);
    try t.expectEqualStrings("second", (try receive(&in, &buf)).?.data);
    try t.expectEqual(0, in.bufferedLen());
}

test "lib9p clunk destroys the last fid reference before writing its reply" {
    const t = std.testing;
    const State = struct {
        out: *Io.Writer = undefined,
        at_close: *usize = undefined,
        text: []u8 = &.{},
        fn drop(fid: *FidPool(@This()).Fid) void {
            fid.value.at_close.* = fid.value.out.buffered().len;
            @memset(fid.value.text, 'x');
        }
    };
    const Fids = FidPool(State);
    var buf: [32]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    var at_close: usize = 99;
    var fids = Fids{ .io = t.io, .allocator = t.allocator, .destroy = State.drop };
    defer fids.deinit();
    var server = Responder(Fids.Fid).init(t.io, t.allocator, &out);
    defer server.deinit();
    const fid = (try fids.alloc(5)).?;
    fid.value = .{ .out = &out, .at_close = &at_close };
    fid.close();
    const clunk = (try server.begin(&.{ .kind = .Tclunk, .tag = 1 })).?;
    clunk.value.fid = fids.remove(5);
    try server.respond(clunk, .{ .kind = .Rclunk });
    try t.expectEqual(0, at_close);
    try t.expectEqual(7, out.buffered().len);

    var text = "abc".*;
    const other = (try fids.alloc(6)).?;
    other.value = .{ .out = &out, .at_close = &at_close, .text = &text };
    other.close();
    const read = (try server.begin(&.{ .kind = .Tread, .tag = 2 })).?;
    read.value.fid = fids.remove(6);
    try server.respond(read, .{ .kind = .Rread, .data = &text });
    try t.expectEqual(7, at_close);
    try t.expectEqualStrings("xxx", &text);
    try t.expectEqualStrings("abc", (try Msg.decode(out.buffered()[7..])).data);
}

test "lib9p server lifecycle keeps deferred write bytes and processes the following flush" {
    const t = std.testing;
    const Server = Responder(FidPool(struct {}).Fid);
    const Service = struct {
        held: ?*Server.Request = null,
        initial: u32 = 0,
        final: u32 = 0,
        fn start(service: *@This(), server: *Server) !void {
            service.initial = server.limit;
        }
        fn end(service: *@This(), server: *Server) void {
            service.final = server.limit;
            if (service.held) |old| old.close();
        }
        fn dispatch(service: *@This(), server: *Server, req: *Server.Request, msg: *const Msg) !?Msg {
            switch (msg.kind) {
                .Tattach => return .{ .kind = .Rattach },
                .Topen => return .{ .kind = .Ropen },
                .Twrite => {
                    service.held = req;
                    return null;
                },
                .Tread => return .{ .kind = .Rread, .data = service.held.?.value.input.data },
                .Tclunk => {
                    const old = service.held.?;
                    service.held = null;
                    try server.respond(old, .{ .kind = .Rwrite, .count = @intCast(old.value.input.data.len) });
                    return .{ .kind = .Rclunk };
                },
                else => return error.UnexpectedMessage,
            }
        }
    };
    var wire: [256]u8 = undefined;
    var len: usize = 0;
    for ([_]Msg{
        .{ .kind = .Tversion, .tag = p.notag, .version = "9P2000", .msize = 128 },
        .{ .kind = .Tattach, .tag = 1, .fid = 1 },
        .{ .kind = .Topen, .tag = 2, .fid = 1, .mode = 2 },
        .{ .kind = .Twrite, .tag = 3, .fid = 1, .data = "old" },
        .{ .kind = .Tflush, .tag = 4, .oldtag = 3 },
        .{ .kind = .Tread, .tag = 5, .fid = 1, .count = 3 },
        .{ .kind = .Tclunk, .tag = 6, .fid = 1 },
    }) |msg| len += (try msg.encode(wire[len..])).len;
    var input = Io.Reader.fixed(wire[0..len]);
    var output = Io.Writer.Allocating.init(t.allocator);
    defer output.deinit();
    var server = Server.init(t.io, t.allocator, &output.writer);
    defer server.deinit();
    var service = Service{};
    try server.serve(&input, &service, .{ .start = Service.start, .dispatch = Service.dispatch, .end = Service.end });
    try t.expectEqual(8216, service.initial);
    try t.expectEqual(128, service.final);
    var response = Io.Reader.fixed(output.written());
    for ([_]u16{ p.notag, 1, 2, 5, 3, 4, 6 }, [_]p.Kind{ .Rversion, .Rattach, .Ropen, .Rread, .Rwrite, .Rflush, .Rclunk }) |tag, kind| {
        const reply = (try receive(&response, &wire)).?;
        try t.expectEqual(kind, reply.kind);
        try t.expectEqual(tag, reply.tag);
        if (kind == .Rread) try t.expectEqualStrings("old", reply.data);
        if (kind == .Rwrite) try t.expectEqual(3, reply.count);
    }
    try t.expectEqual(0, response.bufferedLen());
}

/// Control commands count the verb as an argument. Zero accepts any arity.
pub const Cmdtab = struct {
    index: i32,
    cmd: []const u8,
    narg: usize = 0,
};

pub const Cmdbuf = struct {
    allocator: std.mem.Allocator,
    buf: []u8,
    storage: [][]const u8,
    fields: []const []const u8,
    diagnostic: [128]u8 = undefined,

    pub fn deinit(cb: *Cmdbuf) void {
        cb.allocator.free(cb.storage);
        cb.allocator.free(cb.buf);
        cb.* = undefined;
    }

    pub const Lookup = union(enum) { command: *const Cmdtab, reason: []const u8 };

    pub fn lookupcmd(cb: *const Cmdbuf, table: []const Cmdtab) Lookup {
        if (cb.fields.len == 0) return .{ .reason = "empty control message" };
        for (table) |*entry| {
            if (!std.mem.eql(u8, entry.cmd, "*") and !std.mem.eql(u8, entry.cmd, cb.fields[0])) continue;
            if (entry.narg != 0 and entry.narg != cb.fields.len) return .{ .reason = "bad # args to command" };
            return .{ .command = entry };
        }
        return .{ .reason = "unknown control message" };
    }

    /// Return an Rerror borrowing this command's scratch space. As in
    /// respondcmderror, reserve ten bytes before appending the final quote.
    pub fn respondcmderror(cb: *Cmdbuf, fmt: []const u8, args: []const @import("format.zig").Arg) !Msg {
        const snprint = @import("format.zig").snprint;
        const buf = cb.diagnostic[0 .. cb.diagnostic.len - 10];
        var pos = try snprint(buf, fmt, args);
        pos += try snprint(buf[pos..], ": \"", &.{});
        for (cb.fields, 0..) |field, i| {
            if (pos == buf.len - 1) break;
            if (i != 0) pos += try snprint(buf[pos..], " ", &.{});
            pos += try snprint(buf[pos..], "%q", &.{.{ .str = field }});
        }
        cb.diagnostic[pos] = '"';
        return .{ .kind = .Rerror, .ename = cb.diagnostic[0 .. pos + 1] };
    }
};

/// Copy a control write, strip one final newline and tokenize in place.
/// Counting words before interpreting quotes gives the upper bound from parse.c.
pub fn parsecmd(a: std.mem.Allocator, input: []const u8) !Cmdbuf {
    const text = if (std.mem.endsWith(u8, input, "\n")) input[0 .. input.len - 1] else input;
    const buf = try a.dupe(u8, std.mem.sliceTo(text, 0));
    errdefer a.free(buf);
    var words = std.mem.tokenizeAny(u8, buf, " \t\r\n");
    var count: usize = 0;
    while (words.next() != null) count += 1;
    const storage = try a.alloc([]const u8, count);
    const n = @import("fields.zig").tokenize(buf, storage);
    return .{ .allocator = a, .buf = buf, .storage = storage, .fields = storage[0..n] };
}

test "lib9p control message tokenization, ordered lookup and quoted diagnostics" {
    const t = std.testing;
    const commands = [_]Cmdtab{
        .{ .index = 1, .cmd = "set", .narg = 4 },
        .{ .index = 2, .cmd = "*" },
    };
    var input = "  set 'a b' 'x''y' ''\n".*;
    var cb = try parsecmd(t.allocator, &input);
    defer cb.deinit();
    @memset(&input, 0);
    try t.expectEqual(1, cb.lookupcmd(&commands).command.index);
    try t.expectEqualStrings("x'y", cb.fields[2]);
    const reply = try cb.respondcmderror("%s", &.{.{ .str = "failed" }});
    try t.expectEqual(.Rerror, reply.kind);
    try t.expectEqualStrings("failed: \"set 'a b' 'x''y' ''\"", reply.ename);

    var bad = try parsecmd(t.allocator, "set a\x00 b c");
    defer bad.deinit();
    try t.expectEqualStrings("bad # args to command", bad.lookupcmd(&commands).reason);
    var empty = try parsecmd(t.allocator, "\t  \n");
    defer empty.deinit();
    try t.expectEqualStrings("empty control message", empty.lookupcmd(&commands).reason);
    var other = try parsecmd(t.allocator, "'a b\n");
    defer other.deinit();
    try t.expectEqualStrings("a b", other.fields[0]);
    try t.expectEqualStrings("unknown control message", other.lookupcmd(commands[0..1]).reason);
    try t.expectEqual(2, other.lookupcmd(&commands).command.index);
}

test "lib9p command errors bound quotes within ERRMAX" {
    const words = "long word long word long word long word long word ";
    var cb = try parsecmd(std.testing.allocator, "hi '" ++ words ++ words ++ "long word long word'\n");
    defer cb.deinit();
    const reply = try cb.respondcmderror("failed", &.{});
    try std.testing.expectEqualStrings("failed: \"hi '" ++ words ++ words ++ "lon'\"", reply.ename);
}

test "lib9p synthetic tree reuses directory slots and retains removed files" {
    const t = std.testing;
    const Monitor = struct {
        var log: [5]u8 = undefined;
        var n: usize = 0;
        fn drop(f: *File) void {
            log[n] = f.dir.name[0];
            n += 1;
        }
    };
    Monitor.n = 0;
    const tree = try Tree.init(t.io, t.allocator, "ann", "staff", 0o755, Monitor.drop);
    const root = tree.root;
    try t.expectError(error.CannotRemoveRoot, root.retain().removefile());
    const a = try root.createfile("a", null, 0x80000000 | 0o755, null);
    try t.expectEqualStrings("ann", a.dir.uid);
    try t.expectEqualStrings("unknown", a.dir.muid);
    try t.expectEqual(0, a.dir.qid.path);
    const b = try a.createfile("b", "staff", 0x60000000 | 0o421, null);
    try t.expectEqual(1, b.dir.qid.path);
    try t.expectEqual(0x60, b.dir.qid.kind);
    try t.expect(b.hasperm("staff", 7));
    try t.expect(!b.hasperm("ann", 7));
    try t.expectError(error.FileAlreadyExists, a.createfile("b", null, 0, null));
    try t.expectError(error.CreateInNonDirectory, b.createfile("bad", null, 0, null));
    try t.expect(b.opendirfile() == null);
    try t.expect(root.retain().walkfile("/a") == null);
    const walked = root.retain().walkfile("a/b/../").?;
    try t.expect(walked == a);
    try t.expectError(error.HasChildren, walked.removefile());
    const c = try root.createfile("c", null, 0, null);
    var reader = root.opendirfile().?;
    try c.removefile();
    const d = try root.createfile("d", null, 0, null);
    try t.expectEqual(3, d.dir.qid.path);
    var buf: [512]u8 = undefined;
    try t.expectEqual(0, try reader.readdirfile(buf[0..2]));
    const n = try reader.readdirfile(&buf);
    const split = d.dir.sizeD2M();
    try t.expectEqualStrings("d", (try p.Stat.decode(buf[0..split])).name);
    try t.expectEqualStrings("a", (try p.Stat.decode(buf[split..n])).name);
    reader.closedirfile();
    const hold = b.retain();
    try b.removefile();
    try t.expect(root.retain().walkfile("a/b") == null);
    try t.expectEqualStrings("c", Monitor.log[0..Monitor.n]);
    try t.expectError(error.NoParent, hold.removefile());
    try a.removefile();
    try d.removefile();
    tree.deinit();
    try t.expectEqualStrings("cbad/", &Monitor.log);
}

test "lib9p tree frees linked descendants and partially allocated file metadata" {
    const t = std.testing;
    const Case = struct {
        fn run(allocator: std.mem.Allocator) !void {
            const tree = try Tree.init(t.io, allocator, "owner", null, 0o755, null);
            defer tree.deinit();
            const dir = try tree.root.createfile("d", null, 0x80000000, null);
            defer dir.closefile();
            (try dir.createfile("f", "other", 0o600, null)).closefile();
        }
    };
    try t.checkAllAllocationFailures(t.allocator, Case.run, .{});
}

test "lib9p tree default responder walks files and streams directory records" {
    const t = std.testing;
    const tree = try Tree.init(t.io, t.allocator, "ann", "staff", 0o755, null);
    defer tree.deinit();
    const dir = try tree.root.createfile("a", null, 0x80000000 | 0o755, null);
    defer dir.closefile();
    (try dir.createfile("b", "staff", 0o421, null)).closefile();

    var walk = Msg{ .kind = .Twalk, .fid = 1, .newfid = 2, .nwalk = 2 };
    walk.names[0] = "a";
    walk.names[1] = "b";
    var partial = walk;
    partial.names[1] = "missing";
    var a = walk;
    a.newfid = 3;
    a.nwalk = 1;
    var owner = a;
    owner.fid = 5;
    owner.newfid = 5;
    var remove = walk;
    remove.fid = 8;
    remove.newfid = 8;
    const read = Msg{ .kind = .Tread, .fid = 3, .count = 512 };
    const cases = [_]struct { request: Msg, kind: p.Kind, text: []const u8 = "", nwalk: u16 = 0 }{
        .{ .request = .{ .kind = .Tversion, .version = "9P2000", .msize = 512 }, .kind = .Rversion },
        .{ .request = .{ .kind = .Tattach, .fid = 1, .uname = "staff" }, .kind = .Rattach },
        .{ .request = partial, .kind = .Rwalk, .nwalk = 1 },
        .{ .request = .{ .kind = .Tstat, .fid = 2 }, .kind = .Rerror, .text = "unknown fid" },
        .{ .request = walk, .kind = .Rwalk, .nwalk = 2 },
        .{ .request = .{ .kind = .Topen, .fid = 2, .mode = 2 }, .kind = .Ropen },
        .{ .request = .{ .kind = .Tread, .fid = 2 }, .kind = .Rerror, .text = "no srv->read" },
        .{ .request = .{ .kind = .Tremove, .fid = 2 }, .kind = .Rerror, .text = "permission denied" },
        .{ .request = .{ .kind = .Tstat, .fid = 2 }, .kind = .Rerror, .text = "unknown fid" },
        .{ .request = a, .kind = .Rwalk, .nwalk = 1 },
        .{ .request = .{ .kind = .Topen, .fid = 3, .mode = 1 }, .kind = .Rerror, .text = "is a directory" },
        .{ .request = .{ .kind = .Topen, .fid = 3 }, .kind = .Ropen },
        .{ .request = .{ .kind = .Tread, .fid = 3, .count = 2 }, .kind = .Rread },
        .{ .request = read, .kind = .Rread, .text = "b" },
        .{ .request = .{ .kind = .Tread, .fid = 3, .offset = 1 }, .kind = .Rerror, .text = "bad offset" },
        .{ .request = read, .kind = .Rread },
        .{ .request = .{ .kind = .Tattach, .fid = 5, .uname = "ann" }, .kind = .Rattach },
        .{ .request = owner, .kind = .Rwalk, .nwalk = 1 },
        .{ .request = .{ .kind = .Tremove, .fid = 5 }, .kind = .Rerror, .text = "remove a: has children" },
        .{ .request = .{ .kind = .Tattach, .fid = 6, .uname = "ann" }, .kind = .Rattach },
        .{ .request = .{ .kind = .Tremove, .fid = 6 }, .kind = .Rerror, .text = "remove /: cannot remove root" },
        .{ .request = walk, .kind = .Rwalk, .nwalk = 2 },
        .{ .request = .{ .kind = .Tstat, .fid = 2 }, .kind = .Rstat, .text = "b" },
        .{ .request = .{ .kind = .Tclunk, .fid = 2 }, .kind = .Rclunk },
        .{ .request = .{ .kind = .Tattach, .fid = 8, .uname = "ann" }, .kind = .Rattach },
        .{ .request = remove, .kind = .Rwalk, .nwalk = 2 },
        .{ .request = .{ .kind = .Tremove, .fid = 8 }, .kind = .Rremove },
        .{ .request = walk, .kind = .Rwalk, .nwalk = 1 },
    };
    var wire: [2048]u8 = undefined;
    var len: usize = 0;
    for (cases) |case| len += (try case.request.encode(wire[len..])).len;
    var input = Io.Reader.fixed(wire[0..len]);
    var output = Io.Writer.Allocating.init(t.allocator);
    defer output.deinit();
    try tree.serve("tree", &input, &output.writer);
    var replies = Io.Reader.fixed(output.written());
    for (cases) |case| {
        const reply = (try receive(&replies, &wire)).?;
        try t.expectEqual(case.kind, reply.kind);
        switch (reply.kind) {
            .Rerror => try t.expectEqualStrings(case.text, reply.ename),
            .Rstat => try t.expectEqualStrings(case.text, (try p.Stat.decode(reply.stat)).name),
            .Rwalk => try t.expectEqual(case.nwalk, reply.nwalk),
            .Rread => if (case.text.len == 0) {
                try t.expectEqual(0, reply.data.len);
            } else {
                try t.expectEqual(65, reply.data.len);
                try t.expectEqualStrings(case.text, (try p.Stat.decode(reply.data)).name);
            },
            else => {},
        }
    }
    try t.expectEqual(0, replies.bufferedLen());
}

test "lib9p tree callbacks bound file IO and only advance versions after successful writes" {
    const t = std.testing;
    const Hooks = struct {
        fn create(c: *Tree.Call) !?[]const u8 {
            c.created = try c.file.createfile(c.input.name, c.user, c.input.perm, c.file.aux);
            return null;
        }
        fn open(c: *Tree.Call) !?[]const u8 {
            if (c.input.mode == 1) return "open rejected";
            if (c.input.mode & 16 != 0) c.file.dir.length = 0;
            return null;
        }
        fn write(c: *Tree.Call) !?[]const u8 {
            if (c.input.offset == 900) return "write rejected";
            if (c.input.offset == 800) {
                c.count = 2;
                return null;
            }
            const bytes: *[104]u8 = @ptrCast(c.file.aux.?);
            try t.expectEqual(bytes.len, c.input.count);
            try t.expectEqual(bytes.len, c.input.data.len);
            @memcpy(bytes, c.input.data);
            c.count = c.input.count;
            c.file.dir.length = c.count;
            return null;
        }
        fn read(c: *Tree.Call) !?[]const u8 {
            const bytes: *[104]u8 = @ptrCast(c.file.aux.?);
            const result = readBuf(bytes[0..@intCast(c.file.dir.length)], c.input.offset, c.input.count);
            try t.expectEqual(c.data.len, c.input.count);
            @memcpy(c.data[0..result.len], result);
            c.count = @intCast(result.len);
            return null;
        }
    };
    const tree = try Tree.init(t.io, t.allocator, "ann", "staff", 0o755, null);
    defer tree.deinit();
    tree.callbacks = .{ .create = Hooks.create, .open = Hooks.open, .read = Hooks.read, .write = Hooks.write };
    var data: [104]u8 = undefined;
    tree.root.aux = &data;
    const payload: [105]u8 = @splat('a');
    const attach = Msg{ .kind = .Tattach, .fid = 1, .uname = "ann" };
    const stat = Msg{ .kind = .Tstat, .fid = 1 };
    var walk = Msg{ .kind = .Twalk, .fid = 1, .newfid = 1, .nwalk = 1 };
    walk.names[0] = "x";
    const cases = [_]struct { request: Msg, kind: p.Kind, reason: []const u8 = "", count: u32 = 0, version: u32 = 0 }{
        .{ .request = .{ .kind = .Tversion, .version = "9P2000", .msize = 128 }, .kind = .Rversion },
        .{ .request = .{ .kind = .Tattach, .fid = 2, .uname = "bob" }, .kind = .Rattach },
        .{ .request = .{ .kind = .Tcreate, .fid = 2, .name = "x", .perm = 0o600, .mode = 2 }, .kind = .Rerror, .reason = "permission denied" },
        .{ .request = attach, .kind = .Rattach },
        .{ .request = .{ .kind = .Tcreate, .fid = 1, .name = "x", .perm = 0o600, .mode = 2 }, .kind = .Rcreate },
        .{ .request = .{ .kind = .Twrite, .fid = 1, .data = &payload }, .kind = .Rwrite, .count = 104 },
        .{ .request = stat, .kind = .Rstat, .count = 104, .version = 1 },
        .{ .request = .{ .kind = .Tread, .fid = 1, .count = 512 }, .kind = .Rread, .count = 104 },
        .{ .request = .{ .kind = .Twrite, .fid = 1, .offset = 900, .data = "bad" }, .kind = .Rerror, .reason = "write rejected" },
        .{ .request = stat, .kind = .Rstat, .count = 104, .version = 1 },
        .{ .request = .{ .kind = .Twrite, .fid = 1, .offset = 800, .data = "short" }, .kind = .Rwrite, .count = 2 },
        .{ .request = stat, .kind = .Rstat, .count = 104, .version = 2 },
        .{ .request = .{ .kind = .Tclunk, .fid = 1 }, .kind = .Rclunk },
        .{ .request = attach, .kind = .Rattach },
        .{ .request = walk, .kind = .Rwalk },
        .{ .request = .{ .kind = .Topen, .fid = 1, .mode = 1 }, .kind = .Rerror, .reason = "open rejected" },
        .{ .request = .{ .kind = .Topen, .fid = 1, .mode = 18 }, .kind = .Ropen },
        .{ .request = stat, .kind = .Rstat, .version = 2 },
        .{ .request = .{ .kind = .Tread, .fid = 1, .count = 12 }, .kind = .Rread },
    };
    var wire: [1024]u8 = undefined;
    var len: usize = 0;
    for (cases) |case| len += (try case.request.encode(wire[len..])).len;
    var input = Io.Reader.fixed(wire[0..len]);
    var output = Io.Writer.Allocating.init(t.allocator);
    defer output.deinit();
    try tree.serve("ramfs", &input, &output.writer);
    var replies = Io.Reader.fixed(output.written());
    for (cases) |case| {
        const reply = (try receive(&replies, &wire)).?;
        try t.expectEqual(case.kind, reply.kind);
        switch (reply.kind) {
            .Rerror => try t.expectEqualStrings(case.reason, reply.ename),
            .Rread => try t.expectEqualSlices(u8, payload[0..case.count], reply.data),
            .Rwrite => try t.expectEqual(case.count, reply.count),
            .Rstat => {
                const entry = try p.Stat.decode(reply.stat);
                try t.expectEqual(case.count, entry.length);
                try t.expectEqual(case.version, entry.qid.version);
            },
            else => {},
        }
    }
    try t.expectEqual(0, replies.bufferedLen());
}

test "lib9p flush callback may cancel, queue, or delay past tag reuse" {
    const t = std.testing;
    const Server = Responder(FidPool(struct {}).Fid);
    const Service = struct {
        held: ?*Server.Request = null,
        delayed: ?*Server.Request = null,
        calls: usize = 0,
        fn dispatch(s: *@This(), server: *Server, req: *Server.Request, msg: *const Msg) !?Msg {
            switch (msg.kind) {
                .Tattach => return .{ .kind = .Rattach },
                .Topen => return .{ .kind = .Ropen },
                .Tread => {
                    if (req.id == 20) {
                        try server.respond(s.delayed.?, .{ .kind = .Rflush });
                        s.delayed = null;
                        try server.respond(s.held.?, .{ .kind = .Rerror, .ename = "reused" });
                        s.held = null;
                        return .{ .kind = .Rread };
                    }
                    s.held = req;
                    return null;
                },
                else => return error.UnexpectedMessage,
            }
        }
        fn flush(s: *@This(), server: *Server, req: *Server.Request, old: *Server.Request) !?Msg {
            try t.expectEqual(req.value.input.oldtag, old.id);
            try t.expectEqual(old.id, old.value.input.tag);
            s.calls += 1;
            switch (req.id) {
                8, 9, 15 => {},
                12, 14 => {
                    try t.expect(s.held.? == old);
                    try server.respond(s.held.?, .{ .kind = .Rerror, .ename = if (req.id == 12) "cancelled" else "finished" });
                    s.held = null;
                    if (req.id == 14) {
                        s.delayed = req;
                        return null;
                    }
                },
                else => return error.UnexpectedFlush,
            }
            return .{ .kind = .Rflush };
        }
    };
    const read = Msg{ .kind = .Tread, .tag = 7, .fid = 1, .count = 20 };
    var wire: [512]u8 = undefined;
    var len: usize = 0;
    for ([_]Msg{
        .{ .kind = .Tversion, .tag = p.notag, .version = "9P2000", .msize = 256 },
        .{ .kind = .Tattach, .tag = 1, .fid = 1 },
        .{ .kind = .Topen, .tag = 2, .fid = 1 },
        read,
        .{ .kind = .Tflush, .tag = 8, .oldtag = 7 },
        .{ .kind = .Tflush, .tag = 9, .oldtag = 8 },
        .{ .kind = .Tflush, .tag = 10, .oldtag = 99 },
        .{ .kind = .Tflush, .tag = 11, .oldtag = 11 },
        .{ .kind = .Tflush, .tag = 15, .oldtag = 11 },
        .{ .kind = .Tflush, .tag = 12, .oldtag = 7 },
        read,
        .{ .kind = .Tflush, .tag = 14, .oldtag = 7 },
        read,
        .{ .kind = .Tread, .tag = 20, .fid = 1, .count = 20 },
    }) |msg| len += (try msg.encode(wire[len..])).len;
    var input = Io.Reader.fixed(wire[0..len]);
    var output = Io.Writer.Allocating.init(t.allocator);
    defer output.deinit();
    var server = Server.init(t.io, t.allocator, &output.writer);
    defer server.deinit();
    var service = Service{};
    try server.serve(&input, &service, .{ .dispatch = Service.dispatch, .flush = Service.flush });
    try t.expectEqual(5, service.calls);
    var response = Io.Reader.fixed(output.written());
    const reasons = [_][]const u8{ "cancelled", "finished", "reused" };
    var errors: usize = 0;
    for ([_]u16{ p.notag, 1, 2, 10, 7, 8, 9, 12, 7, 14, 7, 20 }) |tag| {
        const reply = (try receive(&response, &wire)).?;
        try t.expectEqual(tag, reply.tag);
        switch (tag) {
            p.notag => try t.expectEqual(.Rversion, reply.kind),
            1 => try t.expectEqual(.Rattach, reply.kind),
            2 => try t.expectEqual(.Ropen, reply.kind),
            7 => {
                try t.expectEqualStrings(reasons[errors], reply.ename);
                errors += 1;
            },
            20 => try t.expectEqual(.Rread, reply.kind),
            else => try t.expectEqual(.Rflush, reply.kind),
        }
    }
    try t.expectEqual(0, response.bufferedLen());
}

test "lib9p responder uses C wire strings and bounded NUL-terminated binary writes" {
    const t = std.testing;
    const Server = Responder(FidPool(struct {}).Fid);
    const Hooks = struct {
        fn dispatch(_: void, _: *Server, _: *Server.Request, msg: *const Msg) !?Msg {
            switch (msg.kind) {
                .Tattach => {
                    try t.expectEqualStrings("ann", msg.uname);
                    try t.expectEqualStrings("name", msg.aname);
                    return .{ .kind = .Rattach };
                },
                .Twalk => {
                    try t.expectEqualStrings("x", msg.names[0]);
                    return .{ .kind = .Rwalk, .nwalk = 1 };
                },
                .Topen => return .{ .kind = .Ropen },
                .Twrite => {
                    try t.expectEqual(msg.count, msg.data.len);
                    try t.expectEqual(0, msg.data.ptr[msg.data.len]);
                    if (msg.count == 0) return .{ .kind = .Rerror, .ename = "empty\x00unused" };
                    if (msg.count == 3) try t.expectEqualStrings("x\x00y", msg.data);
                    return .{ .kind = .Rwrite, .count = msg.count };
                },
                .Tread => {
                    try t.expectEqual(104, msg.count);
                    return .{ .kind = .Rread, .data = "x\x00y" };
                },
                else => return error.UnexpectedMessage,
            }
        }
    };
    const data: [105]u8 = @splat('a');
    var walk = Msg{ .kind = .Twalk, .fid = 1, .newfid = 2, .nwalk = 1 };
    walk.names[0] = "x\x00long";
    var wire: [512]u8 = undefined;
    var len: usize = 0;
    for ([_]Msg{
        .{ .kind = .Tversion, .version = "9P2000", .msize = 128 },
        .{ .kind = .Tattach, .fid = 1, .uname = "ann\x00other", .aname = "name\x00tail" },
        walk,
        .{ .kind = .Topen, .fid = 2, .mode = 2 },
        .{ .kind = .Twrite, .fid = 2, .data = "x\x00y" },
        .{ .kind = .Twrite, .fid = 2, .data = &data },
        .{ .kind = .Twrite, .fid = 2 },
        .{ .kind = .Tread, .fid = 2, .count = 900 },
    }) |msg| len += (try msg.encode(wire[len..])).len;
    var input = Io.Reader.fixed(wire[0..len]);
    var output = Io.Writer.Allocating.init(t.allocator);
    defer output.deinit();
    var server = Server.init(t.io, t.allocator, &output.writer);
    defer server.deinit();
    try server.serve(&input, {}, .{ .dispatch = Hooks.dispatch });
    var replies = Io.Reader.fixed(output.written());
    for ([_]p.Kind{ .Rversion, .Rattach, .Rwalk, .Ropen, .Rwrite, .Rwrite, .Rerror, .Rread }, 0..) |kind, i| {
        const reply = (try receive(&replies, &wire)).?;
        try t.expectEqual(kind, reply.kind);
        if (kind == .Rwrite) try t.expectEqual(if (i == 4) @as(u32, 3) else 104, reply.count);
        if (kind == .Rerror) try t.expectEqualStrings("empty", reply.ename);
        if (kind == .Rread) try t.expectEqualStrings("x\x00y", reply.data);
    }
    try t.expectEqual(0, replies.bufferedLen());
}
