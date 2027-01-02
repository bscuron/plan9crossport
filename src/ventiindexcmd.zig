const std = @import("std");
const fprint = @import("format.zig").fprint;
const vp = @import("ventipart.zig");
const Io = std.Io;
const Alloc = std.mem.Allocator;
const Str = []const u8;
const Args = []const [:0]const u8;
const mem = std.mem;
const ix = @import("ventiindex.zig");
const vt = @import("venti.zig");
const va = @import("ventiarena.zig");
const Disk = @import("diskfs.zig").Disk;
const Cache = @import("diskfs.zig").Cache;
const locked = vp.locked;
const value = @import("services.zig").value;

fn eq(a: Str, b: Str) bool {
    return mem.eql(u8, a, b);
}

pub fn formatPartition(io: Io, a: Alloc, tz: ?Str, cmd: Command, program: Str, argv: Args) !u8 {
    const result = switch (cmd) {
        .@"venti/fmtarenas" => va.fmtArenas(io, a, tz, program, argv),
        .@"venti/fmtisect" => fmtSection(io, a, tz, program, argv),
        .@"venti/fmtbloom" => fmtBloom(io, a, program, argv),
        .@"venti/fmtindex" => fmtIndex(io, a, tz, program, argv),
        else => unreachable,
    };
    return result catch |err| switch (err) {
        error.Usage => {
            const usage: Str = switch (cmd) {
                .@"venti/fmtarenas" => "fmtarenas [-4Z] [-a arenasize] [-b blocksize] name file",
                .@"venti/fmtisect" => "fmtisect [-1Z] [-b blocksize] name file",
                .@"venti/fmtbloom" => "fmtbloom [-n nblocks | -N nhash] [-s size] file",
                .@"venti/fmtindex" => "fmtindex [-a] venti.conf",
                else => unreachable,
            };
            std.debug.print("usage: {s}\n", .{usage});
            return 0;
        },
        error.BlockTooLarge => {
            std.debug.print("block size too large, max 65536\n", .{});
            return 1;
        },
        else => return err,
    };
}

fn fmtSection(io: Io, a: Alloc, tz: ?Str, program: Str, argv: Args) !u8 {
    var args = argv;
    var bs: u32 = 8192;
    var version: u32 = 2;
    var skip = false;
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        const arg = args[0];
        args = args[1..];
        if (eq(arg, "--")) break;
        for (arg[1..], 2..) |f, end| switch (f) {
            '1' => version = 1,
            'Z' => skip = true,
            'b' => {
                bs = try va.formatBlock(va.units(try value(arg[end..], &args)) catch return error.Usage);
                break;
            },
            else => return error.Usage,
        };
    }
    if (args.len != 2) return error.Usage;
    const disk = locked(io, args[1], true) catch |err| return vp.report(io, program, "can't open partition", args[1], err);
    defer disk.close();
    if (!std.math.isPowerOfTwo(bs)) return va.invalidBlock(io, tz, program, true, bs);
    const header = try ix.Section.init(io, version, bs, disk.size, args[0]);
    const file = disk.source.file;
    if (version == 1 and !skip) {
        std.debug.print("clearing {s}\n", .{args[1]});
        try ix.clear(a, disk, va.blank, mem.alignBackward(u64, disk.size, bs));
    }
    try vp.write(disk, &header.pack(), va.blank);
    try file.sync(io);
    _ = fprint(io, .stderr(), "fmtisect %s: %,d buckets of %,d entries, %,d bytes for index map\n", &.{
        .{ .str = args[1] }, .{ .uint = header.blocks }, .{ .uint = header.capacity() }, .{ .uint = ix.table_size },
    }) catch {};
    return 0;
}

fn fmtBloom(io: Io, a: Alloc, program: Str, argv: Args) !u8 {
    var args = argv;
    var blocks: u64 = 0;
    var size: u64 = 0;
    var hashes: u32 = 0;
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        const arg = args[0];
        args = args[1..];
        if (eq(arg, "--")) break;
        if ((arg[1] == 'n' or arg[1] == 'N') and (blocks != 0 or hashes != 0)) return error.Usage;
        const v = va.units(try value(arg[2..], &args)) catch {
            if (arg[1] == 'N') std.debug.print("maximum possible is -N 32", .{});
            return error.Usage;
        };
        switch (arg[1]) {
            'n' => blocks = v,
            'N' => {
                if (v > 32) {
                    std.debug.print("maximum possible is -N 32", .{});
                    return error.Usage;
                }
                hashes = @intCast(v);
            },
            's' => size = v,
            else => return error.Usage,
        }
    }
    if (args.len != 1) return error.Usage;
    const d = locked(io, args[0], true) catch |err| return vp.report(io, program, "can't open partition", args[0], err);
    defer d.close();
    if (size == 0) size = d.size;
    if (size < 1024 * 1024) {
        std.debug.print("{s}: bloom filter too small\n", .{program});
        return 1;
    }
    const bloom = try ix.Bloom.init(size, blocks, hashes);
    if (size > ix.Bloom.max_size) {
        _ = fprint(io, .stderr(), "warning: not using entire %,lld bytes; using only %,lld bytes\n", &.{
            .{ .uint = size }, .{ .uint = ix.Bloom.max_size },
        }) catch {};
        size = ix.Bloom.max_size;
    }
    if (!std.math.isPowerOfTwo(size)) {
        size = std.math.floorPowerOfTwo(u64, size);
        std.debug.print("warning: size not a power of 2; only using {d}MB\n", .{size / (1024 * 1024)});
    }
    if (bloom.size < size) std.debug.print("warning: using only {d}MB - not enough blocks to warrant more\n", .{bloom.size / (1024 * 1024)});
    if (bloom.size > d.size) return error.FileTooSmall;
    const file = d.source.file;
    try ix.clear(a, d, 0, bloom.size);
    try vp.write(d, &bloom.pack(), 0);
    try file.sync(io);
    _ = fprint(io, .stderr(), "fmtbloom: using %lldMB, %d hashes/score, best up to %,lld blocks\n", &.{
        .{ .uint = bloom.size / (1024 * 1024) }, .{ .uint = bloom.hashes }, .{ .uint = @as(u64, bloom.size) * 8 / (bloom.hashes * 10 / 7) },
    }) catch {};
    return 0;
}

const Section = struct { disk: Disk, h: ix.Section };
const Range = struct { arena: va.Arena, live: ?*const va.Arena = null, name: ix.Name, start: u64, stop: u64 };

const Index = struct {
    io: Io,
    a: Alloc,
    name: ix.Name = @splat(0),
    sections: std.ArrayList(Section) = .empty,
    arenas: std.ArrayList(Range) = .empty,
    end: u64 = ix.base,
    buckets: u32 = 0,
    readonly: bool = false,
    installed: bool = false,
    parts: std.ArrayList(Disk) = .empty,
    bloom: ?Str = null,
    bloom_disk: ?Disk = null,

    fn deinit(idx: *Index) void {
        if (idx.bloom_disk) |d| d.close();
        if (idx.bloom) |path| idx.a.free(path);
        for (idx.parts.items) |d| d.close();
        idx.parts.deinit(idx.a);
        for (idx.sections.items) |s| s.disk.close();
        idx.sections.deinit(idx.a);
        idx.arenas.deinit(idx.a);
    }
    fn section(idx: *Index, path: Str) !void {
        const d = try locked(idx.io, path, !idx.readonly);
        errdefer d.close();
        var raw: [512]u8 = undefined;
        try d.read(va.blank, &raw);
        const h = try ix.Section.unpack(&raw, d.size);
        if (h.block_base - h.table() != ix.table_size) return error.BadTableSize;
        for (idx.sections.items) |s| {
            if (eq(mem.sliceTo(&h.section, 0), mem.sliceTo(&s.h.section, 0))) return error.DuplicateSection;
            if (h.block_size != s.h.block_size) return error.BadBlockSize;
        }
        try idx.sections.append(idx.a, .{ .disk = d, .h = h });
    }
    fn partition(idx: *Index, path: Str) !void {
        const d = try locked(idx.io, path, false);
        idx.parts.append(idx.a, d) catch |err| {
            d.close();
            return err;
        };
        const part = try va.Partition.open(idx.a, d);
        defer part.deinit(idx.a);
        for (part.arenas) |*ar| try idx.attach(ar, false);
    }
    fn attach(idx: *Index, ar: *const va.Arena, live: bool) !void {
        const stop = try std.math.add(u64, idx.end, ar.head.size - 2 * ar.head.blocksize);
        try idx.arenas.append(idx.a, .{ .arena = ar.*, .live = if (live) ar else null, .name = ar.head.name, .start = idx.end, .stop = stop });
        idx.end = stop;
    }
    fn configure(idx: *Index, path: Str) !void {
        const bytes = try @import("partconf.zig").ventiConfig(idx.io, idx.a, path);
        defer idx.a.free(bytes);
        var entries = Config{ .remaining = bytes };
        try idx.parseConfig(&entries, false);
    }
    fn parseConfig(idx: *Index, entries: *Config, live: bool) !void {
        while (try entries.next()) |entry| switch (entry.key) {
            .bloom => idx.bloom = try idx.a.dupe(u8, entry.arg),
            .index => idx.name = try ix.name(entry.arg),
            .isect => try idx.section(entry.arg),
            .arenas => if (!live) try idx.partition(entry.arg),
            else => {},
        };
        if (idx.name[0] == 0 or idx.sections.items.len == 0 or idx.arenas.items.len == 0) return error.IncompleteConfig;
    }
    fn assign(idx: *Index) !void {
        const sections = idx.sections.items;
        var n: u64 = 0;
        for (sections) |s| n += s.h.blocks;
        const space: u64 = 1 << 32;
        const div = @max(100, (space + n - 1) / n);
        idx.buckets = @intCast((space - 1) / div + 1);
        const excess = (@min(n, (space - 1) / 99) - idx.buckets) / sections.len;
        var start: u32 = 0;
        for (sections, 0..) |*s, i| {
            const h = &s.h;
            if (idx.installed and (h.index[0] == 0 or h.stop == 0)) return error.UnconfiguredSection;
            if (h.index[0] != 0 and !eq(mem.sliceTo(&h.index, 0), mem.sliceTo(&idx.name, 0))) return error.IndexMismatch;
            if (excess >= h.blocks) return error.SectionTooSmall;
            const stop = if (i + 1 == sections.len) idx.buckets else try std.math.add(u32, start, h.blocks - @as(u32, @intCast(excess)));
            if (stop <= start or stop - start > h.blocks) return error.BadRange;
            if ((h.start != 0 or h.stop != 0) and (h.start != start or h.stop != stop)) return error.IndexMismatch;
            h.index = idx.name;
            h.start = start;
            h.stop = stop;
            start = stop;
        }
    }

    fn install(idx: *Index, extend: bool) !void {
        const sections = idx.sections.items;
        const buf = try idx.a.alloc(u8, ix.table_size);
        defer idx.a.free(buf);
        @memset(buf, 0);
        var out = Io.Writer.fixed(buf);
        try out.print("venti index configuration\n1\n{s}\n{d}\n{d}\n", .{ mem.sliceTo(&idx.name, 0), sections[0].h.block_size, sections.len });
        for (sections) |s| try out.print("{s}\t{d}\t{d}\n", .{ mem.sliceTo(&s.h.section, 0), s.h.start, s.h.stop });
        const prefix = out.end;
        try out.print("{d}\n", .{idx.arenas.items.len});
        const ranges = out.end;
        for (idx.arenas.items) |ar| try out.print("{s}\t{d}\t{d}\n", .{ mem.sliceTo(&ar.name, 0), ar.start, ar.stop });
        if (idx.installed) {
            const tmp = try idx.a.alloc(u8, ix.table_size);
            defer idx.a.free(tmp);
            for (sections) |s| {
                try s.disk.read(s.h.table(), tmp);
                if (!eq(mem.sliceTo(tmp, 0), buf[0..out.end])) return error.IndexMismatch;
            }
            return;
        }
        if (extend) {
            // An extension preserves all existing section and arena ranges.
            const tmp = try idx.a.alloc(u8, ix.table_size);
            defer idx.a.free(tmp);
            for (sections) |s| {
                try s.disk.read(s.h.table(), tmp);
                const old = mem.sliceTo(tmp, 0);
                if (!mem.startsWith(u8, old, buf[0..prefix])) return error.IndexMismatch;
                const pair = mem.cutScalar(u8, old[prefix..], '\n') orelse return error.BadTable;
                const n = try std.fmt.parseInt(usize, pair[0], 10);
                if (n > idx.arenas.items.len or mem.countScalar(u8, pair[1], '\n') != n or !mem.startsWith(u8, buf[ranges..out.end], pair[1])) return error.ArenaMismatch;
            }
        }
        for (sections) |s| {
            try vp.write(s.disk, buf, s.h.table());
            try s.disk.source.file.sync(idx.io);
        }
        for (sections) |s| {
            try vp.write(s.disk, &s.h.pack(), va.blank);
            try s.disk.source.file.sync(idx.io);
        }
    }
};

fn fmtIndex(io: Io, a: Alloc, tz: ?Str, program: Str, argv: Args) !u8 {
    var args = argv;
    var extend = false;
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        const arg = args[0];
        args = args[1..];
        if (eq(arg, "--")) break;
        for (arg[1..]) |f| {
            if (f != 'a') return error.Usage;
            extend = true;
        }
    }
    if (args.len != 1) return error.Usage;
    var idx = Index{ .io = io, .a = a };
    defer idx.deinit();
    const bytes = @import("partconf.zig").ventiConfig(io, a, args[0]) catch |err| return vp.report(io, program, "can't initialize config", args[0], err);
    defer a.free(bytes);
    var entries = Config{ .remaining = bytes };
    idx.parseConfig(&entries, false) catch |err| {
        if (entries.problem) |problem| {
            var message = Io.Writer.Allocating.init(a);
            defer message.deinit();
            try problem.describe(&message.writer, args[0]);
            const action = try std.fmt.allocPrint(a, "can't initialize config {s}", .{args[0]});
            defer a.free(action);
            return va.logFailure(io, tz, 4, program, action, message.written());
        }
        if (err == error.IncompleteConfig and idx.name[0] == 0) {
            std.debug.print("{s}: no index specified in {s}\n", .{ program, args[0] });
            return 1;
        }
        return err;
    };
    try idx.assign();
    try idx.install(extend);
    _ = fprint(io, .stderr(), "fmtindex: %,d arenas, %,d index buckets, %,lld bytes storage\n", &.{
        .{ .uint = idx.arenas.items.len }, .{ .uint = idx.buckets }, .{ .uint = idx.end - ix.base },
    }) catch {};
    return 0;
}

const Record = [ix.Entry.size]u8;

fn less(_: void, l: Record, r: Record) bool {
    const order = mem.order(u8, l[0..20], r[0..20]);
    if (order != .eq) return order == .lt;
    if (l[36] != r[36]) return l[36] < r[36];
    return mem.order(u8, l[26..34], r[26..34]) == .gt;
}

fn packRecord(range: *const Range, rec: va.Directory.Record) !Record {
    const ar = &range.arena;
    if (rec.kind == 255) return error.BadClumpType;
    const c = try va.Clump.at(ar, rec.offset) orelse return error.TruncatedArena;
    if (c.kind != rec.kind or c.stored != rec.stored or c.length != rec.length or !eq(&rec.score, &c.score)) return error.BadDirectory;
    const entry = ix.Entry{
        .score = rec.score,
        .kind = rec.kind,
        .length = rec.length,
        .address = range.start + rec.offset,
        .blocks = @intCast((@as(u32, rec.stored) + va.Clump.size + 511) / 512),
    };
    return entry.pack();
}

// Preflight a segmented build by counting every bucket before writing
// anything. Subsequent passes only fetch clumps for their bucket range.
fn scan(idx: *Index, div: u64, lo: u32, hi: u32, records: []Record, counts: ?[]u16) !void {
    var n: usize = 0;
    for (idx.arenas.items) |*range| {
        const ar = &range.arena;
        const data = try idx.a.alloc(u8, ar.head.blocksize);
        defer idx.a.free(data);
        var dir = va.Directory{ .arena = ar, .buffer = data };
        while (try dir.next()) |rec| {
            const id: u32 = @intCast(mem.readInt(u32, rec.score[0..4], .big) / div);
            if (id < lo or id >= hi) continue;
            const record = try packRecord(range, rec);
            if (counts) |sizes| {
                if (sizes[id] == idx.sections.items[0].h.capacity()) return error.BucketFull;
                sizes[id] += 1;
            } else {
                if (n == records.len) return error.ChangedArena;
                records[n] = record;
                n += 1;
            }
        }
        if (dir.offset != ar.tail.current.used) return error.BadArenaStats;
    }
    if (counts == null) {
        if (records.len != n) return error.ChangedArena;
        mem.sort(Record, records, {}, less);
    }
}

fn number(record: *const Record, div: u64) u32 {
    return @intCast(mem.readInt(u32, record[0..4], .big) / div);
}

// Recreate the legacy Venti Bloom bit layout from stored block scores.
// Plan 9's implementation uses native-endian 32-bit words.
const endian = @import("builtin").cpu.arch.endian();
fn positions(filter: ix.Bloom, score: vt.Score) [32]u32 {
    const mask: u32 = @intCast(@as(u64, filter.size) * 8 - 1);
    var bits: [32]u32 = @splat(0);
    var start = mem.readInt(u32, score[4..8], endian) ^ mem.readInt(u32, score[12..16], endian);
    const stride = mem.readInt(u32, score[8..12], endian) ^ mem.readInt(u32, score[16..20], endian);
    for (bits[0..filter.hashes]) |*bit| {
        bit.* = @max(start, 128) & mask;
        start +%= stride;
    }
    return bits;
}
fn setBit(word: *[4]u8, bit: u32) void {
    mem.writeInt(u32, word, mem.readInt(u32, word, endian) | (@as(u32, 1) << @intCast(bit & 31)), endian);
}
fn populate(filter: ix.Bloom, data: []u8, records: []const Record) void {
    for (records) |*record| {
        const bits = positions(filter, record[0..20].*);
        for (bits[0..filter.hashes]) |bit| setBit(data[(bit >> 5) * 4 ..][0..4], bit);
    }
    @memcpy(data[0..16], &filter.pack());
}

fn selected(h: ix.Section, names: []const Str) bool {
    for (names) |s| if (eq(s, mem.sliceTo(&h.section, 0))) return true;
    return names.len == 0;
}

fn process(idx: *Index, names: []const Str, want_bloom: bool, limit: ?u64) !void {
    const sections = idx.sections.items;
    const bs = sections[0].h.block_size;
    for (names) |name| {
        for (sections) |s| {
            if (eq(name, mem.sliceTo(&s.h.section, 0))) break;
        } else return error.UnknownSection;
    }
    var total: u64 = 0;
    for (idx.arenas.items) |range| total += range.arena.tail.current.clumps;
    const max_records = if (limit) |bytes| @min(total, bytes / ix.Entry.size) else total;
    const capacity = std.math.cast(usize, max_records) orelse return error.BadSize;
    const records = try idx.a.alloc(Record, capacity);
    defer idx.a.free(records);
    const div = ((@as(u64, 1) << 32) + idx.buckets - 1) / idx.buckets;
    const counts = try idx.a.alloc(u16, if (max_records < total) idx.buckets else 0);
    defer idx.a.free(counts);
    if (counts.len > 0) {
        @memset(counts, 0);
        try scan(idx, div, 0, idx.buckets, &.{}, counts);
        for (counts) |n| if (n > capacity) return error.IndexMemoryTooSmall;
    }
    const bloom = if (want_bloom) idx.bloom_disk orelse try locked(idx.io, idx.bloom orelse return error.MissingBloom, !idx.readonly) else null;
    defer if (idx.bloom_disk == null) {
        if (bloom) |d| d.close();
    };
    var bits: []u8 = &.{};
    defer idx.a.free(bits);
    var filter: ?ix.Bloom = null;
    if (bloom) |d| {
        var header: [16]u8 = undefined;
        try d.read(0, &header);
        filter = try ix.Bloom.unpack(&header);
        if (filter.?.size > d.size) return error.BadBloom;
        bits = try idx.a.alloc(u8, filter.?.size);
        @memset(bits, 0);
    }
    const buf = try idx.a.alloc(u8, bs);
    defer idx.a.free(buf);
    var lo: u32 = 0;
    while (lo < idx.buckets) {
        var hi = idx.buckets;
        var n = capacity;
        if (counts.len > 0) {
            hi = lo;
            n = 0;
            while (hi < idx.buckets and counts[hi] <= capacity - n) : (hi += 1) n += counts[hi];
        }
        const batch = records[0..n];
        try scan(idx, div, lo, hi, batch, null);
        if (filter) |f| populate(f, bits, batch);
        try applyBatch(idx, names, div, lo, hi, batch, buf);
        lo = hi;
    }
    if (!idx.readonly) for (sections) |s| {
        if (selected(s.h, names)) try s.disk.source.file.sync(idx.io);
    };
    if (bloom) |d| {
        if (idx.readonly) {
            var p: usize = 0;
            while (p < bits.len) {
                const n = @min(bits.len - p, bs);
                try d.read(p, buf[0..n]);
                if (!eq(buf[0..n], bits[p..][0..n])) return error.BloomMismatch;
                p += n;
            }
        } else {
            try vp.write(d, bits, 0);
            try d.source.file.sync(idx.io);
        }
    }
}

fn applyBatch(idx: *Index, names: []const Str, div: u64, lo: u32, hi: u32, records: []const Record, buf: []u8) !void {
    // The single-pass path doesn't have a separate count scan.
    var start: usize = 0;
    while (start < records.len) {
        const bucket = number(&records[start], div);
        var end = start + 1;
        while (end < records.len and number(&records[end], div) == bucket) end += 1;
        if (end - start > idx.sections.items[0].h.capacity()) return error.BucketFull;
        start = end;
    }
    var pos: usize = 0;
    for (idx.sections.items) |s| {
        const h = s.h;
        const chosen = selected(h, names);
        var bucket = @max(lo, h.start);
        while (bucket < @min(hi, h.stop)) : (bucket += 1) {
            const first = pos;
            while (pos < records.len and number(&records[pos], div) == bucket) pos += 1;
            if (!chosen) continue;
            const wanted = mem.sliceAsBytes(records[first..pos]);
            const off = try h.bucket(bucket);
            try s.disk.read(off, buf);
            const existing = ix.Bucket.open(buf, h.bucket_magic) catch null;
            if (existing) |b| if (b.count == pos - first and eq(buf[6..][0..wanted.len], wanted)) continue;
            if (idx.readonly) return error.IndexMismatch;
            @memset(buf, 0);
            mem.writeInt(u16, buf[0..2], @intCast(pos - first), .big);
            mem.writeInt(u32, buf[2..6], h.bucket_magic, .big);
            @memcpy(buf[6..][0..wanted.len], wanted);
            try vp.write(s.disk, buf, off);
        }
    }
}

const Config = @import("partconf.zig").Config;
const Command = @import("command.zig").Command;

fn inspectUsage(cmd: Command) u8 {
    const message = switch (cmd) {
        .@"venti/printmap" => "printmap [-B blockcachesize] config",
        .@"venti/printarenas" => "printarenas [-B blockcachesize] config [arenaname...]",
        .@"venti/printindex" => "printindex [-B blockcachesize] config [isectname...]",
        else => unreachable,
    };
    std.debug.print("usage: {s}\n", .{message});
    return @intFromBool(cmd == .@"venti/printmap");
}

fn printMap(idx: *const Index, out: *Io.Writer) !void {
    const div = ((@as(u64, 1) << 32) + idx.buckets - 1) / idx.buckets;
    try out.print("index={s} version=1 blocksize={d} tabsize={d}\n\tbuckets={d} div={d}\n", .{
        mem.sliceTo(&idx.name, 0), idx.sections.items[0].h.block_size, ix.table_size, idx.buckets, div,
    });
    for (idx.sections.items) |*s| try out.print("\tsect={s} for buckets [{d},{d})\n", .{ mem.sliceTo(&s.h.section, 0), s.h.start, s.h.stop });
    for (idx.arenas.items) |*ar| try out.print("\tarena={s} at [{d},{d})\n", .{ mem.sliceTo(&ar.name, 0), ar.start, ar.stop });
}

fn printEntry(out: *Io.Writer, addr: u64, score: vt.Score, kind: u8, length: u16) !void {
    try out.print("{d:>22} {x} {d:>3} {d:>5}\n", .{ addr, &score, kind, length });
}

fn requested(names: Args, label: Str) bool {
    for (names) |name| if (eq(name, label)) return true;
    return names.len == 0;
}

// Like the separate C inspection tools, read the directory and the index
// independently so that a missing index entry doesn't hide an arena record.
pub fn inspect(io: Io, a: Alloc, cmd: Command, argv: Args, out: *Io.Writer) !u8 {
    var args = argv;
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        const opt = args[0];
        args = args[1..];
        if (eq(opt, "--")) break;
        if (opt[1] != 'B') return inspectUsage(cmd);
        // A single block suffices for either sequential scan.
        _ = value(opt[2..], &args) catch return inspectUsage(cmd);
    }
    if (args.len == 0 or (cmd == .@"venti/printmap" and args.len != 1)) return inspectUsage(cmd);
    var idx = Index{ .io = io, .a = a, .readonly = true, .installed = true };
    defer idx.deinit();
    try idx.configure(args[0]);
    try idx.assign();
    try idx.install(false);
    const names = args[1..];
    switch (cmd) {
        .@"venti/printmap" => try printMap(&idx, out),
        .@"venti/printarenas" => for (idx.arenas.items) |*ar| {
            if (!requested(names, mem.sliceTo(&ar.name, 0))) continue;
            const buf = try a.alloc(u8, ar.arena.head.blocksize);
            defer a.free(buf);
            var dir = va.Directory{ .arena = &ar.arena, .buffer = buf };
            while (try dir.next()) |rec| try printEntry(out, ar.start + rec.offset, rec.score, rec.kind, rec.length);
        },
        .@"venti/printindex" => for (idx.sections.items) |*s| {
            const h = &s.h;
            if (!requested(names, mem.sliceTo(&h.section, 0))) continue;
            const buf = try a.alloc(u8, h.block_size);
            defer a.free(buf);
            for (0..h.blocks) |block| {
                try s.disk.read(h.block_base + @as(u64, block) * h.block_size, buf);
                const bucket = try ix.Bucket.open(buf, h.bucket_magic);
                for (0..bucket.count) |i| {
                    const entry = try bucket.get(i);
                    try printEntry(out, entry.address, entry.score, entry.kind, entry.length);
                }
            }
        },
        else => unreachable,
    }
    return 0;
}

pub fn maintain(io: Io, a: Alloc, cmd: @import("command.zig").Command, argv: Args) !u8 {
    var args = argv;
    const check = cmd == .@"venti/checkindex";
    const build = cmd == .@"venti/buildindex";
    var names: std.ArrayList(Str) = .empty;
    defer names.deinit(a);
    var bloom = false;
    var verbose = check;
    var fix = false;
    var skip_empty = false;
    var block_bytes: u64 = 0;
    var limit: ?u64 = null;
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        const arg = args[0];
        args = args[1..];
        if (eq(arg, "--")) break;
        for (arg[1..], 2..) |flag, end| switch (flag) {
            'v' => verbose = true,
            'Z' => if (check) {
                skip_empty = true;
            } else return error.Usage,
            'f' => if (check) {
                fix = true;
            } else return error.Usage,
            'M', 'I' => {
                if (check or (flag == 'M') != build) return error.Usage;
                limit = try va.units(try value(arg[end..], &args));
                break;
            },
            'B' => {
                if (build) return error.Usage;
                block_bytes = try va.units(try value(arg[end..], &args));
                break;
            },
            'b' => if (build) {
                bloom = true;
            } else return error.Usage,
            'i' => {
                if (!build) return error.Usage;
                try names.append(a, try value(arg[end..], &args));
                break;
            },
            else => return error.Usage,
        };
    }
    if (args.len != 1 and !(check and args.len == 2)) return error.Usage;
    var state = Online{ .idx = .{ .io = io, .a = a, .readonly = check, .installed = true } };
    defer state.deinit();
    const idx = &state.idx;
    try idx.configure(args[0]);
    try idx.assign();
    try idx.install(false);
    if (check) {
        // Only the Bloom filter can be changed by checkindex -f.
        try state.openBuffers(fix);
        try state.verifyPaged(block_bytes, fix, skip_empty);
    } else {
        const share = block_bytes / idx.arenas.items.len;
        const caches = try a.alloc(Cache, if (share == 0) 0 else idx.arenas.items.len);
        defer a.free(caches);
        var used: usize = 0;
        defer for (caches[0..used]) |*cache| cache.deinit();
        for (idx.arenas.items) |*range| {
            const arena = &range.arena;
            const bs = arena.head.blocksize;
            const count = std.math.cast(usize, share / bs) orelse return error.BadSize;
            if (count == 0) continue;
            caches[used] = try Cache.init(a, arena.disk, bs, count);
            arena.disk = caches[used].disk();
            used += 1;
        }
        try process(idx, names.items, bloom or (idx.bloom != null and names.items.len == 0), limit);
    }
    if (verbose) std.debug.print("{s}: index is correct\n", .{if (check) "checkindex" else if (build) "buildindex" else "syncindex"});
    return 0;
}

/// Store serializes prepare, arena append and commit under a single lock.
/// Keep section and filter files locked for its lifetime. Read-only
/// servers can share those locks with other readers.
pub const Online = struct {
    idx: Index,
    filter: ?ix.Bloom = null,
    buf: []u8 = &.{},
    target: ?Section = null,
    off: u64 = 0,
    cache: []?ix.Entry = &.{},

    pub fn open(io: Io, a: Alloc, config: Str, volumes: anytype, readonly: bool, index_bytes: ?u64) !Online {
        var o = Online{ .idx = .{ .io = io, .a = a, .installed = true, .readonly = readonly } };
        errdefer o.deinit();
        for (volumes) |vol| for (vol.part.arenas) |*ar| try o.idx.attach(ar, true);
        var entries = Config{ .remaining = config };
        try o.idx.parseConfig(&entries, true);
        try o.idx.assign();
        try o.idx.install(false);
        try o.openBuffers(!readonly);
        // Require an offline syncindex if the previous write was interrupted.
        if (index_bytes) |bytes| {
            try o.verifyPaged(0, false, false);
            const capacity = std.math.cast(usize, bytes / @sizeOf(?ix.Entry)) orelse return error.BadSize;
            o.cache = try a.alloc(?ix.Entry, capacity);
            @memset(o.cache, null);
        } else {
            o.idx.readonly = true;
            try process(&o.idx, &.{}, o.filter != null, null);
            o.idx.readonly = readonly;
        }
        return o;
    }
    fn openBuffers(o: *Online, write_bloom: bool) !void {
        if (o.idx.bloom) |path| {
            const d = try locked(o.idx.io, path, write_bloom);
            o.idx.bloom_disk = d;
            var header: [16]u8 = undefined;
            try d.read(0, &header);
            o.filter = try ix.Bloom.unpack(&header);
        }
        o.buf = try o.idx.a.alloc(u8, o.idx.sections.items[0].h.block_size);
    }
    pub fn deinit(o: *Online) void {
        o.idx.a.free(o.cache);
        o.idx.a.free(o.buf);
        o.idx.deinit();
    }
    fn bucketId(o: *Online, score: vt.Score) u32 {
        const div = ((@as(u64, 1) << 32) + o.idx.buckets - 1) / o.idx.buckets;
        return @intCast(mem.readInt(u32, score[0..4], .big) / div);
    }
    fn loadBucket(o: *Online, score: vt.Score, caches: []Cache) !ix.Bucket {
        const id = o.bucketId(score);
        for (o.idx.sections.items, 0..) |s, i| {
            if (id < s.h.start or id >= s.h.stop) continue;
            const off = try s.h.bucket(id);
            const disk = if (caches.len > 0) caches[i].disk() else s.disk;
            try disk.read(off, o.buf);
            o.target = s;
            o.off = off;
            return ix.Bucket.open(o.buf, s.h.bucket_magic);
        }
        return error.BadRange;
    }

    // Each directory record has a distinct physical address. Requiring
    // every packed record to be present, then checking the total number
    // of bucket entries, also catches extras without a full in-memory sort.
    fn verifyPaged(o: *Online, block_bytes: u64, fix: bool, skip_empty: bool) !void {
        defer o.target = null;
        // Random lookups benefit from caching. Bypass this cache for
        // subsequent sequential passes through entire sections.
        const sections = o.idx.sections.items;
        const capacity = std.math.cast(usize, block_bytes / sections.len / o.buf.len) orelse return error.BadSize;
        const caches = try o.idx.a.alloc(Cache, if (capacity > 0) sections.len else 0);
        defer o.idx.a.free(caches);
        var initialized: usize = 0;
        defer for (caches[0..initialized]) |*cache| cache.deinit();
        for (caches, 0..) |*cache, i| {
            cache.* = try Cache.init(o.idx.a, sections[i].disk, o.buf.len, capacity);
            initialized += 1;
        }
        // -Z ignores buckets with no corresponding clumps. Track one
        // bit per bucket to exclude their entries from the Bloom filter.
        var used = try std.bit_set.Dynamic.initEmpty(o.idx.a, if (skip_empty) o.idx.buckets else 0);
        defer used.deinit(o.idx.a);
        var expected: u64 = 0;
        for (o.idx.arenas.items) |*range| {
            const arena = &range.arena;
            const data = try o.idx.a.alloc(u8, arena.head.blocksize);
            defer o.idx.a.free(data);
            var dir = va.Directory{ .arena = arena, .buffer = data };
            while (try dir.next()) |rec| {
                const record = try packRecord(range, rec);
                const b = try o.loadBucket(rec.score, caches);
                var low: usize = 0;
                var high: usize = b.count;
                while (low < high) {
                    const mid = low + (high - low) / 2;
                    const found = b.bytes[6 + mid * ix.Entry.size ..][0..ix.Entry.size];
                    if (eq(found, &record)) break;
                    if (less({}, found.*, record)) low = mid + 1 else high = mid;
                } else return error.IndexMismatch;
                if (skip_empty) used.set(o.bucketId(rec.score));
                expected += 1;
            }
            if (dir.offset != arena.tail.current.used) return error.BadArenaStats;
        }

        // Rebuild and compare large Bloom files one window at a time.
        // The additional passes are sequential reads of the index alone.
        const size = if (o.filter) |f| f.size else 0;
        if (size != 0 and size > o.idx.bloom_disk.?.size) return error.BadBloom;
        const bits = try o.idx.a.alloc(u8, @min(size, 8 * 1024 * 1024));
        defer o.idx.a.free(bits);
        var base: usize = 0;
        while (true) {
            @memset(bits, 0);
            var count: u64 = 0;
            for (o.idx.sections.items) |s| {
                var id = s.h.start;
                while (id < s.h.stop) : (id += 1) {
                    if (skip_empty and !used.isSet(id)) continue;
                    try s.disk.read(try s.h.bucket(id), o.buf);
                    const bucket = try ix.Bucket.open(o.buf, s.h.bucket_magic);
                    count += bucket.count;
                    if (o.filter) |f| for (0..bucket.count) |i| {
                        const score = bucket.bytes[6 + i * ix.Entry.size ..][0..20].*;
                        const offsets = positions(f, score);
                        for (offsets[0..f.hashes]) |bit| {
                            const off = (bit >> 5) * 4;
                            if (off >= base and off < base + bits.len) setBit(bits[off - base ..][0..4], bit);
                        }
                    };
                }
            }
            if (count != expected) return error.IndexMismatch;
            const f = o.filter orelse break;
            if (base == 0) @memcpy(bits[0..16], &f.pack());
            var pos: usize = 0;
            while (pos < bits.len) {
                const n = @min(bits.len - pos, o.buf.len);
                const disk = o.idx.bloom_disk.?;
                try disk.read(base + pos, o.buf[0..n]);
                const wanted = bits[pos..][0..n];
                if (!eq(o.buf[0..n], wanted)) {
                    if (!fix) return error.BloomMismatch;
                    try vp.write(disk, wanted, base + pos);
                }
                pos += n;
            }
            base += bits.len;
            if (base == size) break;
        }
        if (fix) if (o.idx.bloom_disk) |disk| try disk.source.file.sync(o.idx.io);
    }

    pub fn prepare(o: *Online, score: vt.Score) !void {
        if (o.idx.readonly) return error.ReadOnly;
        const bucket = try o.loadBucket(score, &.{});
        if (bucket.count >= o.target.?.h.capacity()) return error.BucketFull;
    }

    const Location = struct { arena: *const va.Arena, offset: u64 };

    fn locate(o: *Online, address: u64) !Location {
        for (o.idx.arenas.items) |range| {
            if (address < range.start or address >= range.stop) continue;
            const arena = range.live orelse return error.BadRange;
            const pos = address - range.start;
            if (pos >= arena.tail.current.used) return error.BadRange;
            return .{ .arena = arena, .offset = pos };
        }
        return error.BadRange;
    }

    /// Cached addresses refer to immutable clumps. Cache collisions cost
    /// one bucket read. Never cache misses since blocks can be appended.
    pub fn lookup(o: *Online, score: vt.Score, disk_kind: u8) !?Location {
        const slot = if (o.cache.len == 0) null else &o.cache[mem.readInt(u32, score[0..4], .big) % o.cache.len];
        if (slot) |p| if (p.*) |entry| {
            if (vt.toDisk(entry.kind) == disk_kind and eq(&entry.score, &score)) return try o.locate(entry.address);
        };
        const bucket = try o.loadBucket(score, &.{});
        var low: usize = 0;
        var high: usize = bucket.count;
        while (low < high) {
            const mid = low + (high - low) / 2;
            const e = try bucket.get(mid);
            const order = mem.order(u8, &e.score, &score);
            const kind = vt.toDisk(e.kind);
            if (order == .eq and kind == disk_kind) {
                const loc = try o.locate(e.address);
                if (slot) |p| p.* = e;
                return loc;
            }
            if (order == .lt or (order == .eq and kind < disk_kind)) low = mid + 1 else high = mid;
        }
        return null;
    }

    pub fn commit(o: *Online, ar: *const va.Arena, offset: u64, score: vt.Score, kind: u8, length: u16, stored: u16) !void {
        const s = o.target orelse return error.BadRange;
        o.target = null;
        const address = for (o.idx.arenas.items) |range| {
            if (range.live == ar) break range.start + offset;
        } else return error.BadRange;
        var bucket = try ix.Bucket.open(o.buf, s.h.bucket_magic);
        try bucket.insert(.{ .score = score, .kind = kind, .length = length, .address = address, .blocks = @intCast((@as(u32, stored) + va.Clump.size + 511) / 512) });
        const io = o.idx.io;
        try vp.write(s.disk, o.buf, o.off);
        try s.disk.source.file.sync(io);
        if (o.filter) |f| {
            const d = o.idx.bloom_disk.?;
            const bits = positions(f, score);
            for (bits[0..f.hashes]) |bit| {
                const off = (bit >> 5) * 4;
                if (off < 16) continue;
                var word: [4]u8 = undefined;
                try d.read(off, &word);
                const old = word;
                setBit(&word, bit);
                if (!eq(&old, &word)) try vp.write(d, &word, off);
            }
            try d.source.file.sync(io);
        }
    }
};
