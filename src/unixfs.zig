// The diskfs ext2 and FFS backends share Unix permissions, directory walking
// and the 12 direct plus three levels of indirect block addressing scheme.
const std = @import("std");
const Disk = @import("diskfs.zig").Disk;
const Str = []const u8;

pub const Handle = [4]u8;
pub fn handle(n: u32) Handle {
    var h: Handle = undefined;
    std.mem.writeInt(u32, &h, n, .big);
    return h;
}
pub const User = struct { uid: u32, gid: u32, groups: []const u32 = &.{} };
pub const Inode = struct {
    mode: u16,
    size: u64,
    uid: u32,
    gid: u32,
    links: u16,
    blocks: u64,
    atime: i64,
    mtime: i64,
    ctime: i64,
    pointers: [120]u8 = @splat(0),

    pub fn access(n: Inode, user: User) u3 {
        const shift: u4 = if (n.uid == user.uid) 6 else if (n.gid == user.gid or std.mem.indexOfScalar(u32, user.groups, n.gid) != null) 3 else 0;
        return @truncate(n.mode >> shift);
    }
    fn require(n: Inode, user: User, need: u3) !void {
        if (n.access(user) & need != need) return error.PermissionDenied;
    }
};

pub const Entry = struct {
    id: Handle,
    len: u8,
    bytes: [255]u8 = undefined,
    pub fn name(e: *const Entry) Str {
        return e.bytes[0..e.len];
    }
};

pub fn FileSystem(comptime Driver: type) type {
    return struct {
        const Fs = @This();
        driver: Driver,

        pub fn open(disk: Disk) !Fs {
            return .{ .driver = try Driver.open(disk) };
        }
        pub fn sync(fs: *Fs) !void {
            fs.driver.disk.sync();
            fs.* = try open(fs.driver.disk);
        }
        pub fn root(_: Fs) Handle {
            return handle(2);
        }
        pub fn getattr(fs: Fs, h: Handle) !Inode {
            return fs.driver.inode(std.mem.readInt(u32, &h, .big));
        }
        pub fn readBlock(fs: Fs, index: u64, buf: []u8) !void {
            if (buf.len != fs.driver.block_size) return error.InvalidSize;
            try fs.driver.readBlock(index, buf);
        }
        fn pointer(fs: Fs, bytes: Str) u64 {
            return if (fs.driver.pointerSize() == 8) std.mem.readInt(u64, bytes[0..8], fs.driver.order) else std.mem.readInt(u32, bytes[0..4], fs.driver.order);
        }
        fn address(fs: Fs, n: Inode, index: u64) !u64 {
            const width = fs.driver.pointerSize();
            if (index < 12) return fs.pointer(n.pointers[@as(usize, @intCast(index)) * width ..]);
            const per: u64 = fs.driver.block_size / width;
            var logical = index - 12;
            var capacity: u64 = per;
            for (12..15) |i| {
                if (logical >= capacity) {
                    logical -= capacity;
                    capacity *= per;
                    continue;
                }
                var ptr = fs.pointer(n.pointers[i * width ..]);
                while (capacity > 1 and ptr != 0) {
                    capacity /= per;
                    var raw: [8]u8 = undefined;
                    try fs.driver.data(ptr, @intCast((logical / capacity) * width), raw[0..width]);
                    logical %= capacity;
                    ptr = fs.pointer(&raw);
                }
                return ptr;
            }
            return error.FileTooLarge;
        }
        fn read(fs: Fs, n: Inode, off: u64, out: []u8) !usize {
            const count: usize = @intCast(@min(out.len, n.size -| off));
            const block_size = fs.driver.block_size;
            var done: usize = 0;
            while (done < count) {
                const pos = off + done;
                const ptr = try fs.address(n, pos / block_size);
                const skip: u32 = @intCast(pos % block_size);
                const len = @min(count - done, block_size - skip);
                const buf = out[done..][0..len];
                if (ptr == 0) @memset(buf, 0) else try fs.driver.data(ptr, skip, buf);
                done += len;
            }
            return count;
        }
        pub fn readFile(fs: Fs, user: User, h: Handle, offset: u64, out: []u8) !usize {
            const n = try fs.getattr(h);
            if (n.mode & 0xf000 != 0x8000) return error.NotFile;
            try n.require(user, 4);
            return fs.read(n, offset, out);
        }
        pub fn readLink(fs: Fs, user: User, h: Handle, out: []u8) !Str {
            const n = try fs.getattr(h);
            if (n.mode & 0xf000 != 0xa000) return error.NotLink;
            try n.require(user, 4);
            if (n.size > 1024 or n.size > out.len) return error.NameTooLong;
            const buf = out[0..@intCast(n.size)];
            if (n.blocks == 0) {
                if (n.size > 15 * fs.driver.pointerSize()) return error.BadLink;
                @memcpy(buf, n.pointers[0..buf.len]);
            } else _ = try fs.read(n, 0, buf);
            if (std.mem.indexOfScalar(u8, buf, 0) != null) return error.BadLink;
            return buf;
        }
        fn next(fs: Fs, n: Inode, cookie: *u64) !?Entry {
            while (cookie.* < n.size) {
                var hdr: [8]u8 = undefined;
                if (try fs.read(n, cookie.*, &hdr) != 8) return error.BadDirectory;
                const id = std.mem.readInt(u32, hdr[0..4], fs.driver.order);
                const len = std.mem.readInt(u16, hdr[4..6], fs.driver.order);
                const namelen = hdr[Driver.name_length];
                if (len < 8 or len % 4 != 0 or len > n.size - cookie.* or len > fs.driver.block_size - cookie.* % fs.driver.block_size) return error.BadDirectory;
                const start = cookie.*;
                cookie.* += len;
                if (id == 0) continue;
                if (namelen == 0 or namelen > len - 8) return error.BadDirectory;
                var entry = Entry{ .id = handle(id), .len = namelen };
                if (try fs.read(n, start + 8, entry.bytes[0..namelen]) != namelen) return error.BadDirectory;
                return entry;
            }
            return null;
        }
        /// Set cookie to zero to start, then pass it back unchanged.
        pub fn readDir(fs: Fs, user: User, h: Handle, cookie: *u64) !?Entry {
            const n = try fs.getattr(h);
            if (n.mode & 0xf000 != 0x4000) return error.NotDirectory;
            try n.require(user, 4);
            return fs.next(n, cookie);
        }
        pub fn lookup(fs: Fs, user: User, h: Handle, name: Str) !Handle {
            const n = try fs.getattr(h);
            if (n.mode & 0xf000 != 0x4000) return error.NotDirectory;
            try n.require(user, 1);
            var cookie: u64 = 0;
            while (try fs.next(n, &cookie)) |entry| {
                if (std.mem.eql(u8, entry.name(), name)) return entry.id;
            }
            return error.FileNotFound;
        }
    };
}
