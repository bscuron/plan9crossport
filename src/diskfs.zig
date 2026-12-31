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

/// Portable storage for the four-byte Unix and five-byte HFS handles.
pub const FileId = struct {
    bytes: [5]u8 = @splat(0),
    length: u8,

    pub fn fromBytes(raw: []const u8) !FileId {
        if (raw.len != 4 and raw.len != 5) return error.BadHandle;
        var h = FileId{ .length = @intCast(raw.len) };
        @memcpy(h.bytes[0..raw.len], raw);
        return h;
    }
    fn cast(h: FileId, comptime T: type) ![if (T == Hfs) 5 else 4]u8 {
        const n = if (T == Hfs) 5 else 4;
        if (h.length != n) return error.BadHandle;
        return h.bytes[0..n].*;
    }
};

pub const DirectoryEntry = struct {
    id: FileId,
    length: usize,
    bytes: [1024]u8 = undefined,
    pub fn name(e: *const DirectoryEntry) []const u8 {
        return e.bytes[0..e.length];
    }
};
pub const Attributes = @import("unixfs.zig").Inode;

/// A filesystem borrows its disk and any underlying cache.
pub const FileSystem = union(enum) {
    ffs: Ffs,
    hfs: Hfs,
    ext2: Ext2,

    pub fn open(a: Allocator, disk: Disk) !FileSystem {
        if (Ffs.open(disk)) |fs| return .{ .ffs = fs } else |err| if (err != error.UnknownFormat) return err;
        if (disk.size < 1536) return error.UnknownFormat;
        if (Hfs.open(a, disk)) |fs| return .{ .hfs = fs } else |err| if (err != error.UnknownFormat) return err;
        if (disk.size < 2048) return error.UnknownFormat;
        return .{ .ext2 = try Ext2.open(disk) };
    }
    pub fn deinit(fs: *FileSystem) void {
        if (fs.* == .hfs) fs.hfs.deinit();
    }
    pub fn sync(fs: *FileSystem) !void {
        switch (fs.*) {
            inline else => |*driver| try driver.sync(),
        }
    }
    pub fn blockSize(fs: *const FileSystem) u32 {
        return switch (fs.*) {
            .hfs => |*d| d.block_size,
            inline else => |*d| d.driver.block_size,
        };
    }
    pub fn blockCount(fs: *const FileSystem) u64 {
        return switch (fs.*) {
            .hfs => |*d| d.blocks,
            .ext2 => |*d| d.driver.blocks,
            .ffs => |*d| std.math.divCeil(u64, d.driver.fragments, d.driver.block_size / d.driver.fragment_size) catch unreachable,
        };
    }
    pub fn readBlock(fs: *const FileSystem, index: u64, buf: []u8) !void {
        if (index >= fs.blockCount()) return error.BadBlock;
        switch (fs.*) {
            inline else => |*d| try d.readBlock(@intCast(index), buf),
        }
    }
    pub fn root(fs: *const FileSystem) FileId {
        switch (fs.*) {
            inline else => |*d| return FileId.fromBytes(&d.root()) catch unreachable,
        }
    }
    pub fn getattr(fs: *const FileSystem, id: FileId) !Attributes {
        switch (fs.*) {
            inline else => |*d| return d.getattr(try id.cast(@TypeOf(d.*))),
        }
    }
    pub fn lookup(fs: *const FileSystem, user: User, id: FileId, name: []const u8) !FileId {
        switch (fs.*) {
            inline else => |*d| return FileId.fromBytes(&try d.lookup(user, try id.cast(@TypeOf(d.*)), name)),
        }
    }
    pub fn readDir(fs: *const FileSystem, user: User, id: FileId, cookie: *u64) !?DirectoryEntry {
        switch (fs.*) {
            inline else => |*d| {
                const entry = try d.readDir(user, try id.cast(@TypeOf(d.*)), cookie) orelse return null;
                const name = if (@TypeOf(d.*) == Hfs) entry.name else entry.name();
                if (name.len > 1024) return error.NameTooLong;
                var result = DirectoryEntry{ .id = try FileId.fromBytes(&entry.id), .length = name.len };
                @memcpy(result.bytes[0..name.len], name);
                return result;
            },
        }
    }
    pub fn readFile(fs: *const FileSystem, user: User, id: FileId, off: u64, buf: []u8) !usize {
        switch (fs.*) {
            inline else => |*d| return d.readFile(user, try id.cast(@TypeOf(d.*)), off, buf),
        }
    }
    pub fn readLink(fs: *const FileSystem, user: User, id: FileId, buf: []u8) ![]const u8 {
        switch (fs.*) {
            inline else => |*d| return d.readLink(user, try id.cast(@TypeOf(d.*)), buf),
        }
    }
};

test "filesystem probing rejects unknown or short media" {
    const t = std.testing;
    const data: [16384]u8 = @splat(0);
    for ([_]usize{ 0, 512, 1536, data.len }) |n| try t.expectError(error.UnknownFormat, FileSystem.open(t.allocator, Disk.memory(t.io, data[0..n])));
    try t.expectError(error.BadHandle, FileId.fromBytes("bad"));
}
