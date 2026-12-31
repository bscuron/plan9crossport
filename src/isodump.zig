// Incremental dump9660 images have a chain of "plan 9 dump cd" sectors.
// A sector identifies an immutable ISO and optional Joliet directory.
// Only the catalogue and path tables after the final marker are disposable.
const std = @import("std");
const Io = std.Io;
const Alloc = std.mem.Allocator;
const Str = []const u8;
const Entry = @import("proto.zig").Entry;
const Disk = @import("diskfs.zig").Disk;
const magic = "plan 9 dump cd\n";
pub const Extent = struct { lba: u32, len: u32 };
pub const Child = struct { name: Str, extent: Extent };
const Key = struct { digest: [32]u8, len: u32 };
const Sector = [2048]u8;

fn key(d: Disk, start: u64, len: u32) !Key {
    var result = Key{ .digest = undefined, .len = len };
    var h = std.crypto.hash.Blake3.init(.{});
    var buf: [16384]u8 = undefined;
    var pos: u64 = 0;
    while (pos < len) {
        const n = @min(buf.len, len - pos);
        try d.read(start + pos, buf[0..n]);
        h.update(buf[0..n]);
        pos += n;
    }
    h.final(&result.digest);
    return result;
}

fn directory(a: Alloc, name: Str, now: u32) !*Entry {
    const e = try a.create(Entry);
    e.* = .{ .name = name, .mtime = now, .atime = now, .uid = "sys", .gid = "sys", .size = 0, .mode = 0x80000000 | 0o755, .source = "" };
    return e;
}

fn field(words: anytype) !u32 {
    return std.fmt.parseInt(u32, words.next() orelse return error.BadDump, 10);
}

pub const Archive = struct {
    a: Alloc,
    now: u32,
    limit: u64,
    root: *Entry,
    day: *Entry,
    name: Str = "",
    old: ?Disk = null,
    first: u32 = 0,
    marker: u32 = 0,
    next: u32 = 0,
    prev: std.AutoHashMapUnmanaged(*Entry, [2]Extent) = .empty,
    visited: std.AutoHashMapUnmanaged(u64, void) = .empty,
    files: std.AutoHashMapUnmanaged(Key, u32) = .empty,
    seen: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    roots: [2]Extent = @splat(.{ .lba = 0, .len = 0 }),
    mapping: ?*Entry = null,
    previous: usize = 0,
    map_lba: u32 = 0,

    pub fn init(io: Io, a: Alloc, path: Str, tree: *Entry, options: anytype, now: u32, zone: ?Str, limit: u64) !Archive {
        var ar = Archive{ .a = a, .now = now, .day = tree, .root = try directory(a, "", now), .limit = limit };
        errdefer ar.deinit();
        ar.old = @import("ventimove.zig").locked(io, path, true) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        if (ar.old) |old| {
            var pvd: Sector = undefined;
            try old.read(16 * 2048, &pvd);
            if (!std.mem.eql(u8, pvd[0..7], "\x01CD001\x01")) return error.NotDumpImage;
            if (std.mem.readInt(u16, pvd[128..130], .little) != 2048) return error.BadBlockSize;
            const system = pvd[8..40];
            options.plan9 = std.mem.indexOf(u8, system, "PLAN 9") != null;
            options.rock = std.mem.indexOf(u8, system, "RRIP") != null;
            options.conform = std.mem.indexOf(u8, system, "ISO9660") != null;
            try old.read(17 * 2048, &pvd);
            options.joliet = pvd[0] == 2;
        }
        ar.first = if (options.joliet) 19 else 18;
        ar.marker = ar.first;
        const date = @import("calendar.zig").Civil.localTime(io, zone, now);
        ar.name = try std.fmt.allocPrint(a, "{d}/{d:0>2}{d:0>2}", .{ date.year, date.month, date.day });
        return ar;
    }
    pub fn deinit(ar: *Archive) void {
        if (ar.old) |disk| disk.close();
    }

    fn year(ar: *Archive, name: Str, now: u32) !*Entry {
        for (ar.root.children.items) |e| if (std.mem.eql(u8, e.name, name)) return e;
        const e = try directory(ar.a, name, now);
        try ar.root.children.append(ar.a, e);
        return e;
    }

    pub fn read(ar: *Archive, names: anytype, joliet: bool) !void {
        if (ar.old) |d| while (true) {
            var data: Sector = undefined;
            try d.read(@as(u64, ar.marker) * 2048, &data);
            if (!std.mem.startsWith(u8, &data, magic)) return error.NotDumpImage;
            if (data[magic.len] == 0) break;
            var words = std.mem.tokenizeAny(u8, std.mem.sliceTo(data[magic.len..], '\n'), " \t");
            const name = try ar.a.dupe(u8, words.next() orelse return error.BadDump);
            if (name.len < 9 or name[4] != '/' or std.mem.findNone(u8, name[0..4], "0123456789") != null or std.mem.findNone(u8, name[5..], "0123456789") != null) return error.BadDump;
            const time = try field(&words);
            const next = try field(&words);
            if (next <= ar.marker or next >= d.size / 2048) return error.BadDump;
            const base = try field(&words);
            const bytes = try field(&words);
            if (bytes > 64 * 1024 * 1024 or @as(u64, base) * 2048 + bytes > @as(u64, next) * 2048) return error.BadDump;
            if (bytes != 0) {
                const map = try ar.a.alloc(u8, bytes);
                try d.read(@as(u64, base) * 2048, map);
                var lines = std.mem.tokenizeScalar(u8, map, '\n');
                while (lines.next()) |line| {
                    if (line.len < 9 or line[7] != ' ') return error.BadMapping;
                    try names.map.put(ar.a, line[8..], line[0..7]);
                }
                try names.records.appendSlice(ar.a, map);
            }
            const y = try ar.year(name[0..4], time);
            for (y.children.items) |e| if (std.mem.eql(u8, e.name, name[5..])) return error.BadDump;
            const day = try directory(ar.a, name[5..], time);
            try y.children.append(ar.a, day);
            var roots: [2]Extent = @splat(.{ .lba = 0, .len = 0 });
            for (roots[0..if (joliet) @as(usize, 2) else 1]) |*root| root.* = .{ .lba = try field(&words), .len = try field(&words) };
            try ar.prev.put(ar.a, day, roots);
            ar.marker = next;
        };
        ar.previous = names.records.items.len;
        const y = try ar.year(ar.name[0..4], ar.now);
        const base = ar.name;
        var suffix: u32 = 1;
        while (true) : (suffix += 1) {
            for (y.children.items) |e| {
                if (std.mem.eql(u8, e.name, ar.name[5..])) break;
            } else break;
            ar.name = try std.fmt.allocPrint(ar.a, "{s}{d}", .{ base, suffix });
        }
        ar.day.name = ar.name[5..];
        ar.day.mtime = ar.now;
        try y.children.append(ar.a, ar.day);
    }

    // Walk retained directories for the path tables and index their file
    // extents once. Keep old directory records verbatim, including extensions.
    pub fn children(ar: *Archive, extent: Extent, joliet: bool) ![]Child {
        const d = ar.old.?;
        if ((try ar.visited.getOrPut(ar.a, @as(u64, extent.lba) * 2 + @intFromBool(joliet))).found_existing) return error.OverlappingDirectory;
        const off = @as(u64, extent.lba) * 2048;
        const end = @as(u64, ar.marker) * 2048;
        if (extent.len < 34 or off + extent.len > end) return error.BadDump;
        var list: std.ArrayList(Child) = .empty;
        var pos: u64 = 0;
        while (pos < extent.len) : (pos += 2048) {
            var page: Sector = undefined;
            const n = @min(2048, extent.len - pos);
            try d.read(off + pos, page[0..n]);
            var rest: Str = page[0..n];
            while (rest.len > 0 and rest[0] != 0) {
                if (rest[0] < 34 or rest[0] > rest.len) return error.BadRecord;
                const r = rest[0..rest[0]];
                rest = rest[r.len..];
                if (r[32] == 0 or 33 + @as(usize, r[32]) > r.len or r[1] != 0 or r[25] & 0x80 != 0) return error.BadRecord;
                if (r[32] == 1 and r[33] <= 1) continue;
                const x = Extent{ .lba = std.mem.readInt(u32, r[2..6], .little), .len = std.mem.readInt(u32, r[10..14], .little) };
                const start = @as(u64, x.lba) * 2048;
                if (start + x.len > end) return error.BadDump;
                if (r[25] & 2 != 0) {
                    try list.append(ar.a, .{ .name = try ar.a.dupe(u8, r[33..][0..r[32]]), .extent = x });
                } else if (!joliet and x.len > 0) {
                    const prior = try ar.seen.getOrPut(ar.a, x.lba);
                    if (prior.found_existing) {
                        if (prior.value_ptr.* != x.len) return error.BadDump;
                    } else {
                        prior.value_ptr.* = x.len;
                        try ar.files.put(ar.a, try key(d, start, x.len), x.lba);
                    }
                }
            }
        }
        return list.items;
    }

    pub fn reuse(ar: *Archive, io: Io, path: Str, len: u32, lba: u32) !?u32 {
        if (len == 0) return null;
        const d = try Disk.open(io, .cwd(), path);
        defer d.close();
        const item = try ar.files.getOrPut(ar.a, try key(d, 0, len));
        if (item.found_existing) return item.value_ptr.*;
        item.value_ptr.* = lba;
        return null;
    }

    pub fn copy(disk: Disk, out: *Io.Writer, start: u32, end: u32) !void {
        var buffer: [64 * 1024]u8 = undefined;
        var pos = @as(u64, start) * 2048;
        const stop = @as(u64, end) * 2048;
        while (pos < stop) {
            const n = @min(buffer.len, stop - pos);
            try disk.read(pos, buffer[0..n]);
            try out.writeAll(buffer[0..n]);
            pos += n;
        }
    }

    pub fn header(ar: *Archive, out: *Io.Writer, joliet: bool, bytes: usize) !void {
        if (ar.old) |disk| try copy(disk, out, ar.first, ar.marker);
        var page: Sector = @splat(0);
        var w = Io.Writer.fixed(&page);
        try w.print(magic ++ "{s} {d} {d} {d} {d}", .{ ar.name, ar.now, ar.next, ar.map_lba, bytes - ar.previous });
        for (ar.roots[0..if (joliet) @as(usize, 2) else 1]) |x| try w.print(" {d} {d}", .{ x.lba, x.len });
        try w.writeByte('\n');
        try out.writeAll(&page);
    }
    pub fn trailer(ar: *Archive, out: *Io.Writer, records: Str) !void {
        try padded(out, records[ar.previous..]);
        try padded(out, magic);
        if (ar.previous != 0) try padded(out, records);
    }
    fn padded(out: *Io.Writer, bytes: Str) !void {
        try out.writeAll(bytes);
        try out.splatByteAll(0, (2048 - bytes.len % 2048) % 2048);
    }
};
