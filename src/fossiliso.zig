// Construct a dual-use Fossil/Plan 9 ISO regular-file image. The ISO
// contains the target partition at 'origin'. Preserve file extents in
// place and keep the ISO directory and path-table area out of the allocator.
const std = @import("std");
const Io = std.Io;
const Alloc = std.mem.Allocator;
const Str = []const u8;
const fs = @import("fossil.zig");
const Disk = @import("diskfs.zig").Disk;
const Entry = @import("ramfs.zig").ImageEntry;

const Range = struct {
    start: u64,
    end: u64,

    fn check(source: Disk, entries: []const Entry, h: fs.Header, origin: u64) !Range {
        const bs = h.block_size;
        if (origin > source.size or origin % bs != 0) return error.BadIsoOffset;
        // mk9660 writes a sector count. Older Plan 9 images store bytes.
        var pvd: [156]u8 = undefined;
        try source.read(16 * 2048, &pvd);
        const raw = std.mem.readInt(u32, pvd[80..84], .little);
        const length = if (raw <= source.size / 2048) @as(u64, raw) * 2048 else raw;
        if (length > source.size or length <= origin or length - origin > h.blockOffset(h.end)) return error.BadIsoSize;
        const data = h.blockOffset(h.data);
        var start = length;
        // Path tables can precede the files. Protect them if they fall
        // within the partition, even when all directories precede it.
        const table_len = std.mem.readInt(u32, pvd[132..136], .little);
        for (0..4) |i| {
            const bytes = pvd[140 + 4 * i ..][0..4];
            const block = if (i < 2) std.mem.readInt(u32, bytes, .little) else std.mem.readInt(u32, bytes, .big);
            if (block == 0 or table_len == 0) continue;
            const off = @as(u64, block) * 2048;
            const stop = off + table_len;
            if (stop > length) return error.BadIsoExtent;
            if (stop <= origin or stop - origin <= fs.config_offset) continue;
            if (off < origin or off - origin < data + 5 * @as(u64, bs)) return error.IsoOverlapsFossil;
            start = @min(start, off);
        }
        for (entries) |entry| {
            if (entry.stat.length == 0) continue;
            const stop = try std.math.add(u64, entry.offset, entry.stat.length);
            if (stop > length) return error.BadIsoExtent;
            if (entry.stat.mode & 0x80000000 != 0 and (stop <= origin or stop - origin <= fs.config_offset)) continue;
            if (entry.offset < origin or entry.offset - origin < data + 5 * @as(u64, bs)) return error.IsoOverlapsFossil;
            if (entry.stat.mode & 0x80000000 == 0 and entry.offset % bs != 0) return error.BadIsoAlignment;
            start = @min(start, entry.offset);
        }
        if (start == length) return error.EmptyIso;
        return .{ .start = start - origin, .end = length - origin };
    }

    fn copy(r: Range, target: Disk, source: Disk, origin: u64, file: Io.File) !void {
        var data: [32768]u8 = undefined;
        var other: [32768]u8 = undefined;
        var pos: u64 = 0;
        while (pos < target.size) {
            const n = @min(data.len, target.size - pos);
            try target.read(pos, data[0..n]);
            const lo = @max(pos, r.start);
            const hi = @min(pos + n, r.end);
            if (lo < hi) {
                const size: usize = @intCast(hi - lo);
                try source.read(origin + lo, other[0..size]);
                if (!std.mem.eql(u8, data[@intCast(lo - pos)..][0..size], other[0..size])) return error.IsoMismatch;
            }
            try file.writePositionalAll(target.io, data[0..n], pos);
            pos += n;
        }
    }
};

pub fn format(io: Io, a: Alloc, path: Str, iso: Str, origin: u64, bs: u16, name: Str, force: bool, zone: ?Str) !void {
    const target = try @import("ventimove.zig").locked(io, path, true);
    defer target.close();
    const h = try fs.Header.layout(target.size, bs);
    const source = if (std.mem.eql(u8, path, iso)) target else try Disk.open(io, .cwd(), iso);
    defer if (!std.mem.eql(u8, path, iso)) source.close();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const entries = try @import("isosrv.zig").plan9Entries(arena.allocator(), source);
    const range = try Range.check(source, entries, h, origin);
    const perms = (try target.source.file.stat(io)).permissions;
    // File.Atomic can be write-only. The formatter also reads its staged
    // image to check labels, reopen the root, and create a snapshot.
    const cwd = Io.Dir.cwd();
    var nonce: [12]u8 = undefined;
    io.random(&nonce);
    const suffix = try std.fmt.allocPrint(arena.allocator(), ".flfmt-{x}", .{&nonce});
    const stage = try Io.Dir.path.join(arena.allocator(), &.{ Io.Dir.path.dirname(path) orelse ".", suffix });
    const file = try cwd.createFile(io, stage, .{ .exclusive = true, .read = true, .permissions = perms });
    errdefer cwd.deleteFile(io, stage) catch {};
    {
        defer file.close(io);
        try range.copy(target, source, origin, file);
        try fs.format(io, a, file, bs, name, force);
        const label = (fs.Label{ .kind = 0, .tag = fs.Label.iso_tag }).pack();
        const first = range.start / bs - h.data;
        const end = (range.end + bs - 1) / bs - h.data;
        for (@as(usize, @intCast(first))..@as(usize, @intCast(end))) |i|
            try file.writePositionalAll(io, &label, try h.labelOffset(@intCast(i)));
        const disk = Disk{ .io = io, .source = .{ .file = file }, .size = target.size };
        var editor = try @import("fossilwrite.zig").Editor.open(a, try fs.Image.open(disk));
        defer editor.deinit();
        try editor.importIso(entries, origin + h.blockOffset(h.data), zone);
        try file.sync(io);
    }
    try cwd.rename(stage, cwd, path, io);
}
