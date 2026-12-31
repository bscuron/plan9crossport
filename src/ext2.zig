const std = @import("std");
const Disk = @import("diskfs.zig").Disk;
const unix = @import("unixfs.zig");
const Str = []const u8;

fn word(bytes: Str) u16 {
    return std.mem.readInt(u16, bytes[0..2], .little);
}
fn long(bytes: Str) u32 {
    return std.mem.readInt(u32, bytes[0..4], .little);
}

pub const Driver = struct {
    order: std.builtin.Endian = .little,
    disk: Disk,
    block_size: u32,
    blocks: u32,
    first: u32,
    blocks_per_group: u32,
    inodes: u32,
    inode_size: u16,
    inodes_per_group: u32,
    pub const name_length = 6;

    pub fn open(disk: Disk) !Driver {
        var sb: [1024]u8 = undefined;
        try disk.read(1024, &sb);
        if (word(sb[56..]) != 0xef53) return error.UnknownFormat;
        const shift = long(sb[24..]);
        if (shift > 6 or long(sb[96..]) & ~@as(u32, 2) != 0) return error.UnsupportedFeatures;
        const bs = @as(u32, 1024) << @intCast(shift);
        const fs = Driver{
            .disk = disk,
            .block_size = bs,
            .blocks = long(sb[4..]),
            .first = long(sb[20..]),
            .blocks_per_group = long(sb[32..]),
            .inodes = long(&sb),
            .inode_size = if (long(sb[76..]) == 0) 128 else word(sb[88..]),
            .inodes_per_group = long(sb[40..]),
        };
        if (fs.first != @intFromBool(bs == 1024) or fs.blocks <= fs.first or @as(u64, fs.blocks) * bs > disk.size or
            fs.blocks_per_group == 0 or fs.blocks_per_group > bs * 8 or fs.inodes_per_group == 0 or fs.inodes_per_group > bs * 8 or
            fs.inode_size < 128 or bs % fs.inode_size != 0) return error.BadSuperblock;
        return fs;
    }
    pub fn pointerSize(_: Driver) usize {
        return 4;
    }
    fn group(fs: Driver, num: u32) ![32]u8 {
        var desc: [32]u8 = undefined;
        if (num > (fs.blocks - fs.first - 1) / fs.blocks_per_group) return error.BadGroup;
        try fs.disk.read((fs.first + 1) * fs.block_size + @as(u64, num) * 32, &desc);
        return desc;
    }
    pub fn inode(fs: Driver, id: u32) !unix.Inode {
        if (id == 0 or id > fs.inodes) return error.BadHandle;
        const desc = try fs.group((id - 1) / fs.inodes_per_group);
        const table = long(desc[8..]);
        if (table == 0 or table >= fs.blocks) return error.BadGroup;
        var bytes: [128]u8 = undefined;
        const off = @as(u64, (id - 1) % fs.inodes_per_group) * fs.inode_size;
        try fs.disk.read(@as(u64, table) * fs.block_size + off, &bytes);
        const mode = word(&bytes);
        if (mode & 0xf000 == 0) return error.BadHandle;
        var n = unix.Inode{
            .mode = mode,
            .uid = word(bytes[2..]),
            .gid = word(bytes[24..]),
            .size = long(bytes[4..]),
            .links = word(bytes[26..]),
            .blocks = long(bytes[28..]),
            .atime = long(bytes[8..]),
            .ctime = long(bytes[12..]),
            .mtime = long(bytes[16..]),
        };
        if (mode & 0xf000 == 0x8000) n.size |= @as(u64, long(bytes[108..])) << 32;
        @memcpy(n.pointers[0..60], bytes[40..100]);
        return n;
    }
    pub fn data(fs: Driver, index: u64, skip: u32, out: []u8) !void {
        if (index < fs.first or index >= fs.blocks or skip > fs.block_size or out.len > fs.block_size - skip) return error.BadBlock;
        const rel = @as(u32, @intCast(index)) - fs.first;
        const desc = try fs.group(rel / fs.blocks_per_group);
        const bitmap = long(&desc);
        if (bitmap == 0 or bitmap >= fs.blocks) return error.BadGroup;
        const bit = rel % fs.blocks_per_group;
        var byte: [1]u8 = undefined;
        try fs.disk.read(@as(u64, bitmap) * fs.block_size + bit / 8, &byte);
        if (byte[0] & (@as(u8, 1) << @intCast(bit % 8)) == 0) return error.UnallocatedBlock;
        try fs.disk.read(index * fs.block_size + skip, out);
    }
    pub fn readBlock(fs: Driver, index: u64, out: []u8) !void {
        if (index < fs.first) return error.UnallocatedBlock;
        try fs.data(index, 0, out);
    }
};

pub const Ext2 = unix.FileSystem(Driver);

pub fn testImage() [12 * 1024]u8 {
    var data: [12 * 1024]u8 = @splat(0);
    const put = struct {
        fn int(comptime T: type, b: []u8, v: T) void {
            std.mem.writeInt(T, b[0..@sizeOf(T)], v, .little);
        }
    }.int;
    const sb = data[1024..];
    put(u32, sb, 8);
    put(u32, sb[4..], 12);
    put(u32, sb[20..], 1);
    put(u32, sb[32..], 16);
    put(u32, sb[40..], 8);
    put(u16, sb[56..], 0xef53);
    put(u32, data[2048..], 3);
    put(u32, data[2056..], 4);
    data[3072] = 255;
    const root = data[4096 + 128 ..];
    put(u16, root, 0x41ed);
    put(u32, root[4..], 1024);
    put(u32, root[40..], 5);
    const reg = root[128..];
    put(u16, reg, 0x81a0);
    put(u16, reg[24..], 12);
    put(u32, reg[4..], 12291);
    put(u32, reg[40..], 6);
    put(u32, reg[88..], 7);
    const link = reg[128..];
    put(u16, link, 0xa1ff);
    put(u32, link[4..], 3);
    @memcpy(link[40..43], "abc");
    const dir = data[5120..];
    put(u32, dir, 3);
    put(u16, dir[4..], 12);
    dir[6] = 3;
    @memcpy(dir[8..11], "abc");
    put(u32, dir[12..], 4);
    put(u16, dir[16..], 1012);
    dir[18] = 1;
    dir[20] = 'l';
    @memcpy(data[7166..7168], "xy");
    put(u32, data[7168..], 8);
    @memcpy(data[8192..8195], "end");
    return data;
}

test "ext2 handles, directory cookies, sparse and indirect file data, fast link" {
    const t = std.testing;
    var data = testImage();
    var fs = try Ext2.open(Disk.memory(t.io, &data));
    const user = unix.User{ .uid = 42, .gid = 42, .groups = &.{12} };
    var cookie: u64 = 0;
    const entry = (try fs.readDir(user, fs.root(), &cookie)).?;
    try t.expectEqualStrings("abc", entry.name());
    try t.expectEqual(12, cookie);
    const file = try fs.lookup(user, fs.root(), "abc");
    try t.expectEqual(entry.id, file);
    var buf: [1024]u8 = undefined;
    try t.expectError(error.PermissionDenied, fs.readFile(.{ .uid = 42, .gid = 42 }, file, 0, &buf));
    try t.expectEqual(4, try fs.readFile(user, file, 1022, buf[0..4]));
    try t.expectEqualStrings("xy\x00\x00", buf[0..4]);
    try t.expectEqual(3, try fs.readFile(user, file, 12288, &buf));
    try t.expectEqualStrings("end", buf[0..3]);
    try t.expectEqualStrings("abc", try fs.readLink(user, try fs.lookup(user, fs.root(), "l"), &buf));
    try t.expectError(error.UnallocatedBlock, fs.readBlock(9, &buf));
    var mounted = try @import("diskfs.zig").FileSystem.open(t.allocator, fs.driver.disk);
    defer mounted.deinit();
    try mounted.sync();
    try t.expectEqual(1024, mounted.blockSize());
    try t.expectEqual(12, mounted.blockCount());
    try mounted.readBlock(5, &buf);
    const id = try mounted.lookup(user, mounted.root(), "abc");
    try t.expectEqual(12291, (try mounted.getattr(id)).size);
    try t.expectEqual(3, try mounted.readFile(user, id, 12288, &buf));
    try t.expectEqualStrings("end", buf[0..3]);
    try t.expectEqualStrings("abc", try mounted.readLink(user, try mounted.lookup(user, mounted.root(), "l"), &buf));
    cookie = 0;
    const first = (try mounted.readDir(user, mounted.root(), &cookie)).?;
    try t.expectEqualStrings("abc", first.name());
    try t.expectEqual(id, first.id);
    data[5120 + 4] = 0;
    try t.expectError(error.BadDirectory, fs.lookup(user, fs.root(), "gone"));
    data[1024 + 56] = 0;
    try t.expectError(error.UnknownFormat, fs.sync());
}
