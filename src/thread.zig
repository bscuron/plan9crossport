// Plan 9 channels with typed endpoints. A set of channels sharing a Domain
// may participate in a single alt, even if their element types differ.
const std = @import("std");
const Io = std.Io;
pub const Lock = @import("locks.zig").Lock;
pub const QLock = @import("locks.zig").QLock;
pub const Rendez = @import("locks.zig").Rendez;
pub const RWLock = @import("locks.zig").RWLock;
pub const Processes = @import("threadspawn.zig");
pub const Waitmsg = Processes.Waitmsg;
pub const Ioproc = @import("ioproc.zig");

pub const Ref = struct {
    count: std.atomic.Value(isize) = .init(0),
    pub fn incref(r: *Ref) isize {
        return r.count.fetchAdd(1, .monotonic) + 1;
    }
    pub fn decref(r: *Ref) isize {
        return r.count.fetchSub(1, .acq_rel) - 1;
    }
};

pub const Alt = struct {
    domain: *Domain,
    channel: *anyopaque,
    value: *const anyopaque,
    direction: enum { send, recv },
    transfer: *const fn (Alt, ?Alt) bool,
};

const Waiter = struct {
    ops: []const ?Alt,
    ready: Io.Condition = .init,
    chosen: ?usize = null,
    next: ?*Waiter = null,
    prev: ?*Waiter = null,
};
pub const Domain = struct {
    io: Io,
    lock: Io.Mutex = .init,
    first: ?*Waiter = null,
    last: ?*Waiter = null,
    turn: usize = 0,

    fn unlink(d: *Domain, w: *Waiter) void {
        if (w.prev) |p| p.next = w.next else d.first = w.next;
        if (w.next) |n| n.prev = w.prev else d.last = w.prev;
    }
    fn attempt(d: *Domain, op: Alt) bool {
        // A queued receiver implies an empty buffer. A queued sender implies
        // a full one. A paired transfer preserves FIFO order in both cases.
        var cursor = d.first;
        while (cursor) |w| : (cursor = w.next) {
            if (w.chosen != null) continue;
            for (w.ops, 0..) |entry, i| {
                const peer = entry orelse continue;
                if (peer.channel != op.channel or peer.direction == op.direction) continue;
                if (op.transfer(op, peer)) {
                    w.chosen = i;
                    w.ready.signal(d.io);
                    return true;
                }
            }
        }
        return op.transfer(op, null);
    }
    /// Null entries are disabled alternatives. All argument pointers must
    /// stay valid until the call returns. Each successful alt commits once.
    pub fn alt(d: *Domain, ops: []const ?Alt, block: bool) !?usize {
        var enabled = false;
        for (ops) |entry| if (entry) |op| {
            if (op.domain != d) return error.MixedDomains;
            enabled = true;
        };
        if (!enabled) return if (block) error.NoAlternatives else null;
        try d.lock.lock(d.io);
        defer d.lock.unlock(d.io);
        const start = d.turn % ops.len;
        d.turn +%= 1;
        for (0..ops.len) |n| {
            const i = (start + n) % ops.len;
            if (d.attempt(ops[i] orelse continue)) return i;
        }
        if (!block) return null;
        var wait = Waiter{ .ops = ops, .prev = d.last };
        if (d.last) |tail| tail.next = &wait else d.first = &wait;
        d.last = &wait;
        defer d.unlink(&wait);
        while (wait.chosen == null) {
            wait.ready.wait(d.io, &d.lock) catch |err| {
                // A matching operation may have committed before cancellation
                // reacquired the lock. Report the completed transfer then.
                if (wait.chosen == null) return err;
            };
        }
        return wait.chosen;
    }
};

pub fn Channel(comptime T: type) type {
    return struct {
        const Self = @This();
        domain: *Domain,
        buffer: []T,
        count: usize = 0,
        head: usize = 0,
        name: []const u8 = "",
        pub fn init(domain: *Domain, storage: []T) Self {
            return .{ .domain = domain, .buffer = storage };
        }
        fn pop(c: *Self) T {
            const v = c.buffer[c.head];
            c.head = (c.head + 1) % c.buffer.len;
            c.count -= 1;
            return v;
        }
        fn push(c: *Self, v: T) void {
            c.buffer[(c.head + c.count) % c.buffer.len] = v;
            c.count += 1;
        }
        fn transfer(op: Alt, peer: ?Alt) bool {
            const c: *Self = @ptrCast(@alignCast(op.channel));
            const snd = if (op.direction == .send) op else peer;
            const rcv = if (op.direction == .recv) op else peer;
            const input: ?*const T = if (snd) |s| @ptrCast(@alignCast(s.value)) else null;
            if (rcv) |r| {
                const output: *T = @ptrCast(@alignCast(@constCast(r.value)));
                if (c.count != 0) {
                    const first = c.pop();
                    if (input) |v| c.push(v.*);
                    output.* = first;
                } else if (input) |v| output.* = v.* else return false;
            } else {
                if (c.count == c.buffer.len) return false;
                c.push(input.?.*);
            }
            return true;
        }
        pub fn sending(c: *Self, v: *const T) Alt {
            return .{ .domain = c.domain, .channel = c, .value = v, .direction = .send, .transfer = transfer };
        }
        pub fn receiving(c: *Self, v: *T) Alt {
            return .{ .domain = c.domain, .channel = c, .value = v, .direction = .recv, .transfer = transfer };
        }
        pub fn send(c: *Self, value: T) !void {
            _ = try c.domain.alt(&.{c.sending(&value)}, true);
        }
        pub fn recv(c: *Self) !T {
            var value: T = undefined;
            _ = try c.domain.alt(&.{c.receiving(&value)}, true);
            return value;
        }
        pub fn nbsend(c: *Self, value: T) !bool {
            return try c.domain.alt(&.{c.sending(&value)}, false) != null;
        }
        pub fn nbrecv(c: *Self, value: *T) !bool {
            return try c.domain.alt(&.{c.receiving(value)}, false) != null;
        }
    };
}

test "buffered FIFO, disabled alternatives and mixed payloads" {
    const t = std.testing;
    var d = Domain{ .io = t.io };
    var data: [2]u32 = undefined;
    var q = Channel(u32).init(&d, &data);
    var other = Channel(u8).init(&d, &.{});
    try q.send(3);
    try q.send(4);
    try t.expect(!try q.nbsend(9));
    var num: u32 = 0;
    var byte: u8 = 0;
    try t.expectEqual(@as(?usize, 2), try d.alt(&.{ null, other.receiving(&byte), q.receiving(&num) }, true));
    try t.expectEqual(3, num);
    try q.send(5);
    try t.expectEqual(4, try q.recv());
    try t.expectEqual(5, try q.recv());
    try t.expect(!try q.nbrecv(&num));
}
test "blocking rendezvous chooses once and cancellation unlinks the waiter" {
    const t = std.testing;
    var d = Domain{ .io = t.io };
    var q = Channel(usize).init(&d, &.{});
    var other = Channel(u8).init(&d, &.{});
    const Producer = struct {
        fn run(ch: *Channel(usize)) !void {
            for (0..128) |i| try ch.send(i);
        }
    };
    var sender = try t.io.concurrent(Producer.run, .{&q});
    defer sender.cancel(t.io) catch {};
    for (0..128) |i| {
        var n: usize = 0;
        var b: u8 = 0;
        try t.expectEqual(@as(?usize, 1), try d.alt(&.{ other.receiving(&b), q.receiving(&n) }, true));
        try t.expectEqual(i, n);
    }
    try sender.await(t.io);
    var blocked = try t.io.concurrent(Channel(u8).recv, .{&other});
    try t.expectError(error.Canceled, blocked.cancel(t.io));
    try t.expect(d.first == null and d.last == null);
}
test {
    _ = @import("locks.zig");
    _ = Processes;
    _ = Ioproc;
}
