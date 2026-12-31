const std = @import("std");
const Io = std.Io;
const Alloc = std.mem.Allocator;
const Str = []const u8;
const Args = []const [:0]const u8;
const mem = std.mem;
const ix = @import("ventiindex.zig");
const va = @import("ventiarena.zig");
const Disk = @import("diskfs.zig").Disk;
const locked = @import("ventimove.zig").locked;
const value = @import("services.zig").value;

fn eq(a: Str, b: Str) bool {
    return mem.eql(u8, a, b);
}

pub fn fmtSection(io: Io, a: Alloc, argv: Args) !u8 {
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
                bs = std.math.cast(u32, try va.units(try value(arg[end..], &args))) orelse return error.BadBlockSize;
                break;
            },
            else => return error.Usage,
        };
    }
    if (args.len != 2) return error.Usage;
    const disk = try locked(io, args[1], true);
    defer disk.close();
    const header = try ix.Section.init(io, version, bs, disk.size, args[0]);
    const file = disk.source.file;
    if (version == 1 and !skip) try ix.clear(io, a, file, va.blank, mem.alignBackward(u64, disk.size, bs));
    try file.writePositionalAll(io, &header.pack(), va.blank);
    try file.sync(io);
    std.debug.print("fmtisect {s}: {d} buckets of {d} entries, {d} bytes for index map\n", .{ args[1], header.blocks, header.capacity(), ix.table_size });
    return 0;
}

pub fn fmtBloom(io: Io, a: Alloc, argv: Args) !u8 {
    var args = argv;
    var blocks: u64 = 0;
    var size: u64 = 0;
    var hashes: u32 = 0;
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        const arg = args[0];
        args = args[1..];
        if (eq(arg, "--")) break;
        const v = try va.units(try value(arg[2..], &args));
        switch (arg[1]) {
            'n' => blocks = v,
            'N' => hashes = std.math.cast(u32, v) orelse return error.BadCount,
            's' => size = v,
            else => return error.Usage,
        }
    }
    if (args.len != 1) return error.Usage;
    const d = try locked(io, args[0], true);
    defer d.close();
    const bloom = try ix.Bloom.init(if (size != 0) size else d.size, blocks, hashes);
    if (bloom.size > d.size) return error.FileTooSmall;
    const file = d.source.file;
    try ix.clear(io, a, file, 0, bloom.size);
    try file.writePositionalAll(io, &bloom.pack(), 0);
    try file.sync(io);
    std.debug.print("fmtbloom: using {d}MB, {d} hashes/score, best up to {d} blocks\n", .{ bloom.size / (1024 * 1024), bloom.hashes, @as(u64, bloom.size) * 8 / (bloom.hashes * 10 / 7) });
    return 0;
}

const Section = struct { disk: Disk, h: ix.Section };
const Range = struct { arena: va.Arena, name: ix.Name, start: u64, stop: u64 };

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

    fn deinit(idx: *Index) void {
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
        for (part.arenas) |ar| {
            const stop = try std.math.add(u64, idx.end, ar.head.size - 2 * ar.head.blocksize);
            try idx.arenas.append(idx.a, .{ .arena = ar, .name = ar.head.name, .start = idx.end, .stop = stop });
            idx.end = stop;
        }
    }
    fn configure(idx: *Index, path: Str) !void {
        const bytes = try Io.Dir.cwd().readFileAlloc(idx.io, path, idx.a, .limited(1024 * 1024));
        defer idx.a.free(bytes);
        var lines = mem.tokenizeScalar(u8, bytes, '\n');
        while (lines.next()) |line| {
            var words = mem.tokenizeAny(u8, mem.sliceTo(line, '#'), " \t\r");
            const key = words.next() orelse continue;
            if (eq(key, "bloom")) {
                if (idx.bloom != null) return error.BadConfig;
                idx.bloom = try idx.a.dupe(u8, words.next() orelse return error.BadConfig);
                continue;
            }
            if (!eq(key, "index") and !eq(key, "isect") and !eq(key, "arenas")) continue;
            const arg = words.next() orelse return error.BadConfig;
            if (eq(key, "index")) idx.name = try ix.name(arg) else if (eq(key, "isect")) try idx.section(arg) else try idx.partition(arg);
        }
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
            try s.disk.source.file.writePositionalAll(idx.io, buf, s.h.table());
            try s.disk.source.file.sync(idx.io);
        }
        for (sections) |s| {
            try s.disk.source.file.writePositionalAll(idx.io, &s.h.pack(), va.blank);
            try s.disk.source.file.sync(idx.io);
        }
    }
};

pub fn fmtIndex(io: Io, a: Alloc, argv: Args) !u8 {
    const extend = argv.len == 2 and eq(argv[0], "-a");
    if (!extend and argv.len != 1) return error.Usage;
    var idx = Index{ .io = io, .a = a };
    defer idx.deinit();
    try idx.configure(argv[argv.len - 1]);
    try idx.assign();
    try idx.install(extend);
    std.debug.print("fmtindex: {d} arenas, {d} index buckets, {d} bytes storage\n", .{ idx.arenas.items.len, idx.buckets, idx.end - ix.base });
    return 0;
}

const Record = [ix.Entry.size]u8;

fn less(_: void, l: Record, r: Record) bool {
    const order = mem.order(u8, l[0..20], r[0..20]);
    if (order != .eq) return order == .lt;
    if (l[36] != r[36]) return l[36] < r[36];
    return mem.order(u8, l[26..34], r[26..34]) == .gt;
}

fn collect(idx: *Index) ![]Record {
    var count: usize = 0;
    for (idx.arenas.items) |range| count = try std.math.add(usize, count, range.arena.tail.current.clumps);
    const records = try idx.a.alloc(Record, count);
    errdefer idx.a.free(records);
    var n: usize = 0;
    for (idx.arenas.items) |*range| {
        const ar = &range.arena;
        const data = try idx.a.alloc(u8, ar.head.blocksize);
        defer idx.a.free(data);
        var dir = va.Directory{ .arena = ar, .buffer = data };
        while (try dir.next()) |rec| {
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
            records[n] = entry.pack();
            n += 1;
        }
        if (dir.offset != ar.tail.current.used) return error.BadArenaStats;
    }
    mem.sort(Record, records, {}, less);
    return records;
}

fn number(record: *const Record, div: u64) u32 {
    return @intCast(mem.readInt(u32, record[0..4], .big) / div);
}

// Recreate the legacy Venti Bloom bit layout from stored block scores.
// Plan 9's implementation uses native-endian 32-bit words.
fn populate(filter: ix.Bloom, data: []u8, records: []const Record) void {
    const endian = @import("builtin").cpu.arch.endian();
    const mask: u32 = @intCast(@as(u64, filter.size) * 8 - 1);
    for (records) |*record| {
        var start = mem.readInt(u32, record[4..8], endian) ^ mem.readInt(u32, record[12..16], endian);
        const stride = mem.readInt(u32, record[8..12], endian) ^ mem.readInt(u32, record[16..20], endian);
        for (0..filter.hashes) |_| {
            const bit = @max(start, 128) & mask;
            const word = data[(bit >> 5) * 4 ..][0..4];
            mem.writeInt(u32, word, mem.readInt(u32, word, endian) | (@as(u32, 1) << @intCast(bit & 31)), endian);
            start +%= stride;
        }
    }
    @memcpy(data[0..16], &filter.pack());
}

fn selected(h: ix.Section, names: []const Str) bool {
    for (names) |s| if (eq(s, mem.sliceTo(&h.section, 0))) return true;
    return names.len == 0;
}

fn process(idx: *Index, names: []const Str, want_bloom: bool) !void {
    const sections = idx.sections.items;
    const bs = sections[0].h.block_size;
    for (names) |name| {
        for (sections) |s| {
            if (eq(name, mem.sliceTo(&s.h.section, 0))) break;
        } else return error.UnknownSection;
    }
    const records = try collect(idx);
    defer idx.a.free(records);
    const div = ((@as(u64, 1) << 32) + idx.buckets - 1) / idx.buckets;
    // Detect overflowing buckets before touching any section.
    var start: usize = 0;
    while (start < records.len) {
        const bucket = number(&records[start], div);
        var end = start + 1;
        while (end < records.len and number(&records[end], div) == bucket) end += 1;
        if (end - start > sections[0].h.capacity()) return error.BucketFull;
        start = end;
    }
    const bloom = if (want_bloom) try locked(idx.io, idx.bloom orelse return error.MissingBloom, !idx.readonly) else null;
    defer if (bloom) |d| d.close();
    var bits: []u8 = &.{};
    defer idx.a.free(bits);
    if (bloom) |d| {
        var header: [16]u8 = undefined;
        try d.read(0, &header);
        const filter = try ix.Bloom.unpack(&header);
        if (filter.size > d.size) return error.BadBloom;
        bits = try idx.a.alloc(u8, filter.size);
        @memset(bits, 0);
        populate(filter, bits, records);
    }
    const buf = try idx.a.alloc(u8, bs);
    defer idx.a.free(buf);
    var pos: usize = 0;
    for (sections) |s| {
        const h = s.h;
        const chosen = selected(h, names);
        var bucket = h.start;
        while (bucket < h.stop) : (bucket += 1) {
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
            try s.disk.source.file.writePositionalAll(idx.io, buf, off);
        }
        if (chosen and !idx.readonly) try s.disk.source.file.sync(idx.io);
    }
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
            try d.source.file.writePositionalAll(idx.io, bits, 0);
            try d.source.file.sync(idx.io);
        }
    }
}

pub fn maintain(io: Io, a: Alloc, cmd: @import("command.zig").Command, argv: Args) !u8 {
    var args = argv;
    const check = cmd == .@"venti/checkindex";
    const build = cmd == .@"venti/buildindex";
    var names: std.ArrayList(Str) = .empty;
    defer names.deinit(a);
    var bloom = false;
    var verbose = check;
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        const arg = args[0];
        args = args[1..];
        if (eq(arg, "--")) break;
        for (arg[1..], 2..) |flag, end| switch (flag) {
            'v' => verbose = true,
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
    var idx = Index{ .io = io, .a = a, .readonly = check, .installed = true };
    defer idx.deinit();
    try idx.configure(args[0]);
    try idx.assign();
    try idx.install(false);
    try process(&idx, names.items, bloom or (idx.bloom != null and names.items.len == 0));
    if (verbose) std.debug.print("{s}: index is correct\n", .{if (check) "checkindex" else if (build) "buildindex" else "syncindex"});
    return 0;
}
