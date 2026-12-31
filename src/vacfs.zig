// VAC namespace service. Catalog metadata is immutable once posted. Reads
// share one Venti connection and reuse the most recent file's pointer path.
const std = @import("std");
const Io = std.Io;
const Alloc = std.mem.Allocator;
const Str = []const u8;
const vac = @import("vac.zig");
const vt = @import("venti.zig");
const fs = @import("ramfs.zig");
const Disk = @import("diskfs.zig").Disk;

pub fn imageEntry(a: Alloc, parent: usize, d: vac.Dir, offset: u64, length: u64) !fs.ImageEntry {
    var mode = d.mode & 0o777;
    if (d.isDir()) mode |= 0x80000000;
    if (d.mode & (1 << 12) != 0) mode |= 0x40000000;
    if (d.mode & (1 << 13) != 0) mode |= 0x20000000;
    if (d.mode & vac.symlink != 0) mode |= 0x02000000;
    if (d.mode & (1 << 21) != 0) mode |= 0x00800000;
    if (d.mode & (1 << 22) != 0) mode |= 0x00200000;

    return fs.ImageEntry{ .parent = parent, .offset = 0, .stat = .{
        .name = try a.dupe(u8, d.name),
        .uid = try a.dupe(u8, d.uid),
        .gid = try a.dupe(u8, d.gid),
        .muid = try a.dupe(u8, d.mid),
        .mode = mode,
        .atime = d.atime,
        .mtime = d.mtime,
        .qid = .{ .kind = @intCast(mode >> 24), .path = try std.math.add(u64, offset, d.qid), .version = d.mcount },
        .length = if (d.isDir()) 0 else length,
    } };
}

const Source = struct {
    host: *Catalog,
    entry: vt.Entry,

    fn read(raw: *anyopaque, offset: u64, buf: []u8) !void {
        const src: *Source = @ptrCast(@alignCast(raw));
        const h = src.host;
        try h.lock.lock(h.io);
        defer h.lock.unlock(h.io);
        if (h.current != src) {
            h.clear();
            h.file = try vt.File.open(h.a, h.client, src.entry, vac.max_block);
            h.current = src;
        }
        if (try h.file.readAt(offset, buf) != buf.len) return error.EndOfStream;
    }
};

const Catalog = struct {
    io: Io,
    a: Alloc,
    arena: Alloc,
    client: *vt.Client,
    items: std.ArrayList(fs.ImageEntry) = .empty,
    lock: Io.Mutex = .init,
    current: ?*Source = null,
    file: vt.File = undefined,

    fn clear(h: *Catalog) void {
        if (h.current != null) h.file.close(h.a);
        h.current = null;
    }
    fn visit(h: *Catalog, parent: usize, dir: vac.Pair, base: u64, depth: u16) !void {
        if (depth > 256) return error.DirectoryTooDeep;
        var it = try vac.Iterator.init(h.a, h.client, dir);
        defer it.deinit();
        while (try it.next()) |item| {
            const d = item.dir;
            const offset = try std.math.add(u64, base, d.qidoffset);
            var entry = try imageEntry(h.arena, parent, d, offset, item.data.size);
            if (!d.isDir()) {
                const src = try h.arena.create(Source);
                src.* = .{ .host = h, .entry = item.data };
                entry.reader = .{ .context = src, .read = Source.read };
            }
            const idx = h.items.items.len;
            try h.items.append(h.a, entry);
            if (item.children) |children| try h.visit(idx, children, offset, depth + 1);
        }
    }
};

pub fn run(io: Io, a: Alloc, user: Str, env: *const std.process.Environ.Map, argv: []const [:0]const u8, out: *Io.Writer) !u8 {
    var args = argv;
    var host = env.get("venti");
    var service: ?Str = null;
    var stdio = false;
    var debug = false;
    var trace = false;
    var permissions = true;
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        const arg = args[0];
        args = args[1..];
        if (std.mem.eql(u8, arg, "--")) break;
        for (arg[1..], 2..) |flag, end| switch (flag) {
            's' => service = "vacfs",
            'd' => debug = true,
            'i' => stdio = true,
            'p' => permissions = false,
            'V' => trace = true,
            'h', 'S' => {
                const value = try @import("services.zig").value(arg[end..], &args);
                if (flag == 'h') host = value else service = value;
                break;
            },
            'm' => return error.MountUnsupported,
            else => return error.Usage,
        };
    }
    if (args.len != 1) return error.Usage;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    if (!stdio and service == null) {
        var base = std.fs.path.basename(args[0]);
        if (std.mem.endsWith(u8, base, ".vac")) base = base[0 .. base.len - 4];
        service = try std.fmt.allocPrint(alloc, "vacfs.{s}", .{base});
    }
    const link = try @import("vaccmd.zig").archiveScore(io, args[0]);
    var session: vt.Session = undefined;
    try session.connect(io, host orelse return error.NoVentiAddress);
    defer session.close(io);
    session.client.debug = trace;
    var h = Catalog{ .io = io, .a = a, .arena = alloc, .client = &session.client };
    defer h.items.deinit(a);
    defer h.clear();
    const root = try vac.Pair.open(h.client, link);
    try h.items.append(a, .{ .parent = 0, .offset = 0, .stat = .{ .name = "/", .uid = "vac", .gid = "vac", .mode = 0x80000000 | 0o777, .qid = .{ .kind = 0x80 } } });
    try h.visit(0, root, 0, 0);
    const image = fs.Image{ .allocator = a, .disk = Disk.memory(io, ""), .entries = h.items.items, .debug = debug, .name = "vacfs", .enforce_permissions = permissions, .preserve_qids = true };
    try image.serve(user, env, if (stdio) null else service, out);
    return 0;
}
