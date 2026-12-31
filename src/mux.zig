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
        };
        io: Io,
        transport: *Transport,
        slots: []Slot,
        first: u32,
        next: usize = 0,
        lock: Io.Mutex = .init,
        write_lock: Io.Mutex = .init,
        changed: Io.Condition = .init,
        receiving: bool = false,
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
                    s.state = .free;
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
                        s.state = .free;
                        m.changed.broadcast(m.io);
                        return s.reply;
                    }
                    if (m.failure) |err| return err;
                    if (m.receiving) {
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
        pub fn deinit(m: *Self, a: Alloc) void {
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
                if (@as(anyerror, err) != error.Canceled) m.failure = err;
                return err;
            } orelse {
                if (!block) return false;
                m.failure = error.EndOfStream;
                return error.EndOfStream;
            };
            const i = @as(u32, reply.tag) -% m.first;
            if (i < m.slots.len) {
                const s = &m.slots[i];
                switch (s.state) {
                    .pending => {
                        s.reply = reply;
                        s.state = .done;
                        return true;
                    },
                    .abandoned => s.state = .free,
                    else => {},
                }
            }
            m.transport.discard(reply);
            return true;
        }
        fn reserve(m: *Self) !Rpc {
            try m.lock.lock(m.io);
            defer m.lock.unlock(m.io);
            while (true) {
                if (m.failure) |err| return err;
                var abandoned = false;
                for (0..m.slots.len) |_| {
                    const i = m.next;
                    m.next = (i + 1) % m.slots.len;
                    const s = &m.slots[i];
                    if (s.state == .abandoned) abandoned = true;
                    if (s.state != .free) continue;
                    s.state = .pending;
                    s.generation +%= 1;
                    return .{ .mux = m, .tag = m.first + @as(u32, @intCast(i)), .generation = s.generation };
                }
                if (abandoned and !m.receiving) {
                    _ = try m.pump(true);
                } else try m.changed.wait(m.io, &m.lock);
            }
        }
        pub fn start(m: *Self, request: Request) !Rpc {
            const r = try m.reserve();
            errdefer {
                m.lock.lockUncancelable(m.io);
                defer m.lock.unlock(m.io);
                const s = &m.slots[r.tag - m.first];
                if (s.state == .done) m.transport.discard(s.reply);
                s.state = .free;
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
    try t.expectEqual(a.tag, c.tag);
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
