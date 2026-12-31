// Read-only directory operations for standalone Venti partitions.
const std = @import("std");
const Io = std.Io;
const Alloc = std.mem.Allocator;
const Str = []const u8;
const Args = []const [:0]const u8;
const va = @import("ventiarena.zig");
const vt = @import("venti.zig");
const Disk = @import("diskfs.zig").Disk;
const Command = @import("command.zig").Command;
const Counts = [vt.root_type + 1]u64;
const Report = struct {
    a: Alloc,
    io: Io,
    verbose: bool = false,
    query: ?vt.Score = null,
    found: u64 = 0,
    total: u64 = 0,
    counts: []Counts = &.{},
    filter: Args = &.{},

    fn arena(r: *Report, ar: *const va.Arena) !void {
        const name = std.mem.sliceTo(&ar.head.name, 0);
        if (r.filter.len > 0) {
            for (r.filter) |f| {
                if (std.mem.eql(u8, name, f)) break;
            } else return;
        }
        const n = ar.tail.current.clumps;
        if (r.query == null and r.counts.len == 0) {
            if (r.verbose and n > 0) std.debug.print("{s}: checking {d} clumps\n", .{ name, n });
            return va.check(r.a, ar);
        }
        if (n == 0) return;
        std.debug.print("reading directory for arena={s} with {d} entries\n", .{ name, n });
        const buf = try r.a.alloc(u8, ar.head.blocksize);
        defer r.a.free(buf);
        var dir = va.Directory{ .arena = ar, .buffer = buf };
        while (try dir.next()) |rec| {
            r.total += 1;
            if (r.query) |link| {
                if (std.mem.eql(u8, &rec.score, &link)) {
                    std.debug.print("found at clump={d} with type={d} size={d} csize={d} position={d}\n", .{ rec.number, rec.kind, rec.length, rec.stored, rec.offset });
                    r.found += 1;
                }
            } else if (rec.kind <= vt.root_type) {
                r.counts[rec.length][rec.kind] += 1;
            }
        }
    }
    fn partition(r: *Report, path: Str) !void {
        const d = try Disk.open(r.io, .cwd(), path);
        defer d.close();
        const p = try va.Partition.open(r.a, d);
        defer p.deinit(r.a);
        for (p.arenas) |*ar| try r.arena(ar);
    }
    fn stats(r: *Report, path: Str, out: *Io.Writer) !void {
        const data = try @import("partconf.zig").ventiConfig(r.io, r.a, path);
        defer r.a.free(data);
        r.counts = try r.a.alloc(Counts, 65536);
        defer r.a.free(r.counts);
        @memset(r.counts, @splat(0));
        var lines = std.mem.tokenizeScalar(u8, data, '\n');
        var partitions: usize = 0;
        while (lines.next()) |line| {
            var fields = std.mem.tokenizeAny(u8, line, " \t\r");
            if (!std.mem.eql(u8, fields.next() orelse continue, "arenas")) continue;
            try r.partition(fields.next() orelse return error.BadConfig);
            partitions += 1;
        }
        if (partitions == 0) return error.MissingArenas;
        try out.print("clumps = {d}\n", .{r.total});
        for (r.counts, 0..) |counts, i| {
            var n: u64 = 0;
            for (counts) |v| n += v;
            if (n == 0) continue;
            try out.print("{d}\t{d}", .{ i, n });
            for (counts) |v| try out.print("\t{d}", .{v});
            try out.writeByte('\n');
        }
    }
};

pub fn run(io: Io, a: Alloc, cmd: Command, argv: Args, out: *Io.Writer) !u8 {
    var args = argv;
    var fix = false;
    var report = Report{ .a = a, .io = io };
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        const arg = args[0];
        args = args[1..];
        if (std.mem.eql(u8, arg, "--")) break;
        for (arg[1..]) |f| switch (f) {
            'f' => if (cmd == .@"venti/checkarenas") {
                fix = true;
            } else return error.Usage,
            'v' => report.verbose = true,
            'a' => if (cmd != .@"venti/checkarenas") return error.Usage, // Always scan the full log.
            else => return error.Usage,
        };
    }
    if (args.len == 0) return error.Usage;
    switch (cmd) {
        .@"venti/checkarenas" => {
            report.filter = args[1..];
            if (fix) try @import("ventirepair.zig").check(io, a, args[0], report.filter, report.verbose) else try report.partition(args[0]);
        },
        .@"venti/findscore" => {
            if (args.len != 2) return error.Usage;
            report.query = try vt.parse(args[1]);
            try report.partition(args[0]);
            try out.print("found {d} occurrences of {x}\n", .{ report.found, &report.query.? });
        },
        .@"venti/clumpstats" => {
            if (args.len != 1) return error.Usage;
            try report.stats(args[0], out);
        },
        else => unreachable,
    }
    return 0;
}
