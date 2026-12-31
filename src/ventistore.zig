// A foreground Venti service backed by Plan 9 arena partitions. Rebuild
// the lookup table from the clump log when opening a partition.
const std = @import("std");
const Io = std.Io;
const Alloc = std.mem.Allocator;
const Str = []const u8;
const vt = @import("venti.zig");
const va = @import("ventiarena.zig");
const Disk = @import("diskfs.zig").Disk;
const Score = vt.Score;

const Location = struct { arena: *va.Arena, offset: u64 };
const Key = struct { score: Score, kind: u8 };
const Volume = struct { file: Io.File, part: va.Partition };
const Store = struct {
    io: Io,
    a: Alloc,
    verbose: bool = false,
    volumes: std.ArrayList(Volume) = .empty,
    index: std.AutoHashMapUnmanaged(Key, Location) = .empty,
    lock: Io.Mutex = .init,

    fn deinit(s: *Store) void {
        s.index.deinit(s.a);
        for (s.volumes.items) |vol| {
            vol.part.deinit(s.a);
            vol.file.close(s.io);
        }
        s.volumes.deinit(s.a);
    }

    fn load(s: *Store, path: Str) !void {
        const file = try Io.Dir.cwd().openFile(s.io, path, .{ .lock = .shared, .lock_nonblocking = true });
        errdefer file.close(s.io);
        const info = try file.stat(s.io);
        if (info.kind != .file) return error.ExpectedRegularFile;
        const disk = Disk{ .io = s.io, .source = .{ .file = file }, .size = info.size };
        const part = try va.Partition.open(s.a, disk);
        errdefer part.deinit(s.a);
        for (part.arenas) |*arena| {
            const stats = arena.tail.current;
            var pos: u64 = 0;
            for (0..stats.clumps) |_| {
                const c = try va.Clump.at(arena, pos) orelse return error.TruncatedArena;
                if (c.kind != vt.corrupt) try s.index.put(s.a, .{ .kind = vt.toDisk(c.kind), .score = c.score }, .{ .arena = arena, .offset = pos });
                pos += va.Clump.size + @as(u64, c.stored);
            }
            if (pos != stats.used) return error.BadArenaStats;
        }
        try s.volumes.append(s.a, .{ .file = file, .part = part });
    }

    pub fn read(s: *Store, link: Score, kind: u8, buf: []u8) !Str {
        if (std.mem.eql(u8, &link, &vt.empty)) return buf[0..0];
        try s.lock.lock(s.io);
        defer s.lock.unlock(s.io);
        const loc = s.index.get(.{ .kind = vt.toDisk(kind), .score = link }) orelse return error.NotFound;
        const c = try va.Clump.at(loc.arena, loc.offset) orelse return error.MissingBlock;
        if (vt.toDisk(c.kind) != vt.toDisk(kind) or !std.mem.eql(u8, &link, &c.score)) return error.WrongBlock;
        return c.read(s.a, loc.arena, loc.offset, buf);
    }

    pub fn write(_: *Store, _: u8, _: Str) !Score {
        return error.ReadOnly;
    }
    pub fn sync(_: *Store) !void {}
    fn session(s: *Store, in: *Io.Reader, out: *Io.Writer) !void {
        try @import("ventisrv.zig").serve(s.a, in, out, s, 65535, s.verbose);
    }
};

fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}

pub fn run(io: Io, a: Alloc, argv: []const [:0]const u8) !u8 {
    var args = argv;
    var config: Str = "venti.conf";
    var address: ?Str = null;
    var readonly = false;
    var store = Store{ .io = io, .a = a };
    defer store.deinit();
    while (args.len > 0) {
        const arg = args[0];
        args = args[1..];
        if (arg.len < 2 or arg[0] != '-') return error.Usage;
        for (arg[1..], 2..) |flag, end| switch (flag) {
            's' => {},
            'd' => store.verbose = true,
            'r' => readonly = true,
            'c', 'a' => {
                const v = try @import("services.zig").value(arg[end..], &args);
                if (flag == 'c') config = v else address = v;
                break;
            },
            else => return error.Usage,
        };
    }
    if (!readonly) return error.ReadOnlyRequired;
    const bytes = try Io.Dir.cwd().readFileAlloc(io, config, a, .limited(1024 * 1024));
    defer a.free(bytes);
    var lines = std.mem.tokenizeScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.tokenizeAny(u8, line, " \t\r");
        const key = fields.next() orelse continue;
        if (key[0] == '#') continue;
        if (eq(key, "queuewrites")) continue;
        const v = fields.next() orelse return error.BadConfig;
        if (eq(key, "arenas")) try store.load(v) else if (eq(key, "addr")) {
            if (address == null) address = v;
        } else if (!eq(key, "isect") and !eq(key, "index") and !eq(key, "bloom") and !eq(key, "mem") and !eq(key, "bcmem") and !eq(key, "icmem") and !eq(key, "httpaddr") and !eq(key, "webroot")) return error.BadConfig;
    }
    if (store.volumes.items.len == 0) return error.MissingArenas;
    var listener = try @import("post9p.zig").Listener.init(io, a, address orelse "tcp!*!venti");
    defer listener.deinit(io);
    try listener.run(io, &store, Store.session);
    return 0;
}
