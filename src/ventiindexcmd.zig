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
const Range = struct { name: ix.Name, start: u64, stop: u64 };

const Index = struct {
    io: Io,
    a: Alloc,
    name: ix.Name = @splat(0),
    sections: std.ArrayList(Section) = .empty,
    arenas: std.ArrayList(Range) = .empty,
    end: u64 = ix.base,
    buckets: u32 = 0,

    fn deinit(idx: *Index) void {
        for (idx.sections.items) |s| s.disk.close();
        idx.sections.deinit(idx.a);
        idx.arenas.deinit(idx.a);
    }
    fn section(idx: *Index, path: Str) !void {
        const d = try locked(idx.io, path, true);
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
        defer d.close();
        const part = try va.Partition.open(idx.a, d);
        defer part.deinit(idx.a);
        for (part.arenas) |ar| {
            const stop = try std.math.add(u64, idx.end, ar.head.size - 2 * ar.head.blocksize);
            try idx.arenas.append(idx.a, .{ .name = ar.head.name, .start = idx.end, .stop = stop });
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
