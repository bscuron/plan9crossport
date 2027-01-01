// libventi's named circular logs. Each service supplies its own log table
// and optional format registry in place of process-global settings.
const std = @import("std");
const fmt = @import("format.zig");
const Io = std.Io;
const Alloc = std.mem.Allocator;
const Str = []const u8;

pub const VtLogChunk = struct {
    bytes: [8192]u8 = undefined,
    used: usize = 0,
};

pub const VtLog = struct {
    io: Io,
    allocator: Alloc,
    registry: ?*const fmt.Registry,
    mutex: Io.Mutex = .init,
    next: ?*VtLog = null,
    refs: std.atomic.Value(usize) = .init(2), // table and initial caller
    name: Str,
    key: Str,
    chunks: []VtLogChunk,
    current: usize = 0,
};

pub const VtLogs = struct {
    io: Io,
    allocator: Alloc,
    enabled: bool = false,
    registry: ?*const fmt.Registry = null,
    mutex: Io.Mutex = .init,
    buckets: [1024]?*VtLog = @splat(null),

    /// Drop the table references. Open handles keep their storage alive.
    pub fn deinit(logs: *VtLogs) void {
        for (&logs.buckets) |*head| {
            while (head.*) |log| detach(head, log);
        }
    }

    fn bucket(logs: *VtLogs, key: Str) *?*VtLog {
        var h: u32 = 0;
        for (key) |c| h = h *% 37 +% c;
        return &logs.buckets[h % logs.buckets.len];
    }
};

pub fn vtlogopen(logs: *VtLogs, name: Str, size: u32) !?*VtLog {
    if (!logs.enabled) return null;
    const key = std.mem.sliceTo(name, 0);
    const head = logs.bucket(key);
    logs.mutex.lockUncancelable(logs.io);
    defer logs.mutex.unlock(logs.io);
    var link = head;
    while (link.*) |log| : (link = &log.next) {
        if (!std.mem.eql(u8, log.key, key)) continue;
        // Reopening a log moves it to the head of its hash chain.
        link.* = log.next;
        log.next = head.*;
        head.* = log;
        _ = log.refs.fetchAdd(1, .monotonic);
        return log;
    }
    if (size == 0) return null;
    const a = logs.allocator;
    const log = try a.create(VtLog);
    errdefer a.destroy(log);
    const saved = try a.dupe(u8, key);
    errdefer a.free(saved);
    const chunks = try a.alloc(VtLogChunk, std.math.divCeil(u32, size, 8192) catch unreachable);
    for (chunks) |*chunk| chunk.used = 0;
    log.* = .{
        .allocator = a,
        .io = logs.io,
        .registry = logs.registry,
        .name = saved,
        .key = saved,
        .chunks = chunks,
        .next = head.*,
    };
    head.* = log;
    return log;
}

pub fn vtlogclose(handle: ?*VtLog) void {
    const log = handle orelse return;
    if (log.refs.fetchSub(1, .acq_rel) != 1) return;
    const a = log.allocator;
    a.free(log.key);
    a.free(log.chunks);
    a.destroy(log);
}

fn detach(link: *?*VtLog, log: *VtLog) void {
    link.* = log.next;
    log.next = null;
    log.name = "[removed]";
    vtlogclose(log);
}

pub fn vtlogremove(logs: *VtLogs, name: Str) void {
    const key = std.mem.sliceTo(name, 0);
    logs.mutex.lockUncancelable(logs.io);
    defer logs.mutex.unlock(logs.io);
    var link = logs.bucket(key);
    while (link.*) |log| : (link = &log.next) {
        if (std.mem.eql(u8, log.key, key)) return detach(link, log);
    }
}

/// Return an independent snapshot in the caller's arena, in hash chain order.
pub fn vtlognames(logs: *VtLogs, arena: Alloc) ![]Str {
    logs.mutex.lockUncancelable(logs.io);
    defer logs.mutex.unlock(logs.io);
    var names: std.ArrayList(Str) = .empty;
    errdefer {
        for (names.items) |name| arena.free(name);
        names.deinit(arena);
    }
    for (logs.buckets) |head| {
        var link = head;
        while (link) |log| : (link = log.next) {
            try names.ensureUnusedCapacity(arena, 1);
            names.appendAssumeCapacity(try arena.dupe(u8, log.name));
        }
    }
    return names.toOwnedSlice(arena);
}

pub fn vtlogprint(handle: ?*VtLog, format: Str, args: []const fmt.Arg) !void {
    const log = handle orelse return;
    log.mutex.lockUncancelable(log.io);
    defer log.mutex.unlock(log.io);
    var chunk = &log.chunks[log.current];
    if (chunk.bytes.len - chunk.used < 512) {
        log.current = (log.current + 1) % log.chunks.len;
        chunk = &log.chunks[log.current];
        chunk.used = 0;
    }
    const buf = chunk.bytes[chunk.used..];
    chunk.used += if (log.registry) |reg|
        try reg.printBounded(buf, format, args)
    else
        try fmt.snprint(buf, format, args);
}

pub fn vtlog(logs: *VtLogs, name: Str, format: Str, args: []const fmt.Arg) !void {
    const handle = try vtlogopen(logs, name, 65536);
    defer vtlogclose(handle);
    try vtlogprint(handle, format, args);
}

pub fn vtlogdump(out: *Io.Writer, handle: ?*VtLog) !void {
    const log = handle orelse return;
    log.mutex.lockUncancelable(log.io);
    defer log.mutex.unlock(log.io);
    for (1..log.chunks.len + 1) |offset| {
        const chunk = &log.chunks[(log.current + offset) % log.chunks.len];
        try out.writeAll(chunk.bytes[0..chunk.used]);
    }
}

test "Venti log name snapshots and open handles survive removal" {
    const t = std.testing;
    const exercise = struct {
        fn run(a: Alloc) !void {
            var logs = VtLogs{ .io = t.io, .allocator = a, .enabled = true };
            defer logs.deinit();
            const old = (try vtlogopen(&logs, "old", 1)).?;
            defer vtlogclose(old);
            const names = try vtlognames(&logs, a);
            defer {
                for (names) |name| a.free(name);
                a.free(names);
            }
            vtlogremove(&logs, "old");
            try t.expect(try vtlogopen(&logs, "old", 0) == null);
            try t.expectEqualStrings("[removed]", old.name);
            try t.expectEqualStrings("old", names[0]);
            try vtlog(&logs, "old", "new", &.{});
            try vtlogprint(old, "original %d", &.{.{ .int = 42 }});
            var buf: [64]u8 = undefined;
            var out = Io.Writer.fixed(&buf);
            try vtlogdump(&out, old);
            try t.expectEqualStrings("original 42", out.buffered());
        }
    };
    try t.checkAllAllocationFailures(t.allocator, exercise.run, .{});
}

test "Venti logs respect the local format registry and rotate only below 512 bytes" {
    const t = std.testing;
    var reg: fmt.Registry = .{};
    try reg.installHandler('V', @import("venti.zig").vtscorefmt);
    var logs = VtLogs{ .io = t.io, .allocator = t.allocator, .enabled = true, .registry = &reg };
    defer logs.deinit();
    const log = (try vtlogopen(&logs, "trace", 8193)).?;
    defer vtlogclose(log);
    const text: [7680]u8 = @splat('x');
    try vtlogprint(log, "%s", &.{.{ .str = &text }});
    try vtlogprint(log, "%V", &.{.{ .score = null }});
    try t.expectEqual(7681, log.chunks[0].used);
    try vtlogprint(log, "%V", &.{.{ .score = null }});
    try t.expectEqual(1, log.current);
    try t.expectEqualStrings("*", log.chunks[1].bytes[0..log.chunks[1].used]);
}
