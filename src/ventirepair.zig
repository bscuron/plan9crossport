// Reconstruct an arena map, reverse directories and trailer counters from
// intact headers and complete clump records. Never rewrite clump payloads.
const std = @import("std");
const vp = @import("ventipart.zig");
const mem = std.mem;
const Io = std.Io;
const Alloc = mem.Allocator;
const Str = []const u8;
const Args = []const [:0]const u8;
const va = @import("ventiarena.zig");
const vt = @import("venti.zig");
const move = @import("ventimove.zig");
const Disk = @import("diskfs.zig").Disk;
const value = @import("services.zig").value;
fn eq(a: Str, b: Str) bool {
    return mem.eql(u8, a, b);
}

const Change = struct { off: u64, bytes: Str };
const Plan = struct {
    a: Alloc,
    disk: Disk,
    changes: std.ArrayList(Change) = .empty,

    fn deinit(p: *Plan) void {
        for (p.changes.items) |item| p.a.free(item.bytes);
        p.changes.deinit(p.a);
    }
    fn patch(p: *Plan, off: u64, bytes: Str) !void {
        if (off > p.disk.size or bytes.len > p.disk.size - off) return error.BadOffset;
        try p.changes.ensureUnusedCapacity(p.a, 1);
        p.changes.appendAssumeCapacity(.{ .off = off, .bytes = try p.a.dupe(u8, bytes) });
    }
    fn apply(p: *Plan) !void {
        if (p.changes.items.len == 0) return;
        const file = p.disk.source.file;
        for (p.changes.items) |item| try vp.write(p.disk, item.bytes, item.off);
        try file.sync(p.disk.io);
    }

    fn scan(p: *Plan, ar: *const va.Arena, verbose: bool) !void {
        const h = ar.head;
        const bs = h.blocksize;
        const name = mem.sliceTo(&h.name, 0);
        if (ar.tail.current.sealed or !mem.allEqual(u8, &ar.tail.score, 0)) {
            try va.check(p.a, ar);
            if (!ar.tail.current.sealed) return error.UnexpectedScore;
            try move.verify(p.disk.io, p.a, ar);
            if (verbose) std.debug.print("{s}: sealed arena verified\n", .{name});
            return;
        }
        if (h.magic == 0 or h.size < 3 * bs) return error.BadArenaSize;
        const data = try p.a.alloc(u8, 65535);
        defer p.a.free(data);
        const base = ar.disk.offset - p.disk.offset;
        const per = bs / 25;
        var stats = va.Stats{ .used = 0, .clumps = 0, .compressed = 0, .uncompressed = 0, .sealed = false };
        var first: u32 = 0;
        var last: u32 = 0;
        const start = p.changes.items.len;
        while (try va.Clump.at(ar, stats.used)) |clump| {
            if (clump.kind == vt.corrupt or clump.stored == 0) return error.BadClumpType;
            const number = stats.clumps;
            const pos = stats.used;
            stats.used = try std.math.add(u64, pos, @as(u64, clump.stored) + va.Clump.size);
            const page = (@as(u64, number / per) + 2) * bs;
            if (page > h.size - bs or stats.used + 4 > h.size - bs - page) return error.BadDirectory;
            _ = try clump.read(p.a, ar, pos, data);
            if (number == 0) first = clump.time;
            last = clump.time;
            stats.clumps = try std.math.add(u32, number, 1);
            stats.compressed += @intFromBool(clump.encoding == 2);
            stats.uncompressed += clump.length;
            const off = h.size - page + number % per * 25;
            var actual: [25]u8 = undefined;
            var expected: [25]u8 = undefined;
            try ar.disk.read(off, &actual);
            try ar.disk.read(bs + pos + 4, &expected);
            if (!eq(&expected, &actual)) try p.patch(base + off, &expected);
        }
        // Never discard entries covered by either recorded log boundary.
        for ([_]va.Stats{ ar.tail.disk, ar.tail.current }) |old| {
            if (old.used > stats.used or old.clumps > stats.clumps) return error.TruncatedArena;
        }
        const directories = p.changes.items.len - start;
        if (!std.meta.eql(stats, ar.tail.current) or !std.meta.eql(stats, ar.tail.disk)) {
            const tail = try p.a.alloc(u8, bs);
            defer p.a.free(tail);
            try ar.disk.read(h.size - bs, tail);
            mem.writeInt(u32, tail[72..76], stats.clumps, .big);
            mem.writeInt(u32, tail[76..80], stats.compressed, .big);
            if (ar.tail.created == 0) mem.writeInt(u32, tail[80..84], first, .big);
            if (ar.tail.modified == 0 or stats.clumps > ar.tail.current.clumps) mem.writeInt(u32, tail[84..88], last, .big);
            const i: usize = if (h.version == 5) 92 else 88;
            mem.writeInt(u64, tail[i..][0..8], stats.used, .big);
            mem.writeInt(u64, tail[i + 8 ..][0..8], stats.uncompressed, .big);
            @memset(tail[i + 16 .. i + 43], 0);
            _ = try va.Trailer.unpack(h, tail);
            try p.patch(base + h.size - bs, tail);
        }
        if (verbose or p.changes.items.len != start) std.debug.print("{s}: {d} clumps, {d} directory corrections, {d} trailer corrections\n", .{ name, stats.clumps, directories, p.changes.items.len - start - directories });
    }

    fn partition(p: *Plan, ranges: ?Str, block: ?u64, arena_size: ?u64, verbose: bool) !void {
        const d = p.disk;
        var raw: [88]u8 = undefined;
        try d.read(0, &raw);
        if (mem.readInt(u32, raw[0..4], .big) == va.head_magic) {
            const ar = try va.Arena.open(d, p.a);
            if ((block orelse ar.head.blocksize) != ar.head.blocksize or (arena_size orelse ar.head.size) != ar.head.size) return error.BadArenaSize;
            return p.scan(&ar, verbose);
        }
        try d.read(va.blank, raw[0..16]);
        if (mem.readInt(u32, raw[0..4], .big) != va.part_magic or mem.readInt(u32, raw[4..8], .big) != 3) return error.BadPartition;
        const bs = mem.readInt(u32, raw[8..12], .big);
        if (bs < 512 or bs > 65536 or !std.math.isPowerOfTwo(bs) or (block orelse bs) != bs) return error.BadBlockSize;
        const first = mem.readInt(u32, raw[12..16], .big);
        const table = mem.alignForward(u32, va.blank + 512, bs);
        if (first <= table or first % bs != 0 or first - table > 16 * 1024 * 1024) return error.BadArenaMap;
        const total = mem.alignBackward(u64, d.size, bs);
        var arenas: std.ArrayList(va.Arena) = .empty;
        defer arenas.deinit(p.a);
        var pos: u64 = first;
        while (pos < total) {
            if (arenas.items.len >= 31 * 1024) return error.BadArenaCount;
            try d.read(pos, &raw);
            const h = try va.Head.unpack(&raw);
            if (h.blocksize != bs or h.size > total - pos) return error.BadArenaSize;
            if (arena_size) |size| if (h.size != size and h.size != total - pos) return error.BadArenaSize;
            const name = mem.sliceTo(&h.name, 0);
            if (name.len == 0) return error.BadName;
            for (name) |c| if (c <= 32 or c >= 127) return error.BadName;
            for (arenas.items) |*other| if (eq(name, mem.sliceTo(&other.head.name, 0))) return error.DuplicateArena;
            const ar = try va.Arena.open(try d.part(pos, h.size), p.a);
            try arenas.append(p.a, ar);
            pos += h.size;
        }
        if (arenas.items.len == 0) return error.BadArenaCount;
        const selected = try p.a.alloc(bool, arenas.items.len);
        defer p.a.free(selected);
        try move.select(ranges, selected);
        const mapping = try p.a.alloc(u8, first - table);
        defer p.a.free(mapping);
        @memset(mapping, 0);
        var writer = Io.Writer.fixed(mapping);
        try writer.print("{d}\n", .{arenas.items.len});
        for (arenas.items, selected) |*ar, chosen| {
            try writer.print("{s}\t{d}\t{d}\n", .{ mem.sliceTo(&ar.head.name, 0), ar.disk.offset - d.offset, ar.disk.offset - d.offset + ar.disk.size });
            if (chosen) try p.scan(ar, verbose);
        }
        const actual = try p.a.alloc(u8, mapping.len);
        defer p.a.free(actual);
        try d.read(table, actual);
        if (!eq(mem.sliceTo(actual, 0), writer.buffered())) {
            std.debug.print("arena partition map incorrect\n", .{});
            try p.patch(table, mapping);
        }
    }
};

pub fn check(io: Io, a: Alloc, path: Str, names: Args, verbose: bool) !void {
    const d = try vp.locked(io, path, true);
    defer d.close();
    const part = try va.Partition.open(a, d);
    defer part.deinit(a);
    var plan = Plan{ .a = a, .disk = d };
    defer plan.deinit();
    for (part.arenas) |*ar| {
        if (names.len != 0) {
            for (names) |name| {
                if (eq(name, mem.sliceTo(&ar.head.name, 0))) break;
            } else continue;
        }
        try plan.scan(ar, verbose);
    }
    try plan.apply();
}

pub fn run(io: Io, a: Alloc, argv: Args) !u8 {
    var args = argv;
    var verbose = false;
    var fix = false;
    var block: ?u64 = null;
    var arena_size: ?u64 = null;
    while (args.len != 0 and args[0].len > 1 and args[0][0] == '-') {
        const arg = args[0];
        args = args[1..];
        if (eq(arg, "--")) break;
        for (arg[1..], 2..) |flag, end| switch (flag) {
            'f' => fix = true,
            'v' => verbose = true,
            'a', 'b' => {
                const n = try va.units(try value(arg[end..], &args));
                if (flag == 'a') arena_size = n else block = n;
                break;
            },
            else => return error.Usage,
        };
    }
    if (args.len == 0 or args.len > 2) return error.Usage;
    const d = try vp.locked(io, args[0], fix);
    defer d.close();
    var plan = Plan{ .a = a, .disk = d };
    defer plan.deinit();
    try plan.partition(if (args.len == 2) args[1] else null, block, arena_size, verbose);
    if (fix) try plan.apply();
    return 0;
}

fn resealUsage() u8 {
    std.debug.print("usage: reseal [-f] [-b blocksize] [-s ms] arenapart1 [name...]]\n", .{});
    return 0;
}

// Reseal only changes a sealed arena's final block. Repack the trailer
// from its validated fields, dropping stale extension bytes and padding.
fn resealOne(io: Io, a: Alloc, ar: *const va.Arena, force: bool) !void {
    const name = mem.sliceTo(&ar.head.name, 0);
    std.debug.print("{s}: begin reseal\n", .{name});
    if (!ar.tail.disk.sealed) {
        std.debug.print("{s}: not sealed\n", .{name});
        return;
    }
    const trailer = ar.head.size - ar.head.blocksize;
    const tail = try a.alloc(u8, ar.head.blocksize);
    defer a.free(tail);
    const prefix = try ar.hashPrefix(a);
    try ar.disk.read(trailer, tail);
    if (!std.meta.eql(try va.Trailer.unpack(ar.head, tail), ar.tail)) return error.ChangedArena;
    const score = tail[tail.len - 20 ..][0..20];
    @memset(score, 0);
    var precheck = prefix;
    precheck.update(tail);
    var old: vt.Score = undefined;
    precheck.final(&old);
    if (!eq(&old, &ar.tail.score)) {
        if (!force) {
            std.debug.print("{s}: failed to verify before reseal: score mismatch: {x} != {x}\n", .{ name, &old, &ar.tail.score });
            return;
        }
        std.debug.print("warning: score mismatch {x} != {x}\n", .{ &old, &ar.tail.score });
    }
    const ext: usize = if (ar.head.version == 5) 109 else 105;
    @memset(tail[8 + name.len .. 72], 0);
    tail[ext - 1] = 1;
    if (std.meta.eql(ar.tail.current, ar.tail.disk)) {
        @memset(tail[ext..], 0);
    } else {
        tail[ext + 25] = 1;
        @memset(tail[ext + 26 ..], 0);
    }
    var updated = prefix;
    updated.update(tail);
    updated.final(score);
    const file = ar.disk.source.file;
    try vp.write(ar.disk, tail, trailer);
    try file.sync(io);
    std.debug.print("{s}: resealed: {x}\n", .{ name, score });
    try move.verify(io, a, ar);
    std.debug.print("{s}: verified: {x}\n", .{ name, score });
}

pub fn reseal(io: Io, a: Alloc, argv: Args) !u8 {
    var args = argv;
    var force = false;
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        const opt = args[0];
        args = args[1..];
        if (eq(opt, "--")) break;
        for (opt[1..], 2..) |flag, end| switch (flag) {
            'f' => force = true,
            's', 'b' => {
                // C accepts these options but reads in arena blocks.
                _ = value(opt[end..], &args) catch return resealUsage();
                break;
            },
            else => return resealUsage(),
        };
    }
    if (args.len < 2) return resealUsage();
    const d = try vp.locked(io, args[0], true);
    defer d.close();
    const part = try va.Partition.open(a, d);
    defer part.deinit(a);
    std.debug.print("# arena part version=3 blocksize={d} arenabase={d}\n", .{ part.blocksize, part.start });
    const names = args[1..];
    const seen = try a.alloc(bool, names.len);
    defer a.free(seen);
    @memset(seen, false);
    for (part.arenas) |*ar| {
        for (names, 0..) |wanted, i| {
            if (seen[i] or !eq(wanted, mem.sliceTo(&ar.head.name, 0))) continue;
            seen[i] = true;
            try resealOne(io, a, ar, force);
            break;
        }
    }
    // reseal.c starts its unmatched-name diagnostics at argv[2].
    for (names[1..], seen[1..]) |name, found| if (!found) std.debug.print("{s}: did not find arena\n", .{name});
    return 0;
}
