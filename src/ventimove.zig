// Move verified Venti clumps to a server, or mirror a partition between
// regular files. Positional IO keeps the arena geometry explicit.
const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const Alloc = std.mem.Allocator;
const Args = []const [:0]const u8;
const vt = @import("venti.zig");
const va = @import("ventiarena.zig");
const Disk = @import("diskfs.zig").Disk;
fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}
fn parse(s: Str) !u64 {
    return std.fmt.parseInt(u64, s, 0);
}

const Transfer = struct {
    a: Alloc,
    out: *Io.Writer,
    client: ?*vt.Client = null,
    verbose: bool = false,
    show_offset: bool = false,
    remaining: u64 = std.math.maxInt(u64),

    fn send(t: *Transfer, ar: *const va.Arena, start: u64) !void {
        const h = ar.head;
        if (start >= h.size - 2 * h.blocksize) return error.BadClumpOffset;
        std.debug.print("wrarena: copying {s} to venti\n", .{std.mem.sliceTo(&h.name, 0)});
        const buf = try t.a.alloc(u8, h.blocksize);
        defer t.a.free(buf);
        const data = try t.a.alloc(u8, 65535);
        defer t.a.free(data);
        var dir = va.Directory{ .arena = ar, .buffer = buf };
        while (t.remaining > 0) {
            const rec = try dir.next() orelse break;
            if (rec.offset < start or rec.kind == vt.corrupt) continue;
            const c = try va.Clump.at(ar, rec.offset) orelse return error.TruncatedArena;
            if (c.kind != rec.kind or c.length != rec.length or c.stored != rec.stored or !eq(&c.score, &rec.score)) return error.BadDirectory;
            const raw = try c.read(t.a, ar, rec.offset, data);
            if (t.client) |client| {
                const score = try client.write(c.kind, raw);
                if (t.verbose) try t.out.print("{x}\n", .{&score});
            }
            t.remaining -= 1;
        }
        if (t.show_offset) try t.out.print("end offset 0x{x}\n", .{@max(start, dir.offset)});
    }
};

pub fn writeArena(io: Io, a: Alloc, env: *const std.process.Environ.Map, argv: Args, out: *Io.Writer) !u8 {
    var args = argv;
    var transfer = Transfer{ .a = a, .out = out };
    var host = env.get("venti");
    var offset: u64 = 0;
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        const arg = args[0];
        args = args[1..];
        if (eq(arg, "--")) break;
        for (arg[1..], 2..) |flag, end| switch (flag) {
            'v' => transfer.verbose = true,
            'h', 'o', 'M' => {
                const value = try @import("services.zig").value(arg[end..], &args);
                switch (flag) {
                    'h' => host = value,
                    'M' => transfer.remaining = try parse(value),
                    else => {
                        offset = try parse(value);
                        transfer.show_offset = true;
                    },
                }
                break;
            },
            else => return error.Usage,
        };
    }
    if (args.len < 1 or args.len > 2) return error.Usage;
    const start = if (args.len == 2) try parse(args[1]) else 0;
    const disk = try Disk.open(io, .cwd(), args[0]);
    defer disk.close();
    var session: vt.Session = undefined;
    const dest = host orelse return error.NoVentiAddress;
    if (!eq(dest, "/dev/null")) {
        try session.connect(io, dest);
        transfer.client = &session.client;
    }
    defer if (transfer.client != null) session.close(io);
    var header: [88]u8 = undefined;
    try disk.read(offset, &header);
    if (std.mem.readInt(u32, header[0..4], .big) == va.head_magic) {
        const h = try va.Head.unpack(&header);
        const ar = try va.Arena.open(try disk.part(offset, h.size), a);
        try transfer.send(&ar, start);
    } else {
        if (offset != 0 or start != 0) return error.BadArenaHeader;
        const part = try va.Partition.open(a, disk);
        defer part.deinit(a);
        for (part.arenas) |*ar| {
            if (transfer.remaining == 0) break;
            try transfer.send(ar, 0);
        }
    }
    if (transfer.client) |client| try client.sync();
    return 0;
}

pub fn select(ranges: ?Str, mask: []bool) !void {
    @memset(mask, ranges == null);
    const text = ranges orelse return;
    if (eq(text, "none")) return;
    var parts = std.mem.splitScalar(u8, text, ',');
    while (parts.next()) |part| {
        if (part.len == 0 or mask.len == 0) return error.BadRange;
        const pair = std.mem.cutScalar(u8, part, '-');
        const lo = if (part[0] == '-') 0 else try parse(if (pair) |p| p[0] else part);
        const hi = if (pair) |p| if (p[1].len == 0) mask.len - 1 else try parse(p[1]) else lo;
        if (lo > hi or hi >= mask.len) return error.BadRange;
        @memset(mask[@intCast(lo)..@intCast(hi + 1)], true);
    }
}

pub fn verify(io: Io, a: Alloc, ar: *const va.Arena) !void {
    if (ar.tail.current.sealed) {
        var rb: [8192]u8 = undefined;
        var reader = ar.disk.source.file.reader(io, &rb);
        try reader.seekTo(ar.disk.offset);
        const check = try va.verify(io, a, &reader.interface, 256 * 1024, 0);
        if (!check.verified) return error.Unsealed;
    } else try va.check(a, ar);
}

pub fn locked(io: Io, path: Str, writable: bool) !Disk {
    const f = try Io.Dir.cwd().openFile(io, path, .{ .mode = if (writable) .read_write else .read_only, .lock = if (writable) .exclusive else .shared, .lock_nonblocking = true, .follow_symlinks = false });
    errdefer f.close(io);
    const stat = try f.stat(io);
    if (stat.kind != .file) return error.ExpectedRegularFile;
    return .{ .io = io, .source = .{ .file = f }, .size = stat.size, .owned = true };
}

pub fn mirror(io: Io, a: Alloc, argv: Args) !u8 {
    var args = argv;
    var verbose = false;
    var force = false;
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        const arg = args[0];
        args = args[1..];
        if (eq(arg, "--")) break;
        for (arg[1..]) |f| switch (f) {
            'v' => verbose = true,
            'F' => force = true,
            else => return error.Usage,
        };
    }
    if (args.len < 2 or args.len > 3) return error.Usage;
    const src = try locked(io, args[0], false);
    defer src.close();
    const dst = try locked(io, args[1], true);
    defer dst.close();
    const source = try va.Partition.open(a, src);
    defer source.deinit(a);
    const dest = try va.Partition.open(a, dst);
    defer dest.deinit(a);
    if (source.arenas.len != dest.arenas.len) return error.GeometryMismatch;
    const selected = try a.alloc(bool, source.arenas.len);
    defer a.free(selected);
    try select(if (args.len == 3) args[2] else null, selected);
    // Reject mismatched partitions and bad input before any destination IO.
    for (source.arenas, dest.arenas, selected) |*s, *d, *take| {
        if (s.head.version != d.head.version or s.head.blocksize != d.head.blocksize or s.head.size != d.head.size or !eq(std.mem.sliceTo(&s.head.name, 0), std.mem.sliceTo(&d.head.name, 0))) return error.GeometryMismatch;
        if (!take.*) continue;
        if (!force) {
            if (d.tail.current.sealed) {
                if (!s.tail.current.sealed or !eq(&s.tail.score, &d.tail.score)) return error.SealedDestination;
                try verify(io, a, d);
                take.* = false;
                continue;
            }
            if (d.tail.current.used > s.tail.current.used) return error.DestinationAhead;
        }
        try verify(io, a, s);
    }
    const buf = try a.alloc(u8, 256 * 1024);
    defer a.free(buf);
    for (source.arenas, dest.arenas, selected) |*s, *d, take| {
        if (!take) continue;
        if (verbose) std.debug.print("mirroring {s}\n", .{std.mem.sliceTo(&s.head.name, 0)});
        var pos: u64 = 0;
        const file = dst.source.file;
        const trailer = s.head.size - s.head.blocksize;
        while (pos < trailer) {
            const n = @min(buf.len, trailer - pos);
            try s.disk.read(pos, buf[0..n]);
            try file.writePositionalAll(io, buf[0..n], d.disk.offset + pos);
            pos += n;
        }
        try file.sync(io);
        const tail = buf[0..s.head.blocksize];
        try s.disk.read(trailer, tail);
        try file.writePositionalAll(io, tail, d.disk.offset + trailer);
        try file.sync(io);
        const copy = try va.Arena.open(d.disk, a);
        try verify(io, a, &copy);
    }
    return 0;
}

test "mirror ranges include both endpoints and accept omitted bounds" {
    const t = std.testing;
    var flags: [7]bool = undefined;
    try select("-1,3,5-", &flags);
    try t.expectEqual([_]bool{ true, true, false, true, false, true, true }, flags);
    try select("none", &flags);
    try t.expect(std.mem.allEqual(bool, &flags, false));
    try t.expectError(error.BadRange, select("3-2", &flags));
    try t.expectError(error.BadRange, select("0-7", &flags));
}
