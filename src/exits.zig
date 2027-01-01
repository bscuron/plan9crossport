// Process exit callbacks and status mapping from lib9/atexit.c.
const std = @import("std");
const builtin = @import("builtin");

pub const Handler = *const fn () void;
const Slot = struct { handler: Handler, pid: i32 };
var slots: [33]?Slot = @splat(null);
var installed = false;
var drained = false;
var owner = std.atomic.Value(i32).init(0);

fn processId() i32 {
    return switch (builtin.os.tag) {
        .windows => 1, // no fork
        .linux => std.os.linux.getpid(),
        else => std.c.getpid(),
    };
}

// A child may inherit a locked registry from another thread of the
// parent. Only the current process can still own a live lock here.
fn acquire(pid: i32) void {
    while (true) {
        const old = owner.load(.monotonic);
        if (old != pid and owner.cmpxchgWeak(old, pid, .acquire, .monotonic) == null) return;
        std.atomic.spinLoopHint();
    }
}

fn release() void {
    owner.store(0, .release);
}

extern "c" fn atexit(callback: *const fn () callconv(.c) void) c_int;

fn automatic() callconv(.c) void {
    // Zig programs linked to libc may return from main without using
    // exits(). Never run a second pass over slots added during shutdown.
    acquire(processId());
    const done = drained;
    release();
    if (!done) run();
}

pub fn p9atexit(handler: Handler) bool {
    const pid = processId();
    acquire(pid);
    defer release();
    for (&slots) |*entry| {
        if (entry.* != null) continue;
        if (builtin.link_libc and !installed) installed = atexit(automatic) == 0;
        entry.* = .{ .handler = handler, .pid = pid };
        return true;
    }
    return false;
}

pub fn p9atexitdont(handler: Handler) void {
    const pid = processId();
    acquire(pid);
    defer release();
    for (&slots) |*entry| {
        const s = entry.* orelse continue;
        if (s.pid == pid and s.handler == handler) entry.* = null;
    }
}

/// Defer this in main on targets without libc. Clear each slot before
/// calling its function, which can cancel or register other handlers.
pub fn run() void {
    const pid = processId();
    acquire(pid);
    drained = true;
    var i = slots.len;
    while (i > 0) {
        i -= 1;
        const s = slots[i] orelse continue;
        if (s.pid != pid) continue;
        slots[i] = null;
        release();
        s.handler();
        acquire(pid);
    }
    release();
}

pub fn exitcode(_: []const u8) u8 {
    return 1;
}

fn code(status: ?[]const u8) u8 {
    const s = status orelse return 0;
    return if (s.len == 0 or s[0] == 0) 0 else exitcode(s);
}

pub fn exits(status: ?[]const u8) noreturn {
    run();
    std.process.exit(code(status));
}

/// Terminate without running lib9 or libc callbacks.
pub fn _exits(status: ?[]const u8) noreturn {
    if (builtin.link_libc) std.c._exit(code(status));
    std.process.exit(code(status));
}

test "exitcode is always one but empty exits status is success" {
    const t = std.testing;
    try t.expectEqual(0, code(null));
    try t.expectEqual(0, code(""));
    try t.expectEqual(0, code("\x00unused"));
    try t.expectEqual(1, code("0"));
    try t.expectEqual(1, exitcode(""));
    try t.expectEqual(1, exitcode("17"));
}

test "exit API compiles for the selected process backend" {
    std.testing.refAllDecls(@This());
}
