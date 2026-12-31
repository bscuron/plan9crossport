// Read-only disk views. A partition borrows its parent's storage, and every
// read copies into caller-owned memory so cache eviction cannot invalidate it.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
pub const Ffs = @import("ffs.zig").Ffs;
pub const Hfs = @import("hfs.zig").Hfs;
pub const Ext2 = @import("ext2.zig").Ext2;
pub const User = @import("unixfs.zig").User;
pub const Handle = @import("unixfs.zig").Handle;
test {
    _ = Ext2;
    _ = Hfs;
    _ = Ffs;
}

pub const Disk = struct {
    io: Io,
    source: union(enum) { file: Io.File, memory: []const u8, cache: *Cache },
    offset: u64 = 0,
    size: u64,
    owned: bool = false,

    pub fn open(io: Io, dir: Io.Dir, path: []const u8) !Disk {
        const file = try dir.openFile(io, path, .{});
        errdefer file.close(io);
        return .{ .io = io, .source = .{ .file = file }, .size = (try file.stat(io)).size, .owned = true };
    }
    pub fn memory(io: Io, data: []const u8) Disk {
        return .{ .io = io, .source = .{ .memory = data }, .size = data.len };
    }
    pub fn close(d: Disk) void {
        if (d.owned) d.source.file.close(d.io);
    }
    pub fn part(d: Disk, start: u64, size: u64) !Disk {
        if (start > d.size or size > d.size - start) return error.PastEnd;
        return .{ .io = d.io, .source = d.source, .offset = d.offset + start, .size = size };
    }
    pub fn sync(d: Disk) void {
        if (d.source == .cache) d.source.cache.sync();
    }
    pub fn read(d: Disk, offset: u64, out: []u8) !void {
        if (offset > d.size or out.len > d.size - offset) return error.PastEnd;
        const start = d.offset + offset;
        switch (d.source) {
            .file => |file| if (try file.readPositionalAll(d.io, out, start) != out.len) return error.ShortRead,
            .memory => |data| @memcpy(out, data[@intCast(start)..][0..out.len]),
            .cache => |cache| try cache.read(start, out),
        }
    }
};

pub const Cache = struct {
    const Slot = struct { offset: ?u64 = null, stamp: u64 = 0 };
    backing: Disk,
    slots: []Slot,
    data: []u8,
    allocator: Allocator,
    mutex: Io.Mutex = .init,
    clock: u64 = 0,

    /// The backing disk must remain open for the lifetime of the cache.
    pub fn init(a: Allocator, backing: Disk, block_size: usize, count: usize) !Cache {
        if (block_size == 0 or count == 0) return error.InvalidSize;
        const n = try std.math.mul(usize, block_size, count);
        const slots = try a.alloc(Slot, count);
        errdefer a.free(slots);
        @memset(slots, .{});
        return .{ .backing = backing, .slots = slots, .data = try a.alloc(u8, n), .allocator = a };
    }
    pub fn deinit(c: *Cache) void {
        c.allocator.free(c.data);
        c.allocator.free(c.slots);
    }
    pub fn disk(c: *Cache) Disk {
        return .{ .source = .{ .cache = c }, .io = c.backing.io, .size = c.backing.size };
    }
    pub fn sync(c: *Cache) void {
        c.mutex.lockUncancelable(c.backing.io);
        defer c.mutex.unlock(c.backing.io);
        @memset(c.slots, .{});
        c.clock = 0;
        c.backing.sync();
    }
    fn read(c: *Cache, start: u64, out: []u8) anyerror!void {
        const io = c.backing.io;
        try c.mutex.lock(io);
        defer c.mutex.unlock(io);
        const block_size = c.data.len / c.slots.len;
        var done: usize = 0;
        while (done < out.len) {
            const off = start + done;
            const within: usize = @intCast(off % block_size);
            const base = off - within;
            var victim: usize = 0;
            for (c.slots, 0..) |slot, i| {
                if (slot.offset == base) {
                    victim = i;
                    break;
                }
                if (slot.stamp < c.slots[victim].stamp) victim = i;
            }
            const slot = &c.slots[victim];
            const len: usize = @intCast(@min(c.backing.size - base, block_size));
            const buf = c.data[victim * block_size ..][0..len];
            if (slot.offset != base) {
                slot.* = .{};
                try c.backing.read(base, buf);
                slot.offset = base;
            }
            c.clock +%= 1;
            slot.stamp = c.clock;
            const n = @min(out.len - done, len - within);
            @memcpy(out[done..][0..n], buf[within..][0..n]);
            done += n;
        }
    }
};

test "cached disk partitions span blocks, bound reads and invalidate on sync" {
    const t = std.testing;
    var bytes = "abcdefghi".*;
    const disk = Disk.memory(t.io, &bytes);
    var cache = try Cache.init(t.allocator, disk, 4, 2);
    defer cache.deinit();
    const part = try cache.disk().part(1, 8);
    var buf: [5]u8 = undefined;
    try part.read(0, &buf);
    try t.expectEqualStrings("bcdef", &buf);
    bytes[1] = 'B';
    try part.read(0, &buf);
    try t.expectEqualStrings("bcdef", &buf);
    part.sync();
    try part.read(0, &buf);
    try t.expectEqualStrings("Bcdef", &buf);
    try part.read(3, &buf);
    try t.expectEqualStrings("efghi", &buf);
    try t.expectError(error.PastEnd, part.read(4, &buf));
    try t.expectError(error.PastEnd, part.part(1, std.math.maxInt(u64)));
    const sub = try part.part(2, 5);
    try sub.read(0, &buf);
    try t.expectEqualStrings("defgh", &buf);
}
