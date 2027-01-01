// Multiplex requests on a tagged connection. A transport exposes send(tag,
// request), receive(block) and discard(reply). Replies have a numeric tag
// and must own their data until consumed or discarded.
const std = @import("std");
const Io = std.Io;
const Alloc = std.mem.Allocator;
pub fn Mux(comptime Request: type, comptime Reply: type, comptime Transport: type) type {
    return struct {
        const Self = @This();
        const Slot = struct {
            generation: usize = 0,
            state: enum { free, pending, abandoned, done } = .free,
            reply: Reply = undefined,
            request: Request = undefined,
            queued: bool = false,
            next: ?usize = null,
        };
        io: Io,
        transport: *Transport,
        slots: []Slot,
        first: u32,
        active: usize = 1,
        next: usize = 0,
        lock: Io.Mutex = .init,
        write_lock: Io.Mutex = .init,
        changed: Io.Condition = .init,
        receiving: bool = false,
        workers: Io.Group = .init,
        dedicated: bool = false,
        head: ?usize = null,
        tail: ?usize = null,
        failure: ?anyerror = null,

        pub const Rpc = struct {
            mux: *Self,
            tag: u32,
            generation: usize,
            fn slot(r: Rpc) !*Slot {
                const i = r.tag -% r.mux.first;
                if (i >= r.mux.slots.len) return error.InvalidTag;
                const s = &r.mux.slots[i];
                if (s.generation != r.generation or s.state == .free or s.state == .abandoned) return error.StaleRpc;
                return s;
            }
            pub fn finish(r: Rpc) !Reply {
                return (try r.poll(true)).?;
            }
            pub fn canFinish(r: Rpc) !?Reply {
                return r.poll(false);
            }
            /// Keep the tag reserved until its late reply has been discarded.
            pub fn cancel(r: Rpc) void {
                const m = r.mux;
                m.lock.lockUncancelable(m.io);
                defer m.lock.unlock(m.io);
                const s = r.slot() catch return;
                if (s.state == .done) {
                    m.transport.discard(s.reply);
                    m.releaseTag(r.tag - m.first);
                } else s.state = .abandoned;
                m.changed.broadcast(m.io);
            }
            fn poll(r: Rpc, block: bool) !?Reply {
                const m = r.mux;
                try m.lock.lock(m.io);
                defer m.lock.unlock(m.io);
                while (true) {
                    const s = try r.slot();
                    if (s.state == .done) {
                        m.releaseTag(r.tag - m.first);
                        m.changed.broadcast(m.io);
                        return s.reply;
                    }
                    if (m.failure) |err| return err;
                    if (m.dedicated or m.receiving) {
                        if (!block) return null;
                        try m.changed.wait(m.io, &m.lock);
                    } else if (!try m.pump(block)) return null;
                }
            }
        };
        pub fn init(io: Io, a: Alloc, transport: *Transport, first: u32, limit: u32) !Self {
            if (first >= limit) return error.BadTagRange;
            const slots = try a.alloc(Slot, limit - first);
            @memset(slots, .{});
            return .{ .io = io, .transport = transport, .slots = slots, .first = first };
        }
        /// Start libmux's dedicated writer and reader on an idle mux.
        /// Keep the mux at a stable address through deinit. Transport I/O
        /// must support cancellation and simultaneous reads and writes.
        pub fn startWorkers(m: *Self) !void {
            try m.lock.lock(m.io);
            defer m.lock.unlock(m.io);
            if (m.dedicated or m.receiving) return error.Busy;
            if (m.failure) |err| return err;
            for (m.slots) |s| if (s.state != .free) return error.Busy;
            try m.workers.concurrent(m.io, writer, .{m});
            errdefer {
                // A failed second spawn must leave synchronous RPC usable.
                m.lock.unlock(m.io);
                m.workers.cancel(m.io);
                m.lock.lockUncancelable(m.io);
            }
            try m.workers.concurrent(m.io, reader, .{m});
            m.dedicated = true;
        }
        fn reader(m: *Self) void {
            m.lock.lockUncancelable(m.io);
            defer m.lock.unlock(m.io);
            while (m.failure == null) {
                _ = m.pump(true) catch |err| {
                    if (m.failure == null) m.failure = err;
                    return;
                };
            }
        }
        fn writer(m: *Self) void {
            m.lock.lockUncancelable(m.io);
            defer m.lock.unlock(m.io);
            while (m.failure == null and m.dedicated) {
                const i = m.head orelse {
                    m.changed.wait(m.io, &m.lock) catch return;
                    continue;
                };
                const s = &m.slots[i];
                m.head = s.next;
                if (m.head == null) m.tail = null;
                s.queued = false;
                const request = s.request;
                m.lock.unlock(m.io);
                const result = m.transport.send(m.first + @as(u32, @intCast(i)), request);
                m.lock.lockUncancelable(m.io);
                result catch |err| {
                    if (m.failure == null) m.failure = err;
                    m.changed.broadcast(m.io);
                    return;
                };
            }
        }
        pub fn deinit(m: *Self, a: Alloc) void {
            if (m.dedicated) {
                m.lock.lockUncancelable(m.io);
                m.failure = error.Canceled;
                m.lock.unlock(m.io);
                m.workers.cancel(m.io);
            }
            for (m.slots) |s| if (s.state == .done) m.transport.discard(s.reply);
            a.free(m.slots);
            m.* = undefined;
        }
        // Called with lock held. Only one caller may read the transport at
        // a time, while new sends and retrieval of ready replies can proceed.
        fn pump(m: *Self, block: bool) !bool {
            m.receiving = true;
            m.lock.unlock(m.io);
            const result = m.transport.receive(block);
            m.lock.lockUncancelable(m.io);
            m.receiving = false;
            defer m.changed.broadcast(m.io);
            const reply = result catch |err| {
                if (m.failure == null and @as(anyerror, err) != error.Canceled) m.failure = err;
                return err;
            } orelse {
                if (!block) return false;
                if (m.failure == null) m.failure = error.EndOfStream;
                return error.EndOfStream;
            };
            const i = @as(u32, reply.tag) -% m.first;
            if (i < m.slots.len) {
                const s = &m.slots[i];
                if (s.queued) {
                    m.transport.discard(reply);
                    return true;
                }
                switch (s.state) {
                    .pending => {
                        s.reply = reply;
                        s.state = .done;
                        return true;
                    },
                    .abandoned => m.releaseTag(i),
                    else => {},
                }
            }
            m.transport.discard(reply);
            return true;
        }
        fn releaseTag(m: *Self, i: usize) void {
            m.slots[i].state = .free;
            m.next = i;
        }
        fn reserve(m: *Self, request: Request) !Rpc {
            try m.lock.lock(m.io);
            defer m.lock.unlock(m.io);
            while (true) {
                if (m.failure) |err| return err;
                var abandoned = false;
                // gettag starts at the most recently released tag, then
                // wraps within the active table before growing it.
                for (0..m.active) |offset| {
                    const i = (m.next + offset) % m.active;
                    const s = &m.slots[i];
                    if (s.state == .abandoned) abandoned = true;
                    if (s.state != .free) continue;
                    s.state = .pending;
                    s.generation +%= 1;
                    if (m.dedicated) {
                        // The reserved tag owns its FIFO node until a reply
                        // arrives, even when the caller cancels before send.
                        s.request = request;
                        s.queued = true;
                        s.next = null;
                        if (m.tail) |last| m.slots[last].next = i else m.head = i;
                        m.tail = i;
                        m.changed.broadcast(m.io);
                    }
                    return .{ .mux = m, .tag = m.first + @as(u32, @intCast(i)), .generation = s.generation };
                }
                if (m.active < m.slots.len) {
                    m.next = m.active;
                    m.active = @min(m.active *| 2, m.slots.len);
                    continue;
                }
                if (abandoned and !m.dedicated and !m.receiving) {
                    _ = try m.pump(true);
                } else try m.changed.wait(m.io, &m.lock);
            }
        }
        /// Worker mode copies the request by value. Referenced storage must
        /// remain valid until the send finishes, even after cancellation.
        pub fn start(m: *Self, request: Request) !Rpc {
            const r = try m.reserve(request);
            if (m.dedicated) return r;
            errdefer {
                m.lock.lockUncancelable(m.io);
                defer m.lock.unlock(m.io);
                const s = &m.slots[r.tag - m.first];
                if (s.state == .done) m.transport.discard(s.reply);
                m.releaseTag(r.tag - m.first);
                m.changed.broadcast(m.io);
            }
            try m.write_lock.lock(m.io);
            defer m.write_lock.unlock(m.io);
            try m.transport.send(r.tag, request);
            return r;
        }
        pub fn rpc(m: *Self, request: Request) !Reply {
            const r = try m.start(request);
            errdefer r.cancel();
            return r.finish();
        }
    };
}

const Response = struct { tag: u32, value: u32 };
const Mock = struct {
    stack: [8]Response = undefined,
    n: usize = 0,
    paused: bool = false,
    dropped: usize = 0,
    fn send(m: *Mock, tag: u32, value: u32) !void {
        if (value == 0) return error.WriteFailed;
        m.stack[m.n] = .{ .tag = tag, .value = value };
        m.n += 1;
    }
    fn receive(m: *Mock, block: bool) anyerror!?Response {
        if (m.n == 0 or (!block and m.paused)) return null;
        m.n -= 1;
        return m.stack[m.n];
    }
    fn discard(m: *Mock, _: Response) void {
        m.dropped += 1;
    }
};
test "mux handles reversed replies, failure, tag reuse and stale handles" {
    const t = std.testing;
    var peer = Mock{};
    var m = try Mux(u32, Response, Mock).init(t.io, t.allocator, &peer, 4, 6);
    defer m.deinit(t.allocator);
    const a = try m.start(11);
    const b = try m.start(22);
    peer.paused = true;
    try t.expectEqual(@as(?Response, null), try a.canFinish());
    try t.expectEqual(11, (try a.finish()).value);
    try t.expectEqual(22, (try b.canFinish()).?.value);
    const c = try m.start(33);
    try t.expectEqual(b.tag, c.tag);
    try t.expectError(error.StaleRpc, a.finish());
    try t.expectEqual(33, (try c.finish()).value);
    try t.expectError(error.WriteFailed, m.start(0));
    try t.expectEqual(44, (try m.rpc(44)).value);
}
test "cancelled RPC drains before reusing the only tag" {
    const t = std.testing;
    var peer = Mock{};
    var m = try Mux(u32, Response, Mock).init(t.io, t.allocator, &peer, 7, 8);
    defer m.deinit(t.allocator);
    (try m.start(1)).cancel();
    try t.expectEqual(2, (try m.rpc(2)).value);
    try t.expectEqual(1, peer.dropped);
    const r = try m.start(3);
    peer.n = 0;
    try t.expectError(error.EndOfStream, r.finish());
    try t.expectError(error.EndOfStream, m.start(4));
}

const Peer = struct {
    sending_second: Io.Event = .unset,
    sent: Io.Queue(Response) = .init(&.{}),
    replies: Io.Queue(Response) = .init(&.{}),
    dropped: usize = 0,

    fn send(p: *Peer, tag: u32, value: u32) !void {
        if (value == 0) return error.WriteFailed;
        if (value == 12) p.sending_second.set(std.testing.io);
        try p.sent.putOne(std.testing.io, .{ .tag = tag, .value = value });
    }
    fn receive(p: *Peer, block: bool) !?Response {
        try std.testing.expect(block);
        return p.replies.getOne(std.testing.io) catch |err| switch (err) {
            error.Closed => null,
            else => return err,
        };
    }
    fn discard(p: *Peer, _: Response) void {
        p.dropped += 1;
    }
};

test "mux workers queue sends, dispatch reversed replies and drain canceled tags" {
    const t = std.testing;
    var peer = Peer{};
    var m = try Mux(u32, Response, Peer).init(t.io, t.allocator, &peer, 3, 5);
    defer m.deinit(t.allocator);
    try m.startWorkers();
    try t.expectError(error.Busy, m.startWorkers());
    // Both starts must complete before the unbuffered send can proceed.
    const a = try m.start(41);
    const b = try m.start(42);
    try t.expectEqual(null, try a.canFinish());
    const first = try peer.sent.getOne(t.io);
    const second = try peer.sent.getOne(t.io);
    try t.expectEqual(a.tag, first.tag);
    try t.expectEqual(b.tag, second.tag);
    try peer.replies.putOne(t.io, second);
    try peer.replies.putOne(t.io, first);
    try t.expectEqual(41, (try a.finish()).value);
    try t.expectEqual(42, (try b.canFinish()).?.value);
    // Pinned muxprocs assigns 3 and 4, then reuses 4 after
    // muxrpccanfinish consumes the replies in request order.
    try t.expectEqual(3, a.tag);
    try t.expectEqual(4, b.tag);
    const c = try m.start(43);
    try t.expectEqual(4, c.tag);
    const d = try m.start(44);
    d.cancel();
    _ = try peer.sent.getOne(t.io);
    try peer.replies.putOne(t.io, try peer.sent.getOne(t.io));
    const e = try m.start(45);
    try t.expectEqual(d.tag, e.tag);
    try t.expectEqual(1, peer.dropped);
    try peer.replies.putOne(t.io, try peer.sent.getOne(t.io));
    try t.expectEqual(45, (try e.finish()).value);
    peer.replies.close(t.io);
    try t.expectError(error.EndOfStream, c.finish());
    try t.expectError(error.EndOfStream, m.start(46));
}

test "mux worker send failure wakes waiters and shutdown cancels blocked receive" {
    const t = std.testing;
    var peer = Peer{};
    var m = try Mux(u32, Response, Peer).init(t.io, t.allocator, &peer, 0, 1);
    defer m.deinit(t.allocator);
    try m.startWorkers();
    const r = try m.start(0);
    try t.expectError(error.WriteFailed, r.finish());
    try t.expectError(error.WriteFailed, m.start(1));
}

test "mux worker shutdown interrupts a blocked writer and reader" {
    const t = std.testing;
    var peer = Peer{};
    var m = try Mux(u32, Response, Peer).init(t.io, t.allocator, &peer, 0, 2);
    defer m.deinit(t.allocator);
    try m.startWorkers();
    const first = try m.start(11);
    _ = try m.start(12);
    try peer.replies.putOne(t.io, try peer.sent.getOne(t.io));
    try t.expectEqual(11, (try first.finish()).value);
    // No consumer for send 12, and no reply for the reader.
    try peer.sending_second.wait(t.io);
}
