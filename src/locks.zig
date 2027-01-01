// lib9/qlock.c with the scheduling rules from libthread/thread.c.
const std = @import("std");
const Io = std.Io;

pub const Lock = struct {
    mutex: Io.Mutex = .init,

    pub fn lock(l: *Lock, io: Io) void {
        l.mutex.lockUncancelable(io);
    }

    pub fn canlock(l: *Lock) bool {
        return l.mutex.tryLock();
    }

    pub fn unlock(l: *Lock, io: Io) void {
        l.mutex.unlock(io);
    }
};

// Each waiter lives on the blocked caller's stack. All queue operations
// including notification use the same guard as the enclosing lock.
const Queue = struct {
    const Waiter = struct {
        next: ?*Waiter = null,
        changed: Io.Condition = .init,
        ready: bool = false,
    };
    first: ?*Waiter = null,
    last: ?*Waiter = null,

    fn wait(q: *Queue, io: Io, guard: *Io.Mutex) void {
        var waiter = Waiter{};
        if (q.last) |tail| tail.next = &waiter else q.first = &waiter;
        q.last = &waiter;
        while (!waiter.ready) waiter.changed.waitUncancelable(io, guard);
    }

    fn wake(q: *Queue, io: Io) bool {
        const waiter = q.first orelse return false;
        q.first = waiter.next;
        if (q.first == null) q.last = null;
        waiter.ready = true;
        waiter.changed.signal(io);
        return true;
    }

    fn wakeAll(q: *Queue, io: Io) usize {
        var n: usize = 0;
        while (q.wake(io)) n += 1;
        return n;
    }
};

pub const QLock = struct {
    guard: Io.Mutex = .init,
    held: bool = false,
    waiting: Queue = .{},

    pub fn qlock(l: *QLock, io: Io) void {
        l.guard.lockUncancelable(io);
        defer l.guard.unlock(io);
        if (l.held) l.waiting.wait(io, &l.guard) else l.held = true;
    }

    pub fn canqlock(l: *QLock, io: Io) bool {
        l.guard.lockUncancelable(io);
        defer l.guard.unlock(io);
        if (l.held) return false;
        l.held = true;
        return true;
    }

    // Transfer ownership directly to the oldest waiter.
    fn release(l: *QLock, io: Io) void {
        std.debug.assert(l.held);
        l.held = l.waiting.wake(io);
    }

    pub fn qunlock(l: *QLock, io: Io) void {
        l.guard.lockUncancelable(io);
        defer l.guard.unlock(io);
        l.release(io);
    }
};

/// Hold l across each operation. A sleeping caller releases l and must
/// reacquire it after notification before rsleep returns.
pub const Rendez = struct {
    l: *QLock,
    waiting: Queue = .{},

    pub fn rsleep(r: *Rendez, io: Io) void {
        const l = r.l;
        l.guard.lockUncancelable(io);
        l.release(io);
        r.waiting.wait(io, &l.guard);
        l.guard.unlock(io);
        l.qlock(io);
    }

    pub fn rwakeup(r: *Rendez, io: Io) usize {
        r.l.guard.lockUncancelable(io);
        defer r.l.guard.unlock(io);
        return @intFromBool(r.waiting.wake(io));
    }

    pub fn rwakeupall(r: *Rendez, io: Io) usize {
        r.l.guard.lockUncancelable(io);
        defer r.l.guard.unlock(io);
        return r.waiting.wakeAll(io);
    }
};

pub const RWLock = struct {
    guard: Io.Mutex = .init,
    readers: usize = 0,
    writer: bool = false,
    rwaiting: Queue = .{},
    wwaiting: Queue = .{},

    fn acquire(l: *RWLock, io: Io, comptime write: bool, comptime block: bool) bool {
        l.guard.lockUncancelable(io);
        defer l.guard.unlock(io);
        if (!l.writer and (if (write) l.readers == 0 else l.wwaiting.first == null)) {
            if (write) l.writer = true else l.readers += 1;
            return true;
        }
        if (!block) return false;
        const queue = if (write) &l.wwaiting else &l.rwaiting;
        queue.wait(io, &l.guard);
        return true;
    }

    pub fn rlock(l: *RWLock, io: Io) void {
        _ = l.acquire(io, false, true);
    }

    pub fn canrlock(l: *RWLock, io: Io) bool {
        return l.acquire(io, false, false);
    }

    pub fn wlock(l: *RWLock, io: Io) void {
        _ = l.acquire(io, true, true);
    }

    pub fn canwlock(l: *RWLock, io: Io) bool {
        return l.acquire(io, true, false);
    }

    pub fn runlock(l: *RWLock, io: Io) void {
        l.guard.lockUncancelable(io);
        defer l.guard.unlock(io);
        std.debug.assert(l.readers > 0);
        l.readers -= 1;
        if (l.readers == 0) l.writer = l.wwaiting.wake(io);
    }

    pub fn wunlock(l: *RWLock, io: Io) void {
        l.guard.lockUncancelable(io);
        defer l.guard.unlock(io);
        std.debug.assert(l.writer and l.readers == 0);
        // A blocked writer prevents new reads, but each completed write
        // gives all previously queued readers a turn before the next writer.
        l.readers = l.rwaiting.wakeAll(io);
        l.writer = l.readers == 0 and l.wwaiting.wake(io);
    }
};

fn waitQueued(guard: *Io.Mutex, queue: *Queue, count: usize) void {
    while (true) {
        guard.lockUncancelable(std.testing.io);
        var n: usize = 0;
        var current = queue.first;
        while (current) |w| : (current = w.next) n += 1;
        guard.unlock(std.testing.io);
        if (n == count) return;
        std.Thread.yield() catch {};
    }
}

test "lock probes and FIFO queued ownership transfer" {
    const t = std.testing;
    const io = t.io;
    var plain: Lock = .{};
    plain.lock(io);
    try t.expect(!plain.canlock());
    plain.unlock(io);
    try t.expect(plain.canlock());
    plain.unlock(io);

    var l: QLock = .{};
    try t.expect(l.canqlock(io));
    var first = try io.concurrent(QLock.qlock, .{ &l, io });
    waitQueued(&l.guard, &l.waiting, 1);
    var second = try io.concurrent(QLock.qlock, .{ &l, io });
    waitQueued(&l.guard, &l.waiting, 2);
    l.qunlock(io);
    try t.expect(!l.canqlock(io));
    first.await(io);
    l.qunlock(io);
    second.await(io);
    l.qunlock(io);
    try t.expect(l.canqlock(io));
    l.qunlock(io);
}

test "last reader hands off to writer, then all queued readers get a turn" {
    const t = std.testing;
    const io = t.io;
    var l: RWLock = .{};
    l.rlock(io);
    try t.expect(l.canrlock(io));
    try t.expect(!l.canwlock(io));
    var first = try io.concurrent(RWLock.wlock, .{ &l, io });
    waitQueued(&l.guard, &l.wwaiting, 1);
    try t.expect(!l.canrlock(io));
    l.runlock(io);
    l.runlock(io);
    first.await(io);
    var second = try io.concurrent(RWLock.wlock, .{ &l, io });
    waitQueued(&l.guard, &l.wwaiting, 1);
    var a = try io.concurrent(RWLock.rlock, .{ &l, io });
    var b = try io.concurrent(RWLock.rlock, .{ &l, io });
    waitQueued(&l.guard, &l.rwaiting, 2);
    l.wunlock(io);
    a.await(io);
    b.await(io);
    try t.expect(!l.canrlock(io));
    l.runlock(io);
    l.runlock(io);
    second.await(io);
    try t.expect(!l.canrlock(io));
    l.wunlock(io);
    try t.expect(l.canwlock(io));
    l.wunlock(io);
}

test "rendezvous wake counts and lock reacquisition" {
    const t = std.testing;
    const io = t.io;
    var l: QLock = .{};
    var r: Rendez = .{ .l = &l };
    const Worker = struct {
        fn sleep(rendez: *Rendez) void {
            rendez.l.qlock(t.io);
            rendez.rsleep(t.io);
            rendez.l.qunlock(t.io);
        }
    };
    var a = try io.concurrent(Worker.sleep, .{&r});
    waitQueued(&l.guard, &r.waiting, 1);
    var b = try io.concurrent(Worker.sleep, .{&r});
    var c = try io.concurrent(Worker.sleep, .{&r});
    waitQueued(&l.guard, &r.waiting, 3);
    l.qlock(io);
    try t.expectEqual(1, r.rwakeup(io));
    waitQueued(&l.guard, &l.waiting, 1);
    l.qunlock(io);
    a.await(io);
    l.qlock(io);
    try t.expectEqual(2, r.rwakeupall(io));
    try t.expectEqual(0, r.rwakeup(io));
    l.qunlock(io);
    b.await(io);
    c.await(io);
}
