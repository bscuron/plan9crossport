// Synchronous 9P2000 request dispatch, usable on stdio or a posted stream.
const std = @import("std");
const Io = std.Io;
const p = @import("ninep.zig");
const Msg = p.Message;
pub const max_frame = 8192 + 24;

pub const Options = struct {
    debug_name: ?[]const u8 = null,
    /// Protect shared state while handling the request and serializing any
    /// borrowed reply data. Transport reads and writes run outside the lock.
    mutex: ?*Io.Mutex = null,
    /// For Unix sockets, flush a complete Ropenfd before its control byte.
    descriptor: ?struct { writer: *Io.net.Stream.Writer, pending: *?Io.net.Stream } = null,
};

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
    while (try receive(in, input[0..limit])) |t| {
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
            } = .{},
            allocator: std.mem.Allocator,
            destroy: ?Destroy,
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
                f.allocator.destroy(f);
            }
        };

        io: Io,
        allocator: std.mem.Allocator,
        destroy: ?Destroy = null,
        mutex: Io.Mutex = .init,
        map: std.AutoHashMapUnmanaged(Key, *Entry) = .empty,

        /// On success the caller must close its reference. As in allocfid and allocreq,
        /// a duplicate destroys the unused blank entry and returns null.
        pub fn alloc(pool: *Pool, id: Key) !?*Entry {
            const f = try pool.allocator.create(Entry);
            f.* = .{ .id = id, .allocator = pool.allocator, .destroy = pool.destroy };
            var inserted = false;
            defer if (!inserted) f.close();
            pool.mutex.lockUncancelable(pool.io);
            defer pool.mutex.unlock(pool.io);
            const result = try pool.map.getOrPut(pool.allocator, id);
            if (result.found_existing) return null;
            result.value_ptr.* = f.retain();
            inserted = true;
            return f;
        }

        pub fn lookup(pool: *Pool, id: Key) ?*Entry {
            pool.mutex.lockUncancelable(pool.io);
            defer pool.mutex.unlock(pool.io);
            const f = pool.map.get(id) orelse return null;
            return f.retain();
        }

        /// Return the map's reference. The number can be reused immediately.
        pub fn remove(pool: *Pool, id: Key) ?*Entry {
            pool.mutex.lockUncancelable(pool.io);
            defer pool.mutex.unlock(pool.io);
            const pair = pool.map.fetchRemove(id) orelse return null;
            return pair.value;
        }

        /// Drop all map references outside the lock, leaving an empty pool.
        pub fn deinit(pool: *Pool) void {
            pool.mutex.lockUncancelable(pool.io);
            var old = pool.map;
            pool.map = .empty;
            pool.mutex.unlock(pool.io);
            defer old.deinit(pool.allocator);
            var it = old.valueIterator();
            while (it.next()) |f| f.*.close();
        }
    };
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
