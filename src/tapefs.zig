const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Disk = @import("diskfs.zig").Disk;
const Command = @import("command.zig").Command;
const server = @import("ramfs.zig");
const account = @import("ls.zig").account;
const Str = []const u8;
const directory: u32 = 0x80000000;
const Record = struct {
    mode: u32,
    uid: u32,
    gid: u32,
    mtime: u32,
    offset: u64,
    size: u64,
    reader: ?server.ImageReader = null,
};

// The cache owns one uncompressed DEFLATE member, shared by clients.
// Stored members are read directly from their contiguous disk extents.
const ZipCache = struct {
    a: Allocator,
    disk: Disk,
    mutex: Io.Mutex = .init,
    last: ?*Member = null,
    data: []u8 = &.{},

    fn deinit(c: *ZipCache) void {
        c.a.free(c.data);
    }

    const Member = struct {
        cache: *ZipCache,
        start: u64,
        size: usize,
        crc: u32,

        fn read(context: *anyopaque, off: u64, out: []u8) anyerror!void {
            const m: *Member = @ptrCast(@alignCast(context));
            const cache = m.cache;
            const io = cache.disk.io;
            try cache.mutex.lock(io);
            defer cache.mutex.unlock(io);
            if (cache.last != m) {
                cache.deinit();
                cache.last = null;
                cache.data = &.{};
                const bytes = try cache.a.alloc(u8, m.size);
                errdefer cache.a.free(bytes);
                var buffer: [8192]u8 = undefined;
                var reader = cache.disk.source.file.reader(io, &buffer);
                try reader.seekTo(m.start);
                var writer = Io.Writer.fixed(bytes);
                const stats = try @import("flate.zig").inflate(cache.a, &reader.interface, &writer);
                if (stats.size != m.size or stats.crc != m.crc) return error.BadChecksum;
                cache.data = bytes;
                cache.last = m;
            }
            @memcpy(out, cache.data[@intCast(off)..][0..out.len]);
        }
    };
};

const Tree = struct {
    a: Allocator,
    disk: Disk,
    entries: std.ArrayList(server.ImageEntry) = .empty,
    paths: std.StringHashMapUnmanaged(usize) = .empty,
    passwd: Str = "",
    group: Str = "",

    fn root(tree: *Tree, user: Str, now: u32) !void {
        try tree.entries.append(tree.a, .{ .offset = 0, .parent = 0, .stat = .{ .name = ".", .mode = directory | 0o775, .uid = user, .gid = user, .muid = user, .atime = now, .mtime = now, .qid = .{ .kind = 0x80 } } });
    }

    fn add(tree: *Tree, path: Str, r: Record) !void {
        var rest = std.mem.trim(u8, path, "/");
        var parent: usize = 0;
        if (r.reader == null and (r.offset > tree.disk.size or r.size > tree.disk.size - r.offset)) return error.BadRecord;
        while (rest.len > 0) {
            const end = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
            const name = rest[0..end];
            rest = std.mem.trimStart(u8, rest[end..], "/");
            if (std.mem.eql(u8, name, ".")) continue;
            if (std.mem.eql(u8, name, "..") or std.mem.indexOfScalar(u8, name, 0) != null) return error.BadName;
            const key = try std.fmt.allocPrint(tree.a, "{d}/{s}", .{ parent, name });
            const result = try tree.paths.getOrPut(tree.a, key);
            const last = rest.len == 0;
            const mode = if (last) r.mode | 0o400 else directory | 0o555;
            const dir = mode & directory != 0;
            if (result.found_existing) {
                const idx = result.value_ptr.*;
                const prev = tree.entries.items[idx].stat;
                if ((prev.mode & directory != 0) != dir) return error.BadDirectory;
                if (!last) {
                    parent = idx;
                    continue;
                }
            } else {
                result.value_ptr.* = tree.entries.items.len;
                try tree.entries.append(tree.a, undefined);
            }
            const idx = result.value_ptr.*;
            const uid = try account(tree.a, tree.passwd, r.uid);
            const gid = try account(tree.a, tree.group, r.gid);
            tree.entries.items[idx] = .{ .parent = parent, .offset = if (dir) 0 else r.offset, .reader = if (dir) null else r.reader, .stat = .{
                .mode = mode,
                .name = try tree.a.dupe(u8, name),
                .uid = uid,
                .gid = gid,
                .muid = uid,
                .atime = r.mtime,
                .mtime = r.mtime,
                .length = if (dir) 0 else r.size,
                .qid = .{ .kind = if (dir) 0x80 else 0, .path = idx },
            } };
            parent = idx;
        }
    }

    fn zip(tree: *Tree, cache: *ZipCache, zone: ?Str) !void {
        var buf: [8192]u8 = undefined;
        const io = tree.disk.io;
        var file = tree.disk.source.file.reader(io, &buf);
        var it = try std.zip.Iterator.init(&file);
        while (try it.next()) |entry| {
            if (entry.flags.encrypted) return error.UnsupportedZip;
            try file.seekTo(entry.file_offset);
            const header = try file.interface.takeStruct(std.zip.LocalFileHeader, .little);
            if (!std.mem.eql(u8, &header.signature, &std.zip.local_file_header_sig) or header.flags.encrypted or header.compression_method != entry.compression_method) return error.BadHeader;
            const start = entry.file_offset + @sizeOf(std.zip.LocalFileHeader) + header.filename_len + header.extra_len;
            if (start > tree.disk.size or entry.compressed_size > tree.disk.size - start) return error.BadRecord;
            var namebuf: [4096]u8 = undefined;
            const name = try entry.getFilename(&file, &namebuf, .{ .allow_backslashes = true });
            const time = @import("calendar.zig").DosTime{ .time = entry.last_modification_time, .date = entry.last_modification_date };
            var info = Record{
                .uid = 0,
                .gid = 0,
                .mode = if (std.mem.endsWith(u8, name, "/")) directory | 0o755 else 0o644,
                .mtime = @truncate(@as(u64, @bitCast(time.seconds(io, zone)))),
                .offset = start,
                .size = entry.uncompressed_size,
            };
            switch (entry.compression_method) {
                .store => if (entry.compressed_size != entry.uncompressed_size) return error.BadRecord,
                .deflate => {
                    const member = try tree.a.create(ZipCache.Member);
                    member.* = .{ .cache = cache, .start = start, .size = std.math.cast(usize, entry.uncompressed_size) orelse return error.FileTooLarge, .crc = entry.crc32 };
                    info.reader = .{ .context = member, .read = ZipCache.Member.read };
                },
                else => return error.UnsupportedCompression,
            }
            try tree.add(name, info);
        }
    }
    fn tar(tree: *Tree) !void {
        var h: [512]u8 = undefined;
        var pos: u64 = 0;
        while (pos < tree.disk.size) {
            try tree.disk.read(pos, &h);
            if (h[0] == 0) break;
            var sum: u32 = 0;
            for (h, 0..) |b, i| sum += if (i >= 148 and i < 156) ' ' else b;
            if (sum != try octal(u32, h[148..156])) return error.BadChecksum;
            const raw = std.mem.sliceTo(h[0..100], 0);
            const prefix = if (std.mem.eql(u8, h[257..263], "ustar\x00")) std.mem.sliceTo(h[345..500], 0) else "";
            const name = if (prefix.len == 0) raw else try std.mem.concat(tree.a, u8, &.{ prefix, "/", raw });
            const mode = try octal(u32, h[100..108]);
            const dir = h[156] == '5' or mode & 0o170000 == 0o40000 or std.mem.endsWith(u8, name, "/");
            const size = if (h[124] == 0x80) std.mem.readInt(u64, h[128..136], .big) else try octal(u64, h[124..136]);
            pos += 512;
            if (size > tree.disk.size - pos) return error.BadRecord;
            if (h[156] != '1' and h[156] != 's') try tree.add(name, .{
                .mode = (mode & 0o777) | @as(u32, if (dir) directory else 0),
                .uid = try octal(u32, h[108..116]),
                .gid = try octal(u32, h[116..124]),
                .mtime = @truncate(try octal(u64, h[136..148])),
                .size = size,
                .offset = pos,
            });
            pos = try std.math.add(u64, pos + size, (512 - size % 512) % 512);
        }
    }
    fn cpio(tree: *Tree) !void {
        var h: [76]u8 = undefined;
        var pos: u64 = 0;
        var path: [4096]u8 = undefined;
        while (pos < tree.disk.size) {
            try tree.disk.read(pos, &h);
            if (!std.mem.eql(u8, h[0..6], "070707")) return error.BadMagic;
            const len = try octal(usize, h[59..65]);
            if (len == 0 or len > path.len) return error.BadName;
            pos += h.len;
            try tree.disk.read(pos, path[0..len]);
            if (path[len - 1] != 0) return error.BadName;
            const name = path[0 .. len - 1];
            if (name.len == 0 or std.mem.eql(u8, name, "TRAILER!!!")) break;
            pos += len;
            const mode = try octal(u32, h[18..24]);
            const size = try octal(u64, h[65..76]);
            try tree.add(name, .{
                .mode = switch (mode & 0o170000) {
                    0o040000 => directory | (mode & 0o777),
                    0o100000 => mode & 0o777,
                    else => 0,
                },
                .uid = try octal(u32, h[24..30]),
                .gid = try octal(u32, h[30..36]),
                .mtime = @truncate(try octal(u64, h[48..59])),
                .size = size,
                .offset = pos,
            });
            pos += size;
        }
    }
    fn tape(tree: *Tree, tp: bool, seconds: bool) !usize {
        var h: [64]u8 = undefined;
        var bad: usize = 0;
        const count: usize = if (tp) 496 else 192;
        for (0..count) |i| {
            const pos = 512 + i * 64;
            if (pos + 64 > tree.disk.size) break;
            try tree.disk.read(pos, &h);
            var sum: u16 = 0;
            for (0..32) |j| sum +%= little(h[2 * j ..]);
            if (sum != 0) {
                bad += 1;
                if (!tp) std.debug.print("cksum failure\n", .{});
                continue;
            }
            const start: usize = if (tp) 40 else 36;
            const addr = little(h[start + 4 ..]);
            if (h[0] == 0 or addr == 0) continue;
            const time = pdp(h[start..]);
            try tree.add(std.mem.sliceTo(h[0..32], 0), .{
                .mode = h[32],
                .uid = if (tp) h[34] else h[33],
                .gid = if (tp) h[35] else 0,
                .mtime = if (tp or seconds) time else time / 60 + 3 * 365 * 86400,
                .size = if (tp) (@as(u32, h[37]) << 16) + little(h[38..]) else little(h[34..]),
                .offset = @as(u64, addr) * 512,
            });
        }
        return bad;
    }
};
fn octal(comptime T: type, field: Str) !T {
    const value = std.mem.trim(u8, field, " \x00");
    if (value.len == 0) return 0;
    return std.fmt.parseInt(T, value, 8);
}
fn little(b: Str) u16 {
    return std.mem.readInt(u16, b[0..2], .little);
}
fn pdp(b: Str) u32 {
    return (@as(u32, little(b)) << 16) | little(b[2..]);
}

pub fn run(io: Io, alloc: Allocator, cmd: Command, user: Str, env: *const std.process.Environ.Map, args: []const [:0]const u8, out: *Io.Writer) !u8 {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var stdio = false;
    var service: ?Str = null;
    var debug = false;
    var seconds = false;
    var passwd: Str = "";
    var groups: Str = "";
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (arg.len < 2 or arg[0] != '-') break;
        for (arg[1..], 2..) |flag, j| switch (flag) {
            'i' => stdio = true,
            'v' => debug = true,
            'n' => seconds = true,
            's', 'p', 'g' => {
                var value: Str = arg[j..];
                if (value.len == 0) {
                    i += 1;
                    if (i >= args.len) return error.Usage;
                    value = args[i];
                }
                if (flag == 's') service = value else {
                    const data = try Io.Dir.cwd().readFileAlloc(io, value, a, .limited(1 << 24));
                    if (flag == 'p') passwd = data else groups = data;
                }
                break;
            },
            else => return error.Usage,
        };
    }
    if (i + 1 != args.len or stdio == (service != null)) return error.Usage;
    const disk = try Disk.open(io, .cwd(), args[i]);
    defer disk.close();
    var tree = Tree{ .disk = disk, .a = a, .passwd = passwd, .group = groups };
    try tree.root(user, @intCast(Io.Timestamp.now(io, .real).toSeconds()));
    var cache = ZipCache{ .a = alloc, .disk = disk };
    defer cache.deinit();
    switch (cmd) {
        .zipfs => try tree.zip(&cache, env.get("timezone")),
        .tarfs => try tree.tar(),
        .cpiofs => try tree.cpio(),
        .tapfs, .tpfs => {
            const bad = try tree.tape(cmd == .tpfs, seconds);
            if (cmd == .tpfs) std.debug.print("{d} bad checksums, {d} good\n", .{ bad, 496 - bad });
        },
        else => unreachable,
    }
    const host = server.Image{ .allocator = alloc, .name = @tagName(cmd), .disk = disk, .entries = tree.entries.items, .debug = debug };
    try host.serve(user, env, service, out);
    return 0;
}

test "tapefs cpio payload offset and nested path" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const header = "070707" ++ "000000" ++ "000001" ++ "100644" ++ "000007" ++ "000011" ++ "000001" ++ "000000" ++ "00000000001" ++ "000004" ++ "00000000003";
    const data = header ++ "d/f\x00xyz";
    var tree = Tree{ .disk = Disk.memory(t.io, data), .a = arena.allocator(), .passwd = "ben:x:7:0\n" };
    try tree.root("sys", 0);
    try tree.cpio();
    try t.expectEqual(3, tree.entries.items.len);
    const file = tree.entries.items[2];
    try t.expectEqual(1, file.parent);
    try t.expectEqualStrings("f", file.stat.name);
    try t.expectEqualStrings("ben", file.stat.uid);
    try t.expectEqualStrings("xyz", data[file.offset..]);
}

test "tap and tp tapes use PDP-11 words and sector offsets" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    for ([_]bool{ false, true }) |tp| {
        var data: [1027]u8 = @splat(0);
        const h = data[512..576];
        @memcpy(h[0..4], "test");
        const time: usize = if (tp) 40 else 36;
        h[time - 2] = 3;
        h[time..][0..4].* = .{ 2, 1, 4, 3 };
        h[time + 4] = 2;
        var sum: u16 = 0;
        for (0..31) |i| sum +%= little(h[2 * i ..]);
        std.mem.writeInt(u16, h[62..64], 0 -% sum, .little);
        var tree = Tree{ .a = arena.allocator(), .disk = Disk.memory(t.io, &data) };
        try tree.root("sys", 0);
        try t.expectEqual(0, try tree.tape(tp, true));
        const file = tree.entries.items[1];
        try t.expectEqual(0x01020304, file.stat.mtime);
        try t.expectEqual(1024, file.offset);
        try t.expectEqual(3, file.stat.length);
    }
}
