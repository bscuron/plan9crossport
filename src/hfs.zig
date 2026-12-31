// HFS Plus and HFSX. See LICENSE.diskfs.
const std = @import("std");
const unix = @import("unixfs.zig");
const Disk = @import("diskfs.zig").Disk;
const fold = @import("hfsfold.zig").fold;
const Str = []const u8;
const Allocator = std.mem.Allocator;
const Handle = [5]u8;

fn word(b: Str) u16 {
    return std.mem.readInt(u16, b[0..2], .big);
}
fn long(b: Str) u32 {
    return std.mem.readInt(u32, b[0..4], .big);
}
fn quad(b: Str) u64 {
    return std.mem.readInt(u64, b[0..8], .big);
}
fn put(b: []u8, n: u32) void {
    std.mem.writeInt(u32, b[0..4], n, .big);
}
fn handle(id: u32, resource: bool) Handle {
    var h: Handle = undefined;
    h[0] = @intFromBool(resource);
    put(h[1..], id);
    return h;
}
fn matches(a: Str, b: Str, sensitive: bool) bool {
    if (sensitive) return std.mem.eql(u8, a, b);
    if ((std.unicode.calcUtf16LeLen(b) catch return false) > 255) return false;
    var left: [255]u16 = undefined;
    var right: [255]u16 = undefined;
    const na = std.unicode.utf8ToUtf16Le(&left, a) catch return false;
    const nb = std.unicode.utf8ToUtf16Le(&right, b) catch return false;
    var i: usize = 0;
    var j: usize = 0;
    while (true) {
        const x = next(left[0..na], &i);
        const y = next(right[0..nb], &j);
        if (x != y) return false;
        if (x == 0) return true;
    }
}
fn next(s: []const u16, i: *usize) u16 {
    while (i.* < s.len) {
        const c = fold(std.mem.littleToNative(u16, s[i.*]));
        i.* += 1;
        if (c != 0) return c;
    }
    return 0;
}
const Extent = struct { start: u32, count: u32 };
const Extents = [8]Extent;
fn parseExtents(b: Str) Extents {
    var ext: Extents = undefined;
    for (&ext, 0..) |*e, i| e.* = .{ .start = long(b[8 * i ..]), .count = long(b[8 * i + 4 ..]) };
    return ext;
}
const Fork = struct {
    id: u32,
    resource: bool,
    size: u64,
    blocks: u32,
    initial: Extents,

    fn parse(b: Str, id: u32, resource: bool) Fork {
        return .{ .id = id, .resource = resource, .size = quad(b), .blocks = long(b[12..]), .initial = parseExtents(b[16..]) };
    }
};
const Overflow = struct { id: u32, resource: bool, start: u32 };
const Node = struct {
    parent: u32,
    id: u32,
    name: Str,
    attr: unix.Inode,
    finder: [32]u8,
    special: u32,
    data: ?Fork = null,
    resource: ?Fork = null,
    apple_name: Str = "",

    fn available(n: *const Node) bool {
        return n.attr.mode & 0xf000 == 0x8000 and n.resource != null and n.resource.?.size != 0;
    }
};

pub const Hfs = struct {
    arena: std.heap.ArenaAllocator,
    disk: Disk,
    block_size: u32,
    blocks: u32,
    bitmap: Fork,
    sensitive: bool,
    catalog: std.AutoArrayHashMapUnmanaged(u32, Node) = .empty,
    overflow: std.AutoHashMapUnmanaged(Overflow, Extents) = .empty,
    metadata: u32 = 0,

    pub fn open(a: Allocator, source: Disk) !Hfs {
        var disk = source;
        var vh: [512]u8 = undefined;
        try disk.read(1024, &vh);
        if (word(&vh) == 0x4244 and (word(vh[124..]) == 0x482b or word(vh[124..]) == 0x4858)) {
            const unit: u64 = long(vh[20..]);
            const base = @as(u64, word(vh[28..])) * 512 + unit * word(vh[126..]);
            disk = try disk.part(base, unit * word(vh[128..]));
            try disk.read(1024, &vh);
        }
        const sensitive = switch (long(&vh)) {
            0x482b0004 => false,
            0x48580005 => true,
            else => return error.UnknownFormat,
        };
        const bs = long(vh[40..]);
        const blocks = long(vh[44..]);
        if (bs < 512 or !std.math.isPowerOfTwo(bs) or blocks == 0 or blocks > disk.size / bs) return error.BadSuperblock;
        var fs = Hfs{ .arena = std.heap.ArenaAllocator.init(a), .disk = disk, .block_size = bs, .blocks = blocks, .bitmap = Fork.parse(vh[112..], 6, false), .sensitive = sensitive };
        errdefer fs.deinit();
        try fs.tree(Fork.parse(vh[192..], 3, false));
        try fs.tree(Fork.parse(vh[272..], 4, false));
        if (!fs.catalog.contains(2)) return error.BadCatalog;
        try fs.resolveLinks();
        return fs;
    }
    pub fn deinit(fs: *Hfs) void {
        fs.arena.deinit();
    }
    pub fn sync(fs: *Hfs) !void {
        fs.disk.sync();
        const new = try open(fs.arena.child_allocator, fs.disk);
        fs.deinit();
        fs.* = new;
    }
    fn block(fs: *const Hfs, f: Fork, index: u32) !u32 {
        if (index >= f.blocks or f.blocks > fs.blocks) return error.BadBlock;
        var ext = f.initial;
        var base: u32 = 0;
        while (true) {
            const old = base;
            for (ext) |e| {
                if (e.count == 0) break;
                if (e.start >= fs.blocks or e.count > fs.blocks - e.start) return error.BadExtent;
                if (index - base < e.count) return e.start + (index - base);
                base += e.count;
            }
            if (base == old) return error.BadExtent;
            ext = fs.overflow.get(.{ .id = f.id, .resource = f.resource, .start = base }) orelse return error.MissingExtent;
        }
    }
    fn readFork(fs: *const Hfs, f: Fork, off: u64, buf: []u8) !void {
        if (f.size > @as(u64, f.blocks) * fs.block_size or off > f.size or buf.len > f.size - off) return error.BadFork;
        var done: usize = 0;
        while (done < buf.len) {
            const pos = off + done;
            const b = try fs.block(f, @intCast(pos / fs.block_size));
            const skip = pos % fs.block_size;
            const n: usize = @intCast(@min(buf.len - done, fs.block_size - skip));
            try fs.disk.read(@as(u64, b) * fs.block_size + skip, buf[done..][0..n]);
            done += n;
        }
    }
    pub fn readBlock(fs: *const Hfs, index: u32, buf: []u8) !void {
        if (buf.len != fs.block_size or index >= fs.blocks) return error.BadBlock;
        var bits: [1]u8 = undefined;
        try fs.readFork(fs.bitmap, index / 8, &bits);
        if (bits[0] & (@as(u8, 128) >> @intCast(index % 8)) == 0) return error.UnallocatedBlock;
        var entries = fs.overflow.iterator();
        while (entries.next()) |entry| {
            if (entry.key_ptr.id != 5) continue;
            for (entry.value_ptr.*) |e| if (index >= e.start and index - e.start < e.count) return error.BadBlock;
        }
        try fs.disk.read(@as(u64, index) * fs.block_size, buf);
    }

    // The leaf chain is already in catalog order. Index it once, so lookup
    // by file id works even for volumes with missing thread records.
    fn tree(fs: *Hfs, f: Fork) !void {
        var hdr: [54]u8 = undefined;
        try fs.readFork(f, 0, &hdr);
        const size: usize = word(hdr[32..]);
        const count = long(hdr[36..]);
        if (hdr[8] != 1 or size < 512 or !std.math.isPowerOfTwo(size) or count > f.size / size) return error.BadTree;
        if (f.id == 4) fs.sensitive = fs.sensitive and hdr[51] == 0xbc;
        const tmp = fs.arena.child_allocator;
        const buf = try tmp.alloc(u8, size);
        defer tmp.free(buf);
        var leaf = long(hdr[24..]);
        var prev: u32 = 0;
        var remaining = count;
        while (leaf != 0) {
            if (leaf >= count or remaining == 0) return error.BadTree;
            remaining -= 1;
            try fs.readFork(f, @as(u64, leaf) * size, buf);
            if (buf[8] != 255 or long(buf[4..]) != prev) return error.BadTree;
            const records: usize = word(buf[10..]);
            if (records > (size - 16) / 2) return error.BadTree;
            const tail = size - 2 * (records + 1);
            for (0..records) |i| {
                const start = word(buf[size - 2 * i - 2 ..]);
                const end = word(buf[size - 2 * i - 4 ..]);
                if (start < 14 or end > tail or end <= start or end - start < 4) return error.BadRecord;
                const rec = buf[start..end];
                const keysize: usize = @as(usize, word(rec)) + 2;
                if (keysize > rec.len - 2) return error.BadRecord;
                const key = rec[2..keysize];
                const value = rec[keysize..];
                if (f.id == 3) {
                    if (key.len != 10 or value.len < 64) return error.BadExtent;
                    const k = Overflow{ .id = long(key[2..]), .resource = key[0] == 255, .start = long(key[6..]) };
                    try fs.overflow.put(fs.arena.allocator(), k, parseExtents(value));
                } else try fs.record(key, value);
            }
            prev = leaf;
            leaf = long(buf);
        }
    }
    fn record(fs: *Hfs, key: Str, v: Str) !void {
        const file = switch (word(v)) {
            1 => false,
            2 => true,
            3, 4 => return,
            else => return error.BadRecord,
        };
        if (key.len < 6 or v.len < 88 or (file and v.len < 248)) return error.BadRecord;
        const length: usize = word(key[4..]);
        if (length > 255 or key.len != 6 + 2 * length) return error.BadRecord;
        var words: [255]u16 = undefined;
        for (words[0..length], 0..) |*w, i| {
            const c = word(key[6 + 2 * i ..]);
            w.* = std.mem.nativeToLittle(u16, if (c == '/') ':' else c);
        }
        const a = fs.arena.allocator();
        const name = try std.unicode.utf16LeToUtf8Alloc(a, words[0..length]);
        const id = long(v[8..]);
        const parent = long(key);
        var n = Node{ .parent = parent, .id = id, .name = name, .finder = v[48..80].*, .special = long(v[44..]), .attr = .{ .mode = word(v[42..]), .uid = long(v[32..]), .gid = long(v[36..]), .size = 0, .blocks = 0, .links = 1, .mtime = @as(i64, long(v[16..])) - 2082844800, .ctime = @as(i64, long(v[20..])) - 2082844800, .atime = @as(i64, long(v[24..])) - 2082844800 } };
        if (n.attr.mode & 0xf000 == 0) n.attr.mode = if (file) 0x81a4 else 0x41ed;
        if (file) {
            n.data = Fork.parse(v[88..], id, false);
            n.resource = Fork.parse(v[168..], id, true);
            n.attr.size = n.data.?.size;
            n.attr.blocks = n.data.?.blocks;
            if (n.available()) n.apple_name = try std.mem.concat(a, u8, &.{ "._", name });
        } else if (parent == 2 and std.mem.eql(u8, name, "\x00\x00\x00\x00HFS+ Private Data")) fs.metadata = id;
        if (fs.catalog.contains(id)) return error.BadCatalog;
        try fs.catalog.put(a, id, n);
    }
    fn find(fs: *const Hfs, parent: u32, name: Str) ?*const Node {
        for (fs.catalog.values()) |*n| if (n.parent == parent and matches(n.name, name, fs.sensitive)) return n;
        return null;
    }
    fn resolveLinks(fs: *Hfs) !void {
        if (fs.metadata == 0) return;
        for (fs.catalog.values()) |*n| {
            if (!std.mem.eql(u8, n.finder[0..8], "hlnkhfs+")) continue;
            var buf: [32]u8 = undefined;
            const target = fs.find(fs.metadata, try std.fmt.bufPrint(&buf, "iNode{d}", .{n.special})) orelse continue;
            n.attr = target.attr;
            n.attr.links = @truncate(target.special);
            n.finder = target.finder;
            n.data = target.data;
            n.resource = target.resource;
            if (n.available()) n.apple_name = try std.mem.concat(fs.arena.allocator(), u8, &.{ "._", n.name });
        }
    }
    pub fn root(_: *const Hfs) Handle {
        return handle(2, false);
    }
    fn node(fs: *const Hfs, h: Handle) !*const Node {
        const n = fs.catalog.getPtr(long(h[1..])) orelse return error.BadHandle;
        if (h[0] > 1 or (h[0] == 1 and !n.available())) return error.BadHandle;
        return n;
    }
    pub fn getattr(fs: *const Hfs, h: Handle) !unix.Inode {
        const n = try fs.node(h);
        var attr = n.attr;
        if (h[0] != 0) {
            attr.size = try std.math.add(u64, n.resource.?.size, 82);
            attr.blocks = n.resource.?.blocks;
        }
        return attr;
    }
    pub fn lookup(fs: *const Hfs, user: unix.User, h: Handle, name: Str) !Handle {
        const n = try fs.node(h);
        if (n.attr.mode & 0xf000 != 0x4000) return error.NotDirectory;
        if (n.attr.access(user) & 1 == 0) return error.PermissionDenied;
        if (std.mem.eql(u8, name, ".")) return h;
        if (std.mem.eql(u8, name, "..")) return handle(n.parent, false);
        if (fs.find(n.id, name)) |file| return handle(file.id, false);
        if (std.mem.startsWith(u8, name, "._")) {
            if (fs.find(n.id, name[2..])) |file| if (file.available()) return handle(file.id, true);
        }
        return error.FileNotFound;
    }
    pub const Entry = struct { id: Handle, name: Str };
    pub fn readDir(fs: *const Hfs, user: unix.User, h: Handle, cookie: *u64) !?Entry {
        const n = try fs.node(h);
        if (n.attr.mode & 0xf000 != 0x4000) return error.NotDirectory;
        if (n.attr.access(user) & 4 == 0) return error.PermissionDenied;
        const entries = fs.catalog.values();
        while (cookie.* / 2 < entries.len) {
            const child = &entries[@intCast(cookie.* / 2)];
            const resource = cookie.* % 2 != 0;
            cookie.* += 1;
            if (child.parent != n.id or (resource and !child.available()) or std.mem.indexOfScalar(u8, child.name, 0) != null) continue;
            return .{ .id = handle(child.id, resource), .name = if (resource) child.apple_name else child.name };
        }
        return null;
    }
    pub fn readFile(fs: *const Hfs, user: unix.User, h: Handle, offset: u64, out: []u8) !usize {
        const n = try fs.node(h);
        if (n.attr.mode & 0xf000 != 0x8000 or n.data == null) return error.NotFile;
        if (n.attr.access(user) & 4 == 0) return error.PermissionDenied;
        const attr = try fs.getattr(h);
        const size: usize = @intCast(@min(out.len, attr.size -| offset));
        if (size == 0) return 0;
        if (h[0] == 0) {
            try fs.readFork(n.data.?, offset, out[0..size]);
        } else {
            const fork = n.resource.?;
            if (fork.size > std.math.maxInt(u32)) return error.FileTooLarge;
            var ad: [82]u8 = @splat(0);
            put(&ad, 0x00051607);
            put(ad[4..], 0x00020000);
            ad[25] = 2;
            put(ad[26..], 9);
            put(ad[30..], 50);
            put(ad[34..], 32);
            put(ad[38..], 2);
            put(ad[42..], 82);
            put(ad[46..], @intCast(fork.size));
            @memcpy(ad[50..], &n.finder);
            const header: usize = @intCast(@min(size, 82 -| offset));
            if (header != 0) @memcpy(out[0..header], ad[@intCast(offset)..][0..header]);
            if (header < size) try fs.readFork(fork, offset + header - 82, out[header..size]);
        }
        return size;
    }
    pub fn readLink(fs: *const Hfs, user: unix.User, h: Handle, out: []u8) !Str {
        const n = try fs.node(h);
        if (n.attr.mode & 0xf000 != 0xa000 or n.data == null) return error.NotLink;
        if (n.attr.access(user) & 4 == 0) return error.PermissionDenied;
        if (n.attr.size > out.len) return error.NameTooLong;
        const buf = out[0..@intCast(n.attr.size)];
        try fs.readFork(n.data.?, 0, buf);
        return buf;
    }
};

test "HFS+ catalog, case folding, data and AppleDouble resource forks" {
    const t = std.testing;
    const fixture = struct {
        fn u(b: []u8, n: u16) void {
            std.mem.writeInt(u16, b[0..2], n, .big);
        }
        fn fork(b: []u8, size: u32, start: u32, blocks: u32) void {
            put(b[4..], size);
            put(b[12..], blocks);
            put(b[16..], start);
            put(b[20..], blocks);
        }
        fn header(b: []u8, catalog: bool) void {
            b[8] = 1;
            u(b[32..], 512);
            put(b[36..], if (catalog) 2 else 1);
            if (catalog) put(b[24..], 1);
        }
        fn record(b: []u8, name: Str, id: u32) []u8 {
            u(b, @intCast(6 + 2 * name.len));
            put(b[2..], if (id == 2) 1 else 2);
            u(b[6..], @intCast(name.len));
            for (name, 0..) |c, i| u(b[8 + i * 2 ..], c);
            const v = b[8 + 2 * name.len ..];
            u(v, if (id == 2) 1 else 2);
            put(v[8..], id);
            u(v[42..], if (id == 2) 0x41ed else 0x81a4);
            return v;
        }
    };
    var image: [512 * 12]u8 = @splat(0);
    const vh = image[1024..];
    put(vh, 0x482b0004);
    put(vh[40..], 512);
    put(vh[44..], 12);
    fixture.fork(vh[112..], 2, 3, 1);
    image[1536] = 0xff;
    image[1537] = 0x80;
    fixture.fork(vh[192..], 512, 4, 1);
    fixture.fork(vh[272..], 1024, 5, 2);
    fixture.header(image[2048..], false);
    fixture.header(image[2560..], true);
    const leaf = image[3072..3584];
    leaf[8] = 255;
    fixture.u(leaf[10..], 2);
    fixture.u(leaf[510..], 14);
    fixture.u(leaf[508..], 118);
    fixture.u(leaf[506..], 382);
    _ = fixture.record(leaf[14..], "disk", 2);
    const f = fixture.record(leaf[118..], "A/bC", 16);
    fixture.fork(f[88..], 3, 7, 1);
    fixture.fork(f[168..], 2, 8, 1);
    @memcpy(image[3584..3587], "xyz");
    @memcpy(image[4096..4098], "rs");
    var fs = try Hfs.open(t.allocator, Disk.memory(t.io, &image));
    defer fs.deinit();
    const user = unix.User{ .uid = 2, .gid = 4 };
    const root = fs.root();
    var buf: [512]u8 = undefined;
    const file = try fs.lookup(user, root, "a:bc");
    try t.expectEqual(3, try fs.readFile(user, file, 0, &buf));
    try t.expectEqualStrings("xyz", buf[0..3]);
    const apple = try fs.lookup(user, root, "._a:bc");
    try t.expectEqual(84, try fs.readFile(user, apple, 0, &buf));
    try t.expectEqual(0x51607, long(&buf));
    try t.expectEqualStrings("rs", buf[82..84]);
    var cookie: u64 = 0;
    try t.expectEqualStrings("A:bC", (try fs.readDir(user, root, &cookie)).?.name);
    try t.expectEqualStrings("._A:bC", (try fs.readDir(user, root, &cookie)).?.name);
    try t.expectEqual(null, try fs.readDir(user, root, &cookie));
    try fs.readBlock(8, &buf);
    try t.expectError(error.UnallocatedBlock, fs.readBlock(9, &buf));
    try t.expectError(error.NotLink, fs.readLink(user, file, &buf));
    put(vh, 0x48580005);
    image[2560 + 51] = 0xbc;
    try fs.sync();
    try t.expectError(error.FileNotFound, fs.lookup(user, root, "a:bc"));
    try t.expectEqual(file, try fs.lookup(user, root, "A:bC"));
    fixture.u(leaf[508..], 600);
    try t.expectError(error.BadRecord, fs.sync());
}
