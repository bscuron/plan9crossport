const std = @import("std");
const Disk = @import("diskfs.zig").Disk;
const unix = @import("unixfs.zig");
const Endian = std.builtin.Endian;
const Str = []const u8;

fn word(order: Endian, b: Str) u16 {
    return std.mem.readInt(u16, b[0..2], order);
}
fn long(order: Endian, b: Str) u32 {
    return std.mem.readInt(u32, b[0..4], order);
}
fn quad(order: Endian, b: Str) u64 {
    return std.mem.readInt(u64, b[0..8], order);
}

pub const Driver = struct {
    disk: Disk,
    order: Endian,
    ufs2: bool,
    block_size: u32,
    fragments: u64,
    fragment_size: u32,
    fragments_per_group: u32,
    inodes_per_group: u32,
    inode_offset: u32,
    cylinder_offset: u32,
    group_offset: u32,
    group_mask: u32,
    groups: u32,
    pub const name_length = 7;

    pub fn open(disk: Disk) !Driver {
        var sb: [1376]u8 = undefined;
        for ([_]u64{ 8192, 65536, 262144 }) |off| {
            if (off + sb.len > disk.size) break;
            try disk.read(off, &sb);
            const magic1: u32 = 0x011954;
            const magic2: u32 = 0x19540119;
            const order: Endian = switch (long(.little, sb[1372..])) {
                magic1, magic2 => .little,
                @byteSwap(magic1), @byteSwap(magic2) => .big,
                else => continue,
            };
            const ufs2 = long(order, sb[1372..]) == magic2;
            const fs = Driver{
                .order = order,
                .disk = disk,
                .ufs2 = ufs2,
                .block_size = long(order, sb[48..]),
                .fragment_size = long(order, sb[52..]),
                .fragments = if (ufs2) quad(order, sb[1080..]) else long(order, sb[36..]),
                .fragments_per_group = long(order, sb[188..]),
                .inodes_per_group = long(order, sb[184..]),
                .cylinder_offset = long(order, sb[12..]),
                .inode_offset = long(order, sb[16..]),
                .group_offset = long(order, sb[24..]),
                .group_mask = long(order, sb[28..]),
                .groups = long(order, sb[44..]),
            };
            const bs = fs.block_size;
            const frag = fs.fragment_size;
            if (bs < 4096 or bs > 65536 or !std.math.isPowerOfTwo(bs) or frag < 512 or frag > bs or !std.math.isPowerOfTwo(frag) or bs / frag > 8 or bs / frag != long(order, sb[56..]) or fs.fragments == 0 or fs.fragments > disk.size / frag or
                fs.fragments_per_group == 0 or fs.fragments_per_group % (bs / frag) != 0 or fs.inodes_per_group == 0 or fs.groups == 0 or
                fs.inode_offset >= fs.fragments_per_group or fs.cylinder_offset >= fs.fragments_per_group) return error.BadSuperblock;
            return fs;
        }
        return error.UnknownFormat;
    }

    pub fn pointerSize(fs: Driver) usize {
        return if (fs.ufs2) 8 else 4;
    }
    fn start(fs: Driver, group: u64) !u64 {
        if (group >= fs.groups) return error.BadGroup;
        const base = group * fs.fragments_per_group;
        const delta = if (fs.ufs2) 0 else fs.group_offset * (group & ~fs.group_mask);
        if (base >= fs.fragments or delta >= fs.fragments - base) return error.BadGroup;
        return base + delta;
    }
    pub fn inode(fs: Driver, id: u32) !unix.Inode {
        if (id < 2) return error.BadHandle;
        const group = try fs.start(id / fs.inodes_per_group);
        const size: usize = if (fs.ufs2) 256 else 128;
        const index = id % fs.inodes_per_group;
        var bytes: [256]u8 = undefined;
        const frag = group + fs.inode_offset;
        if (frag >= fs.fragments) return error.BadGroup;
        const offset = try std.math.add(u64, frag * fs.fragment_size, @as(u64, index) * size);
        try fs.disk.read(offset, bytes[0..size]);
        const mode = word(fs.order, &bytes);
        if (mode & 0xf000 == 0) return error.BadHandle;
        var n = unix.Inode{
            .mode = mode,
            .links = word(fs.order, bytes[2..]),
            .uid = if (fs.ufs2) long(fs.order, bytes[4..]) else long(fs.order, bytes[112..]),
            .gid = if (fs.ufs2) long(fs.order, bytes[8..]) else long(fs.order, bytes[116..]),
            .size = if (fs.ufs2) quad(fs.order, bytes[16..]) else quad(fs.order, bytes[8..]),
            .blocks = if (fs.ufs2) quad(fs.order, bytes[24..]) else long(fs.order, bytes[104..]),
            .atime = if (fs.ufs2) @bitCast(quad(fs.order, bytes[32..])) else long(fs.order, bytes[16..]),
            .mtime = if (fs.ufs2) @bitCast(quad(fs.order, bytes[40..])) else long(fs.order, bytes[24..]),
            .ctime = if (fs.ufs2) @bitCast(quad(fs.order, bytes[48..])) else long(fs.order, bytes[32..]),
        };
        if (fs.ufs2) @memcpy(&n.pointers, bytes[112..232]) else @memcpy(n.pointers[0..60], bytes[40..100]);
        return n;
    }
    pub fn data(fs: Driver, frag: u64, skip: u32, out: []u8) !void {
        if (frag >= fs.fragments or skip > fs.block_size or out.len > fs.block_size - skip or skip + out.len > (fs.fragments - frag) * fs.fragment_size) return error.BadBlock;
        try fs.disk.read(frag * fs.fragment_size + skip, out);
    }
    pub fn readBlock(fs: Driver, index: u64, out: []u8) !void {
        const per = fs.block_size / fs.fragment_size;
        if (index > (fs.fragments - 1) / per) return error.BadBlock;
        const frag = index * per;
        const cg = try fs.start(frag / fs.fragments_per_group);
        var header: [100]u8 = undefined;
        try fs.data(cg + fs.cylinder_offset, 0, &header);
        if (long(fs.order, header[4..]) != 0x090255) return error.BadGroup;
        const map = long(fs.order, header[96..]);
        const bit: u32 = @intCast(frag % fs.fragments_per_group);
        if (map >= fs.block_size or bit / 8 >= fs.block_size - map) return error.BadGroup;
        var byte: [1]u8 = undefined;
        try fs.data(cg + fs.cylinder_offset, map + bit / 8, &byte);
        @memset(out, 0);
        var used = false;
        for (0..per) |i| {
            if (frag + i >= fs.fragments) break;
            if (byte[0] & (@as(u8, 1) << @intCast((bit + i) % 8)) != 0) continue;
            const len = fs.fragment_size;
            try fs.data(frag + i, 0, out[i * len ..][0..len]);
            used = true;
        }
        if (!used) return error.UnallocatedBlock;
    }
};
pub const Ffs = unix.FileSystem(Driver);

test "UFS1 and UFS2 byte orders, directories, indirect blocks and partial fragment allocation" {
    const t = std.testing;
    inline for ([_]Endian{ .little, .big }) |order| {
        const put = struct {
            fn int(comptime T: type, b: []u8, v: T) void {
                std.mem.writeInt(T, b[0..@sizeOf(T)], v, order);
            }
        }.int;
        inline for ([_]bool{ false, true }) |ufs2| {
            const Ptr = if (ufs2) u64 else u32;
            const size = if (ufs2) 256 else 128;
            const size_off = if (ufs2) 16 else 8;
            const ptr_off = if (ufs2) 112 else 40;
            var image: [32768]u8 = @splat(0);
            const sb = image[8192..];
            put(u32, sb[1372..], if (ufs2) 0x19540119 else 0x011954);
            put(u32, sb[12..], 24);
            put(u32, sb[16..], 32);
            put(u32, sb[36..], 64);
            put(u64, sb[1080..], 64);
            put(u32, sb[44..], 1);
            put(u32, sb[48..], 4096);
            put(u32, sb[52..], 512);
            put(u32, sb[56..], 8);
            put(u32, sb[184..], 16);
            put(u32, sb[188..], 64);
            const cg = image[12288..];
            put(u32, cg[4..], 0x090255);
            put(u32, cg[96..], 120);
            cg[125] = 0xfe;
            const root = image[16384 + 2 * size ..];
            put(u16, root, 0x41ed);
            put(u64, root[size_off..], 512);
            put(Ptr, root[ptr_off..], 48);
            const dir = image[48 * 512 ..];
            put(u32, dir, 3);
            put(u16, dir[4..], 512);
            dir[6] = 8;
            dir[7] = 3;
            @memcpy(dir[8..11], "abc");
            const inode = image[16384 + 3 * size ..];
            put(u16, inode, 0x81a4);
            put(u64, inode[size_off..], 12 * 4096 + 4);
            put(Ptr, inode[ptr_off..], 40);
            put(Ptr, inode[ptr_off + 12 * @sizeOf(Ptr) ..], 56);
            put(Ptr, image[56 * 512 ..], 40);
            @memset(image[20480..24576], 0xff);
            @memcpy(image[20480..20484], "test");
            const fs = try Ffs.open(Disk.memory(t.io, &image));
            var buf: [4096]u8 = undefined;
            const user = unix.User{ .uid = 0, .gid = 0 };
            const h = try fs.lookup(user, fs.root(), "abc");
            try t.expectEqual(unix.handle(3), h);
            var cookie: u64 = 0;
            try t.expectEqualStrings("abc", (try fs.readDir(user, fs.root(), &cookie)).?.name());
            try t.expectEqual(512, cookie);
            try t.expectEqual(4, try fs.readFile(user, h, 0, buf[0..4]));
            try t.expectEqualStrings("test", buf[0..4]);
            try t.expectEqual(4, try fs.readFile(user, h, 12 * 4096, &buf));
            try t.expectEqualStrings("test", buf[0..4]);
            try fs.readBlock(5, &buf);
            try t.expectEqual(255, buf[511]);
            try t.expectEqual(0, buf[512]);
        }
    }
}
