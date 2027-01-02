// Venti arena partitions and v4/v5 arena records.
const std = @import("std");
const vp = @import("ventipart.zig");
const Io = std.Io;
const mem = std.mem;
const Alloc = mem.Allocator;
const Str = []const u8;
const Disk = @import("diskfs.zig").Disk;
const vt = @import("venti.zig");
pub const blank = 256 * 1024;
pub const part_magic = 0xa9e4a5e7;
pub const head_magic = 0xd15c4ead;
pub const tail_magic = 0xf2a14ead;
pub const old_clump_magic = 0xd15cb10c;

fn u32at(p: Str, i: usize) u32 {
    return mem.readInt(u32, p[i..][0..4], .big);
}
fn u64at(p: Str, i: usize) u64 {
    return mem.readInt(u64, p[i..][0..8], .big);
}
fn validSize(n: u32) bool {
    return n >= 512 and n <= 65536 and std.math.isPowerOfTwo(n);
}
pub const Name = [64]u8;
fn text(name: *const Name) Str {
    return mem.sliceTo(name, 0);
}

pub const Head = struct {
    version: u32,
    name: Name,
    blocksize: u32,
    size: u64,
    magic: u32,

    pub fn unpack(b: Str) !Head {
        if (b.len < 88 or u32at(b, 0) != head_magic) return error.BadArenaHeader;
        const v = u32at(b, 4);
        if (v != 4 and v != 5) return error.BadVersion;
        const bs = u32at(b, 72);
        const n = u64at(b, 76);
        if (!validSize(bs) or n < 2 * bs or n % bs != 0) return error.BadArenaSize;
        return .{ .version = v, .name = b[8..72].*, .blocksize = bs, .size = n, .magic = if (v == 4) old_clump_magic else u32at(b, 84) };
    }
};
pub const Stats = struct {
    clumps: u32,
    compressed: u32,
    used: u64,
    uncompressed: u64,
    sealed: bool,
};

pub const Trailer = struct {
    disk: Stats,
    current: Stats,
    created: u32,
    modified: u32,
    score: vt.Score,

    pub fn unpack(head: Head, b: Str) !Trailer {
        if (b.len != head.blocksize or b.len < 512 or u32at(b, 0) != tail_magic) return error.BadArenaTrailer;
        if (u32at(b, 4) != head.version or !mem.eql(u8, mem.sliceTo(b[8..72], 0), text(&head.name))) return error.MismatchedArena;
        if (head.version == 5 and u32at(b, 88) != head.magic) return error.BadClumpMagic;
        const i: usize = if (head.version == 5) 92 else 88;
        const disk = Stats{ .clumps = u32at(b, 72), .compressed = u32at(b, 76), .used = u64at(b, i), .uncompressed = u64at(b, i + 8), .sealed = b[i + 16] != 0 };
        var live = if (b[i + 17] == 1) Stats{ .clumps = u32at(b, i + 18), .compressed = u32at(b, i + 22), .used = u64at(b, i + 26), .uncompressed = u64at(b, i + 34), .sealed = b[i + 42] != 0 } else disk;
        if (disk.sealed) live.sealed = true;
        if (live.used > head.size - 2 * head.blocksize or live.clumps > live.used / 38) return error.BadArenaStats;
        return .{ .disk = disk, .current = live, .created = u32at(b, 80), .modified = u32at(b, 84), .score = b[b.len - 20 ..][0..20].* };
    }
};

pub const Arena = struct {
    head: Head,
    tail: Trailer,
    disk: Disk,

    /// Hash all blocks preceding the trailer. Sealing and resealing
    /// supply the final block separately with its score field cleared.
    pub fn hashPrefix(ar: *const Arena, a: Alloc) !std.crypto.hash.Sha1 {
        const buf = try a.alloc(u8, 256 * 1024);
        defer a.free(buf);
        var hash = std.crypto.hash.Sha1.init(.{});
        var pos: u64 = 0;
        const end = ar.head.size - ar.head.blocksize;
        while (pos < end) {
            const n = @min(buf.len, end - pos);
            try ar.disk.read(pos, buf[0..n]);
            hash.update(buf[0..n]);
            pos += n;
        }
        return hash;
    }

    pub fn open(d: Disk, a: Alloc) !Arena {
        var b: [88]u8 = undefined;
        try d.read(0, &b);
        const head = try Head.unpack(&b);
        if (head.size != d.size) return error.BadArenaSize;
        const buf = try a.alloc(u8, head.blocksize);
        defer a.free(buf);
        try d.read(head.size - head.blocksize, buf);
        return .{ .head = head, .tail = try Trailer.unpack(head, buf), .disk = d };
    }
};

pub const Partition = struct {
    blocksize: u32,
    start: u32,
    arenas: []Arena,

    pub fn deinit(p: Partition, a: Alloc) void {
        a.free(p.arenas);
    }
    // Keep the original table bytes for cmparenas, which compares the
    // two maps before reading any arena data.
    pub const Map = struct { blocksize: u32, start: u32, bytes: []u8 };

    pub fn readMap(a: Alloc, disk: Disk) !Map {
        var b: [16]u8 = undefined;
        try disk.read(blank, &b);
        if (u32at(&b, 0) != part_magic or u32at(&b, 4) != 3) return error.BadPartition;
        const bs = u32at(&b, 8);
        const start = u32at(&b, 12);
        if (!validSize(bs)) return error.BadBlockSize;
        const table = mem.alignForward(u32, blank + 512, bs);
        if (start <= table or start % bs != 0 or start > disk.size or start - table > 16 * 1024 * 1024) return error.BadArenaMap;
        const buf = try a.alloc(u8, start - table);
        errdefer a.free(buf);
        try disk.read(table, buf);
        return .{ .blocksize = bs, .start = start, .bytes = buf };
    }

    pub fn open(a: Alloc, disk: Disk) !Partition {
        const map = try readMap(a, disk);
        defer a.free(map.bytes);
        const bs = map.blocksize;
        const start = map.start;
        var fields = mem.tokenizeAny(u8, mem.sliceTo(map.bytes, 0), " \t\r\n");
        const n = try std.fmt.parseInt(u32, fields.next() orelse return error.BadArenaMap, 10);
        if (n > 31 * 1024) return error.BadArenaMap;
        const arenas = try a.alloc(Arena, n);
        errdefer a.free(arenas);
        var prev: u64 = start;
        for (arenas) |*arena| {
            const name = fields.next() orelse return error.BadArenaMap;
            const lo = try std.fmt.parseInt(u64, fields.next() orelse return error.BadArenaMap, 0);
            const hi = try std.fmt.parseInt(u64, fields.next() orelse return error.BadArenaMap, 0);
            if (lo < prev or hi <= lo or lo % bs != 0) return error.BadArenaMap;
            arena.* = try Arena.open(try disk.part(lo, hi - lo), a);
            if (!mem.eql(u8, name, text(&arena.head.name)) or arena.head.blocksize != bs) return error.BadArenaMap;
            prev = hi;
        }
        return .{ .blocksize = bs, .start = start, .arenas = arenas };
    }
};

pub const Check = struct {
    head: Head,
    tail: Trailer,
    verified: bool,
    calculated: vt.Score,
};

/// Compute the arena checksum with its own 20-byte slot set to zero.
pub fn verify(io: Io, a: Alloc, in: *Io.Reader, chunk: u32, delay: u32) !Check {
    const result = try calculate(io, a, in, chunk, delay);
    if (!result.verified and !mem.allEqual(u8, &result.tail.score, 0)) return error.ScoreMismatch;
    return result;
}

fn calculate(io: Io, a: Alloc, in: *Io.Reader, chunk: u32, delay: u32) !Check {
    if (chunk == 0 or chunk > 16 * 1024 * 1024) return error.BadBlockSize;
    var header: [88]u8 = undefined;
    try in.readSliceAll(&header);
    const head = try Head.unpack(&header);
    var hash = std.crypto.hash.Sha1.init(.{});
    hash.update(&header);
    const buf = try a.alloc(u8, @max(chunk, head.blocksize));
    defer a.free(buf);
    var remaining = head.size - header.len - head.blocksize;
    while (remaining > 0) {
        const n = @min(chunk, remaining);
        try in.readSliceAll(buf[0..n]);
        hash.update(buf[0..n]);
        remaining -= n;
        if (delay != 0) try Io.sleep(io, .fromMilliseconds(delay), .awake);
    }
    const b = buf[0..head.blocksize];
    try in.readSliceAll(b);
    const tail = try Trailer.unpack(head, b);
    @memset(b[b.len - 20 ..], 0);
    hash.update(b);
    var calc: vt.Score = undefined;
    hash.final(&calc);
    const valid = mem.eql(u8, &calc, &tail.score);
    return .{ .head = head, .tail = tail, .verified = valid, .calculated = calc };
}

pub fn number(w: *Io.Writer, n: u64) !void {
    var buf: [20]u8 = undefined;
    const s = try std.fmt.bufPrint(&buf, "{d}", .{n});
    for (s, 0..) |ch, i| {
        if (i != 0 and (s.len - i) % 3 == 0) try w.writeByte(',');
        try w.writeByte(ch);
    }
}
pub fn dumpArena(w: *Io.Writer, arena: Arena, origin: u64, show_score: bool) !void {
    try dumpStats(w, arena.head, arena.tail, arena.disk.offset - origin + arena.head.blocksize, show_score);
}

fn dumpStats(w: *Io.Writer, head: Head, tail: Trailer, base: u64, show_score: bool) !void {
    try w.print("arena='{s}' [{d},{d})\n\tversion={d} created={d} modified={d}", .{
        std.mem.sliceTo(&head.name, 0), base, base + head.size, head.version, tail.created, tail.modified,
    });
    const st = tail.current;
    try w.writeAll(if (st.sealed) " sealed\n" else "\n");
    if (show_score and !mem.allEqual(u8, &tail.score, 0)) try w.print("\tscore={x}\n", .{&tail.score});
    try w.writeAll("\tclumps=");
    try number(w, st.clumps);
    try w.writeAll(" compressed clumps=");
    try number(w, st.compressed);
    try w.writeAll(" data=");
    try number(w, st.uncompressed);
    try w.writeAll(" compressed data=");
    try number(w, st.used - @as(u64, st.clumps) * Clump.size);
    try w.writeAll(" disk storage=");
    try number(w, st.used + @as(u64, st.clumps) * 25);
    try w.writeByte('\n');
}

fn dumpPartition(w: *Io.Writer, path: Str, origin: u64, part: Partition) !void {
    const table = mem.alignForward(u32, blank + 512, part.blocksize);
    try w.print("arena partition={s}\n\tversion=3 blocksize={d} arenas={d}\n\tsetbase={d} setsize={d}\n", .{ path, part.blocksize, part.arenas.len, table, part.start - table });
    for (part.arenas) |ar| {
        const start = ar.disk.offset - origin;
        try w.print("\tarena={s} at [{d},{d})\n", .{ text(&ar.head.name), start, start + ar.disk.size });
    }
}

fn describe(io: Io, tz: ?Str, origin: u64, p: Partition, w: *Io.Writer) !void {
    try w.print("# arena part version=3 blocksize={d} arenabase={d}\n", .{ p.blocksize, p.start });
    for (p.arenas) |arena| {
        const d = arena.tail.disk;
        try w.print("arena {s} {d} clumps=", .{ text(&arena.head.name), arena.disk.offset - origin });
        try number(w, d.clumps);
        try w.writeAll(" cclumps=");
        try number(w, d.compressed);
        try w.writeAll(" used=");
        try number(w, d.used);
        try w.writeAll(" uncsize=");
        try number(w, d.uncompressed);
        if (d.sealed) try w.writeAll(" sealed");
        try w.writeAll("\n\tctime=");
        try @import("calendar.zig").writeDate(io, tz, arena.tail.created, w);
        try w.writeAll("\tmtime=");
        try @import("calendar.zig").writeDate(io, tz, arena.tail.modified, w);
    }
}

const Command = @import("command.zig").Command;

fn usage(cmd: Command) u8 {
    switch (cmd) {
        .@"venti/rdarena" => std.debug.print("usage: rdarena [-qv] arenapart arena\n", .{}),
        .@"venti/verifyarena" => std.debug.print("usage: verifyarena [-b blocksize] [-s ms] [-v] [arenapart [name...]]\n", .{}),
        else => {
            std.debug.print("usage: printarenapart arenafile [offset]\n", .{});
            return 1;
        },
    }
    return 0;
}

const Reporter = struct {
    io: Io,
    tz: ?Str,
    err: *Io.Writer,
    verbose: usize,

    fn stamp(r: Reporter) !void {
        const tm = @import("calendar.zig").localtime(r.io, r.tz, Io.Timestamp.now(r.io, .real).toSeconds());
        try r.err.print("{d:0>4}/{d:0>2}{d:0>2} {d:0>2}:{d:0>2}:{d:0>2} ", .{ @as(u32, @intCast(tm.year + 1900)), @as(u32, @intCast(tm.mon + 1)), @as(u32, @intCast(tm.mday)), @as(u32, @intCast(tm.hour)), @as(u32, @intCast(tm.min)), @as(u32, @intCast(tm.sec)) });
    }

    fn check(r: Reporter, a: Alloc, in: *Io.Reader, name: Str, chunk: u32, delay: u32) !void {
        if (r.verbose > 0) {
            try r.stamp();
            try r.err.print("verify {s}\n", .{name});
            try r.err.flush();
        }
        const result = try calculate(r.io, a, in, chunk, delay);
        const used = result.tail.disk.used;
        if (result.verified) {
            if (r.verbose == 0) return;
            try r.stamp();
            try r.err.print("{s}: verified score\n", .{name});
        } else if (mem.allEqual(u8, &result.tail.score, 0)) {
            if (r.verbose == 0 and used == 0) return;
            try r.stamp();
            try r.err.print("{s}: unsealed ", .{name});
            try number(r.err, used);
            try r.err.writeAll(" bytes\n");
        } else {
            // verifyarena diagnoses a bad score and continues to the next
            // name. The library verify function still fails closed.
            try r.stamp();
            try r.err.print("{s}: mismatch checksum - found={x} calculated={x}\n", .{ name, &result.tail.score, &result.calculated });
            return;
        }
        if (r.verbose > 1) try dumpStats(r.err, result.head, result.tail, 0, true);
    }
};

pub fn run(io: Io, a: Alloc, tz: ?Str, cmd: Command, program: Str, argv: []const [:0]const u8, out: *Io.Writer) !u8 {
    var args = argv;
    var verbose: usize = 0;
    var quiet = false;
    var chunk: u32 = 65536;
    var delay: u32 = 0;
    const checking = cmd == .@"venti/verifyarena";
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        const arg = args[0];
        args = args[1..];
        if (mem.eql(u8, arg, "--")) break;
        for (arg[1..], 2..) |flag, end| switch (flag) {
            'v' => if (cmd == .@"venti/printarenapart") return usage(cmd) else {
                verbose += 1;
            },
            'q' => if (cmd != .@"venti/rdarena") return usage(cmd) else {
                quiet = true;
            },
            'b', 's' => {
                if (!checking) return usage(cmd);
                const val = @import("services.zig").value(arg[end..], &args) catch return usage(cmd);
                if (flag == 's') delay = @intCast(@max(0, @import("strtol.zig").atoi(val))) else chunk = std.math.cast(u32, try units(val)) orelse return error.BadBlockSize;
                break;
            },
            else => return usage(cmd),
        };
    }
    if (!checking and args.len != @as(usize, if (cmd == .@"venti/rdarena") 2 else 1)) return usage(cmd);
    var stderr_buf: [1024]u8 = undefined;
    var stderr = Io.File.stderr().writerStreaming(io, &stderr_buf);
    const err = &stderr.interface;
    defer err.flush() catch {};
    var rb: [8192]u8 = undefined;
    const report = Reporter{ .io = io, .tz = tz, .err = err, .verbose = verbose };
    if (args.len == 0) {
        var input = Io.File.stdin().readerStreaming(io, &rb);
        try report.check(a, &input.interface, "<stdin>", chunk, delay);
        return 0;
    }
    const disk = try @import("ventipart.zig").open(io, args[0]);
    defer disk.close();
    const part = try Partition.open(a, disk);
    defer part.deinit(a);
    if (cmd == .@"venti/printarenapart") {
        try describe(io, tz, disk.offset, part, out);
        return 0;
    }
    if (verbose != 0) {
        if (checking) {
            try report.stamp();
            try err.print("# arena part version=3 blocksize={d} arenabase={d}\n", .{ part.blocksize, part.start });
        } else try dumpPartition(err, args[0], disk.offset, part);
        try err.flush();
    }
    const matched = try a.alloc(bool, args.len - 1);
    defer a.free(matched);
    @memset(matched, false);
    for (part.arenas) |arena| {
        const name = text(&arena.head.name);
        if (args.len > 1) {
            for (args[1..], matched) |want, *seen| {
                if (!seen.* and mem.eql(u8, want, name)) {
                    seen.* = true;
                    break;
                }
            } else continue;
        }
        var reader = disk.source.file.reader(io, &rb);
        try reader.seekTo(arena.disk.offset);
        if (checking) {
            try report.check(a, &reader.interface, name, chunk, delay);
        } else {
            if (!quiet) {
                try err.print("copying {s} to standard output\n", .{name});
                try dumpArena(err, arena, disk.offset, true);
                try err.flush();
            }
            try reader.interface.streamExact64(out, arena.head.size);
        }
    }
    for (args[1..], matched) |name, found| {
        if (found) continue;
        if (!checking) {
            try err.print("{s}: couldn't find arena {s}\n", .{ program, name });
            return 1;
        }
        try report.stamp();
        try err.print("{s}: did not find arena\n", .{name});
    }
    return 0;
}

test "arena trailer distinguishes unsealed, verified and corrupt input" {
    const t = std.testing;
    var bytes: [1536]u8 = @splat(0);
    mem.writeInt(u32, bytes[0..4], head_magic, .big);
    mem.writeInt(u32, bytes[4..8], 4, .big);
    @memcpy(bytes[8..12], "name");
    mem.writeInt(u32, bytes[72..76], 512, .big);
    mem.writeInt(u64, bytes[76..84], bytes.len, .big);
    mem.writeInt(u32, bytes[1024..1028], tail_magic, .big);
    @memcpy(bytes[1028..1036], bytes[4..12]);
    var in = Io.Reader.fixed(&bytes);
    try t.expect(!(try verify(t.io, t.allocator, &in, 512, 0)).verified);
    @memcpy(bytes[bytes.len - 20 ..], &vt.score(&bytes));
    in = .fixed(&bytes);
    try t.expect((try verify(t.io, t.allocator, &in, 211, 0)).verified);
    bytes[550] = 7;
    in = .fixed(&bytes);
    try t.expectError(error.ScoreMismatch, verify(t.io, t.allocator, &in, 512, 0));
}

// srv/unittoull.c uses strtoul with base zero. Its T branch leaves
// the suffix unconsumed, so the final trailing-text check rejects it.
pub fn units(raw: Str) !u64 {
    const n = @import("strtol.zig").number(raw, false);
    if (n.value == std.math.maxInt(u64)) return error.BadSize;
    if (n.rest.len == 0) return n.value;
    if (n.rest.len != 1) return error.BadSize;
    const shift: u6 = switch (std.ascii.toLower(n.rest[0])) {
        'k' => 10,
        'm' => 20,
        'g' => 30,
        else => return error.BadSize,
    };
    return std.math.shlExact(u64, n.value, shift) catch error.BadSize;
}

test "Venti command sizes use C base zero and consume the suffix" {
    const t = std.testing;
    try t.expectEqual(8192, try units("010K"));
    try t.expectEqual(16384, try units(" +0x10k"));
    try t.expectEqual(0, try units(""));
    for ([_]Str{ "08", "1_024", "0b10", "1T", "1KB", "18446744073709551615" }) |bad|
        try t.expectError(error.BadSize, units(bad));
}

// seterr logs errors with their class and timestamp before sysfatal
// repeats the message with the command and operation.
pub fn logFailure(io: Io, tz: ?Str, class: u8, program: Str, action: Str, message: Str) u8 {
    var buf: [256]u8 = undefined;
    var stderr = Io.File.stderr().writerStreaming(io, &buf);
    const r = Reporter{ .io = io, .tz = tz, .err = &stderr.interface, .verbose = 0 };
    r.stamp() catch return 1;
    r.err.print("err {d}: {s}\n{s}: {s}: {s}\n", .{ class, message, program, action, message }) catch return 1;
    r.err.flush() catch {};
    return 1;
}

pub fn invalidBlock(io: Io, tz: ?Str, program: Str, section: bool, size: u32) u8 {
    var buf: [80]u8 = undefined;
    const kind: Str = if (section) "bucket" else "block";
    const message = std.fmt.bufPrint(&buf, "illegal non-power-of-2 {s} size {d}\n", .{ kind, size }) catch unreachable;
    return logFailure(io, tz, 2, program, if (section) "can't initialize new index" else "can't initialize arena", message);
}

pub fn formatBlock(size: u64) !u32 {
    if (size > 65536) return error.BlockTooLarge;
    return @intCast(size);
}

pub const Layout = struct {
    block: u32 = 8192,
    arena: u64 = 512 * 1024 * 1024,
    version: u32 = 5,
    clear: bool = false,

    fn firstArena(l: Layout) u32 {
        return mem.alignForward(u32, blank + 512, l.block) + 512 * 1024;
    }

    pub fn format(l: Layout, io: Io, a: Alloc, file: Io.File, prefix: Str) !usize {
        const info = try file.stat(io);
        if (info.kind != .file) return error.ExpectedRegularFile;
        return l.formatPartition(a, .{ .io = io, .size = info.size, .source = .{ .file = file } }, prefix);
    }

    fn formatPartition(l: Layout, a: Alloc, disk: Disk, prefix: Str) !usize {
        const io = disk.io;
        if (!validSize(l.block) or l.arena < 1024 * 1024 or l.arena % l.block != 0) return error.BadArenaSize;
        if (prefix.len == 0 or prefix.len > 63) return error.BadName;
        for (prefix) |c| if (c <= 32 or c >= 127) return error.BadName;
        const total = mem.alignBackward(u64, disk.size, l.block);
        const tab = mem.alignForward(u32, blank + 512, l.block);
        const len = 512 * 1024;
        const first = l.firstArena();
        if (total < first + 1024 * 1024) return error.FileTooSmall;
        const available = total - first;
        const n = available / l.arena + @intFromBool(available % l.arena >= 1024 * 1024);
        if (n == 0 or n > 31 * 1024) return error.BadArenaCount;
        const mapping = try a.alloc(u8, len);
        defer a.free(mapping);
        @memset(mapping, 0);
        var map = Io.Writer.fixed(mapping);
        try map.print("{d}\n", .{n});
        // Validate every range and name before modifying the file.
        for (0..@as(usize, @intCast(n))) |i| {
            var name_buf: Name = undefined;
            const name = try std.fmt.bufPrint(&name_buf, "{s}{d}", .{ prefix, i });
            const lo = first + i * l.arena;
            const hi = if (i + 1 == n) total else lo + l.arena;
            try map.print("{s}\t{d}\t{d}\n", .{ name, lo, hi });
        }
        const block = try a.alloc(u8, l.block);
        defer a.free(block);
        if (l.clear) {
            @memset(block, 0);
            var pos: u64 = blank;
            while (pos < total) : (pos += l.block) try vp.write(disk, block, pos);
        }
        for (0..@as(usize, @intCast(n))) |i| {
            const lo = first + i * l.arena;
            const hi = if (i + 1 == n) total else lo + l.arena;
            @memset(block, 0);
            mem.writeInt(u32, block[0..4], head_magic, .big);
            mem.writeInt(u32, block[4..8], l.version, .big);
            _ = try std.fmt.bufPrint(block[8..72], "{s}{d}", .{ prefix, i });
            mem.writeInt(u32, block[72..76], l.block, .big);
            mem.writeInt(u64, block[76..84], hi - lo, .big);
            var magic: u32 = old_clump_magic;
            if (l.version == 5) {
                while (magic == old_clump_magic or magic == 0) io.random(mem.asBytes(&magic));
                mem.writeInt(u32, block[84..88], magic, .big);
            }
            try vp.write(disk, block, lo);
            mem.writeInt(u32, block[0..4], tail_magic, .big);
            @memset(block[72..], 0);
            if (l.version == 5) mem.writeInt(u32, block[88..92], magic, .big);
            try vp.write(disk, block, hi - l.block);
            @memset(block, 0);
            try vp.write(disk, block, lo + l.block);
        }
        try vp.write(disk, mapping, tab);
        @memset(block, 0);
        mem.writeInt(u32, block[0..4], part_magic, .big);
        mem.writeInt(u32, block[4..8], 3, .big);
        mem.writeInt(u32, block[8..12], l.block, .big);
        mem.writeInt(u32, block[12..16], first, .big);
        try vp.write(disk, block[0..512], blank);
        try disk.source.file.sync(io);
        return @intCast(n);
    }
};

pub fn fmtArenas(io: Io, a: Alloc, tz: ?Str, program: Str, argv: []const [:0]const u8) !u8 {
    var args = argv;
    var layout = Layout{};
    var skip = false;
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        const arg = args[0];
        args = args[1..];
        if (mem.eql(u8, arg, "--")) break;
        for (arg[1..], 2..) |flag, end| switch (flag) {
            // settrace is a no-op in the reference.
            'D' => {
                _ = try @import("services.zig").value(arg[end..], &args);
                break;
            },
            '4' => layout.version = 4,
            'Z' => skip = true,
            'a', 'b' => {
                const size = units(try @import("services.zig").value(arg[end..], &args)) catch return error.Usage;
                if (flag == 'a') layout.arena = size else layout.block = try formatBlock(size);
                break;
            },
            else => return error.Usage,
        };
    }
    if (args.len != 2) return error.Usage;
    layout.clear = layout.version == 4 and !skip;
    const disk = vp.locked(io, args[1], true) catch |err| return vp.report(io, program, "can't open partition", args[1], err);
    defer disk.close();
    if (layout.clear) std.debug.print("clearing {s}\n", .{args[1]});
    if (!std.math.isPowerOfTwo(layout.block)) return invalidBlock(io, tz, program, false, layout.block);
    const n = try layout.formatPartition(a, disk, args[0]);
    const available = mem.alignBackward(u64, disk.size, layout.block) - layout.firstArena();
    _ = @import("format.zig").fprint(io, .stderr(), "fmtarenas %s: %,d arenas, %,lld bytes storage, %,d bytes for index map\n", &.{
        .{ .str = args[1] }, .{ .uint = n }, .{ .uint = available }, .{ .uint = 512 * 1024 },
    }) catch {};
    return 0;
}

test "formatting a temporary partition preserves the leading reserved area" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const f = try tmp.dir.createFile(t.io, "arenas", .{ .read = true });
    defer f.close(t.io);
    try f.setLength(t.io, 4 * 1024 * 1024);
    try f.writePositionalAll(t.io, "reserved", 0);
    const layout = Layout{ .version = 4, .clear = true, .arena = 2 * 1024 * 1024 };
    try t.expectEqual(2, try layout.format(t.io, t.allocator, f, "test"));
    const d = Disk{ .io = t.io, .size = 4 * 1024 * 1024, .source = .{ .file = f } };
    var leading: [8]u8 = undefined;
    try d.read(0, &leading);
    try t.expectEqualStrings("reserved", &leading);
    const part = try Partition.open(t.allocator, d);
    defer part.deinit(t.allocator);
    try t.expectEqualStrings("test1", text(&part.arenas[1].head.name));
}

pub const Clump = struct {
    pub const size = 38;
    kind: u8,
    stored: u16,
    length: u16,
    score: vt.Score,
    encoding: u8,
    creator: u32,
    time: u32,

    pub fn unpack(magic: u32, b: Str) !Clump {
        if (b.len < size or u32at(b, 0) != magic) return error.BadClumpMagic;
        const c = Clump{ .kind = vt.fromDisk(b[4]), .stored = mem.readInt(u16, b[5..7], .big), .length = mem.readInt(u16, b[7..9], .big), .score = b[9..29].*, .encoding = b[29], .creator = u32at(b, 30), .time = u32at(b, 34) };
        switch (c.encoding) {
            1 => if (c.stored != c.length) return error.BadClumpLength,
            2 => if (c.stored >= c.length) return error.BadClumpLength,
            else => return error.BadClumpEncoding,
        }
        return c;
    }

    pub fn at(arena: *const Arena, offset: u64) !?Clump {
        const end = arena.head.size - 2 * arena.head.blocksize;
        if (offset > end or end - offset < 4) return error.BadClumpOffset;
        var b: [size]u8 = undefined;
        try arena.disk.read(arena.head.blocksize + offset, &b);
        if (u32at(&b, 0) == 0) return null;
        if (end - offset < size) return error.BadClumpOffset;
        const clump = try unpack(arena.head.magic, &b);
        if (clump.stored > end - offset - size) return error.BadClumpLength;
        return clump;
    }

    pub fn read(c: Clump, a: Alloc, arena: *const Arena, offset: u64, buf: []u8) !Str {
        if (c.kind == vt.corrupt) return error.BadClumpType;
        if (buf.len < c.length) return error.BlockTooLarge;
        const bytes = buf[0..c.length];
        const pos = try std.math.add(u64, offset, arena.head.blocksize + size);
        if (c.encoding == 1) try arena.disk.read(pos, bytes) else {
            const raw = try a.alloc(u8, c.stored);
            defer a.free(raw);
            try arena.disk.read(pos, raw);
            try @import("whack.zig").decode(raw, bytes);
        }
        if (!mem.eql(u8, &vt.score(bytes), &c.score)) return error.ScoreMismatch;
        return bytes;
    }
};

pub fn printArena(io: Io, a: Alloc, argv: []const [:0]const u8, out: *Io.Writer) !u8 {
    var args = argv;
    var start: u64 = 0;
    if (args.len > 0 and mem.startsWith(u8, args[0], "-o")) {
        const arg = args[0];
        args = args[1..];
        start = try std.fmt.parseInt(u64, try @import("services.zig").value(arg[2..], &args), 0);
    }
    if (args.len < 1 or args.len > 2) return error.Usage;
    var off: u64 = if (args.len == 2) try std.fmt.parseInt(u64, args[1], 0) else 0;
    const disk = try @import("ventipart.zig").open(io, args[0]);
    defer disk.close();
    var b: [88]u8 = undefined;
    try disk.read(start, &b);
    const h = try Head.unpack(&b);
    const arena = try Arena.open(try disk.part(start, h.size), a);
    try out.print("# arena head version={d} name={s} blocksize={d} size={d} clumpmagic=0x{x:0>8}\n", .{ h.version, text(&h.name), h.blocksize, h.size, h.magic });
    const buf = try a.alloc(u8, 65535);
    defer a.free(buf);
    while (try Clump.at(&arena, off)) |clump| {
        _ = try clump.read(a, &arena, off, buf);
        try out.print("{d:>22} {x} {d:>3} {d:>5}\n", .{ off, &clump.score, clump.kind, clump.length });
        off += Clump.size + @as(u64, clump.stored);
    }
    try out.print("end offset {d}\n", .{off});
    return 0;
}

/// Clump directory blocks grow backwards from the arena trailer. Records
/// within each block are in append order, with padding at the end.
pub const Directory = struct {
    arena: *const Arena,
    buffer: []u8,
    index: u32 = 0,
    offset: u64 = 0,

    pub const Record = struct {
        number: u32,
        offset: u64,
        kind: u8,
        stored: u16,
        length: u16,
        score: vt.Score,
    };

    pub fn next(d: *Directory) !?Record {
        const a = d.arena;
        const bs = a.head.blocksize;
        if (d.buffer.len < bs) return error.ShortBuffer;
        if (d.index >= a.tail.current.clumps) return null;
        const per = bs / 25;
        const i = d.index % per;
        if (i == 0) {
            const end = (@as(u64, d.index / per) + 2) * bs;
            if (end > a.head.size - bs or a.tail.current.used + 4 > a.head.size - bs - end) return error.BadDirectory;
            try a.disk.read(a.head.size - end, d.buffer[0..bs]);
        }
        const b = d.buffer[i * 25 ..][0..25];
        const rec = Record{ .number = d.index, .offset = d.offset, .kind = vt.fromDisk(b[0]), .stored = mem.readInt(u16, b[1..3], .big), .length = mem.readInt(u16, b[3..5], .big), .score = b[5..25].* };
        d.offset += Clump.size + @as(u64, rec.stored);
        d.index += 1;
        return rec;
    }
};

/// Verify the reverse directory against the log, including the score of
/// each expanded block. An uncommitted tail is reported without repairing it.
pub fn check(a: Alloc, arena: *const Arena) !void {
    const buf = try a.alloc(u8, arena.head.blocksize);
    defer a.free(buf);
    const data = try a.alloc(u8, 65535);
    defer a.free(data);
    var dir = Directory{ .arena = arena, .buffer = buf };
    var compressed: u32 = 0;
    var uncompressed: u64 = 0;
    while (try dir.next()) |rec| {
        const clump = try Clump.at(arena, rec.offset) orelse return error.TruncatedArena;
        if (rec.kind != clump.kind or rec.length != clump.length or rec.stored != clump.stored or !mem.eql(u8, &rec.score, &clump.score)) return error.BadDirectory;
        _ = try clump.read(a, arena, rec.offset, data);
        if (clump.encoding == 2) compressed += 1;
        uncompressed += clump.length;
    }
    const stats = arena.tail.current;
    if (dir.offset != stats.used or compressed != stats.compressed or uncompressed != stats.uncompressed) return error.BadArenaStats;
    if (try Clump.at(arena, dir.offset) != null) return error.UncommittedClump;
}

test "Venti reverse directory skips block padding" {
    const t = std.testing;
    var bytes: [4096]u8 = @splat(0);
    for (0..21) |i| {
        const start = bytes.len - (i / 20 + 2) * 512 + i % 20 * 25;
        bytes[start] = 13;
        bytes[start + 2] = 3;
        bytes[start + 4] = 3;
        bytes[start + 5] = @intCast(i);
    }
    const stats = Stats{ .clumps = 21, .used = 21 * 41, .compressed = 0, .uncompressed = 63, .sealed = false };
    const arena = Arena{ .disk = Disk.memory(t.io, &bytes), .head = .{ .version = 5, .blocksize = 512, .name = @splat(0), .size = bytes.len, .magic = 0 }, .tail = .{ .current = stats, .disk = stats, .created = 0, .modified = 0, .score = @splat(0) } };
    var buf: [512]u8 = undefined;
    var d = Directory{ .arena = &arena, .buffer = &buf };
    for (0..21) |i| {
        const rec = (try d.next()).?;
        try t.expectEqual(i, rec.score[0]);
        try t.expectEqual(41 * i, rec.offset);
    }
    try t.expect(try d.next() == null);
}
