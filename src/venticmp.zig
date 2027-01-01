// venti/srv/cmparenas.c. The first partition supplies the layout. Read
// the second as raw bytes so a damaged header there can still be compared.
const std = @import("std");
const Io = std.Io;
const Alloc = std.mem.Allocator;
const Str = []const u8;
const va = @import("ventiarena.zig");
const Disk = @import("diskfs.zig").Disk;

fn usage() u8 {
    std.debug.print("usage: cmparenas [-b blocksize] [-s ms] [-v] arenapart1 arenapart2 [name...]]\n", .{});
    return 0;
}

fn describe(w: *Io.Writer, name: Str, arena: va.Arena) !void {
    const head = arena.head;
    const tail = arena.tail;
    const bs = head.blocksize;
    const end = head.size - bs;
    const directory = @as(u64, tail.disk.clumps / (bs / 25)) * bs;
    if (directory > end or tail.disk.used > end) return error.BadArenaStats;
    try w.print("{s}: base={x} size={x} blocksize={x}\n", .{ name, arena.disk.offset, head.size, bs });
    try w.print("\t0-{x}: head\n\t{x}-{x}: data ({x})\n", .{ bs, bs, bs + tail.disk.used, tail.disk.used });
    try w.print("\t{x}-{x}: clumps ({x})\n\t{x}-{x}: tail\narena:\n", .{ end - directory, end, directory, end, head.size });
    const base = arena.disk.offset + bs;
    try w.print("arena='{s}' [{d},{d})\n\tversion={d} created={d} modified={d}", .{
        std.mem.sliceTo(&head.name, 0), base, base + head.size, head.version, tail.created, tail.modified,
    });
    const st = tail.current;
    try w.writeAll(if (st.sealed) " sealed\n" else "\n");
    // C unpackarena does not load the separate score at the end of the block.
    try w.writeAll("\tclumps=");
    try va.number(w, st.clumps);
    try w.writeAll(" compressed clumps=");
    try va.number(w, st.compressed);
    try w.writeAll(" data=");
    try va.number(w, st.uncompressed);
    try w.writeAll(" compressed data=");
    try va.number(w, st.used - @as(u64, st.clumps) * va.Clump.size);
    try w.writeAll(" disk storage=");
    try va.number(w, st.used + @as(u64, st.clumps) * 25);
    try w.writeByte('\n');
}

fn row(out: *Io.Writer, bytes: Str) !void {
    try out.writeByte(' ');
    for (bytes, 0..) |byte, j| {
        try out.print(" {x:0>2}", .{byte});
        if (j == 7) try out.writeAll(" -");
    }
    try out.writeByte('\n');
}

fn differences(out: *Io.Writer, offset: u64, left: Str, right: Str) !void {
    if (std.mem.eql(u8, left, right)) return;
    try out.print("mismatch at {x}\n", .{offset});
    var i: usize = 0;
    while (i < left.len) : (i += 16) {
        const end = @min(left.len, i + 16);
        if (std.mem.eql(u8, left[i..end], right[i..end])) continue;
        var buf: [16]u8 = undefined;
        const label = try std.fmt.bufPrint(&buf, "{x}", .{offset + i});
        try out.writeAll(label);
        try row(out, left[i..end]);
        try out.splatByteAll(' ', label.len);
        try row(out, right[i..end]);
    }
}

pub fn run(io: Io, a: Alloc, program: Str, argv: []const [:0]const u8, out: *Io.Writer) !u8 {
    var args = argv;
    var chunk: usize = 64 * 1024;
    while (args.len != 0 and args[0].len > 1 and args[0][0] == '-') {
        const opt = args[0];
        args = args[1..];
        if (std.mem.eql(u8, opt, "--")) break;
        for (opt[1..], 2..) |flag, end| switch (flag) {
            'v' => {},
            's', 'b' => {
                const val = @import("services.zig").value(opt[end..], &args) catch return usage();
                // The reference accepts -s and -v but never consults them.
                if (flag == 'b') {
                    const n = va.units(val) catch return usage();
                    if (n == 0 or n > 16 * 1024 * 1024) return error.BadBlockSize;
                    chunk = @intCast(n);
                }
                break;
            },
            else => return usage(),
        };
    }
    if (args.len < 2) return usage();
    var stderr_buf: [4096]u8 = undefined;
    var stderr = Io.File.stderr().writerStreaming(io, &stderr_buf);
    const err = &stderr.interface;
    defer err.flush() catch {};
    var files: [2]Disk = undefined;
    var maps: [2]va.Partition.Map = undefined;
    var opened: usize = 0;
    defer for (files[0..opened]) |d| d.close();
    for (args[0..2], 0..) |path, i| {
        files[i] = Disk.open(io, .cwd(), path) catch |why| {
            try err.print("{s}: open {s}: {s}\n", .{ program, args[0], @import("metadata.zig").errorText(why) });
            return 1;
        };
        opened += 1;
    }
    var loaded: usize = 0;
    defer for (maps[0..loaded]) |map| a.free(map.bytes);
    for (&maps, files) |*map, d| {
        map.* = try va.Partition.readMap(a, d);
        loaded += 1;
        try err.print("# arena part version=3 blocksize={d} arenabase={d}\n", .{ map.blocksize, map.start });
    }
    const table = std.mem.sliceTo(maps[0].bytes, 0);
    if (!std.mem.eql(u8, table, std.mem.sliceTo(maps[1].bytes, 0))) {
        try err.print("{s}: arena partitions do not have identical tables\n", .{program});
        return 1;
    }
    // shouldcheck receives argv+1 in C, including the second path. With
    // no arena names this normally prints only the two partition headers.
    const names = args[1..];
    const seen = try a.alloc(bool, names.len);
    defer a.free(seen);
    @memset(seen, false);
    const left = try a.alloc(u8, chunk);
    defer a.free(left);
    const right = try a.alloc(u8, chunk);
    defer a.free(right);
    var lines = std.mem.splitScalar(u8, table, '\n');
    const count = try std.fmt.parseInt(u32, lines.next().?, 10);
    for (0..count) |_| {
        const line = lines.next() orelse {
            try err.writeAll("warning: unexpected arena table end\n");
            break;
        };
        var words = std.mem.tokenizeAny(u8, line, " \t\r");
        const name = words.next() orelse return error.BadArenaMap;
        for (names, 0..) |wanted, i| {
            if (seen[i] or !std.mem.eql(u8, wanted, name)) continue;
            seen[i] = true;
            break;
        } else continue;
        const start = try std.fmt.parseInt(u64, words.next() orelse return error.BadArenaMap, 0);
        const stop = try std.fmt.parseInt(u64, words.next() orelse return error.BadArenaMap, 0);
        if (stop <= start) {
            try err.print("{s}: bad start,stop {d},{d}\n", .{ name, stop, start });
            continue;
        }
        try err.print("cmp {s}\n", .{name});
        const first = try files[0].part(start, stop - start);
        const arena = try va.Arena.open(first, a);
        try describe(err, name, arena);
        try err.flush();
        var offset: u64 = 0;
        while (offset < first.size) {
            const n = @min(chunk, first.size - offset);
            try first.read(offset, left[0..n]);
            files[1].read(start + offset, right[0..n]) catch {
                try err.print("{s}: read data: early eof\n", .{name});
                break;
            };
            try differences(out, offset, left[0..n], right[0..n]);
            offset += n;
        }
    }
    for (names[1..], seen[1..]) |name, found| if (!found) try err.print("{s}: did not find arena\n", .{name});
    return 0;
}

test "cmparenas prints only differing rows and bounds a partial final row" {
    const t = std.testing;
    var buf: [100]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    const data: [17]u8 = @splat(0);
    var other = data;
    other[16] = 0xff;
    try differences(&out, 0x100, &data, &other);
    try t.expectEqualStrings("mismatch at 100\n110  00\n     ff\n", out.buffered());
}
