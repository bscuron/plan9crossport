const std = @import("std");
const Io = std.Io;
const meta = @import("metadata.zig");
const Str = []const u8;
const Args = []const [:0]const u8;

const Entry = struct {
    path: Str,
    prefix: ?Str,
    name: Str,
    info: Io.File.Stat,
    index: usize,
    stamp: u32,
    version: u32,
    user: Str = "none",
    group: Str = "none",

    fn size(e: Entry) u64 {
        return (e.info.size +| 1023) / 1024;
    }

    fn permissions(e: Entry) [11]u8 {
        var mode = "-----------".*;
        mode[0] = switch (e.info.kind) {
            .directory => 'd',
            .block_device, .character_device => 'D',
            .named_pipe => 'P',
            .unix_domain_socket => 'S',
            else => '-',
        };
        if (e.info.kind == .sym_link) mode[1] = 'L';
        const bits: u32 = if (@import("builtin").os.tag == .windows)
            (if (e.info.kind == .directory) @as(u32, 0o777) else 0o666)
        else
            e.info.permissions.toMode();
        for ("rwxrwxrwx", 0..) |c, i| {
            if (bits & (@as(u32, 256) >> @intCast(i)) != 0) mode[i + 2] = c;
        }
        return mode;
    }
};

fn digits(n: u64) usize {
    return if (n == 0) 1 else std.math.log10_int(n) + 1;
}

pub fn account(alloc: std.mem.Allocator, db: Str, id: u32) !Str {
    var lines = std.mem.tokenizeScalar(u8, db, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.splitScalar(u8, line, ':');
        const name = fields.next() orelse continue;
        _ = fields.next();
        const num = std.fmt.parseInt(u32, fields.next() orelse continue, 10) catch continue;
        if (num == id) return name;
    }
    return std.fmt.allocPrint(alloc, "{d}", .{id});
}

const Listing = struct {
    alloc: std.mem.Allocator,
    out: *Io.Writer,
    flags: [256]bool = @splat(false),
    entries: std.ArrayList(Entry) = .empty,
    now: i64 = 0,
    zone: Str = "",
    passwd: Str = "",
    groups: Str = "",
    sizes: usize = 0,
    versions: usize = 0,
    users: usize = 0,
    lengths: usize = 0,

    fn add(l: *Listing, path: Str, prefix: ?Str, name: Str, info: Io.File.Stat) !void {
        var entry: Entry = .{ .path = path, .prefix = prefix, .name = name, .info = info, .index = l.entries.items.len, .stamp = meta.seconds(info, l.flags['u']), .version = meta.seconds(info, false) +% @as(u32, @truncate(@as(u64, @bitCast(info.ctime.toSeconds())))) };
        if (l.flags['l'] or l.flags['q']) {
            if (meta.owner(path)) |owner| {
                if (owner.generation != 0) entry.version = owner.generation;
                if (l.flags['l']) {
                    entry.user = try account(l.alloc, l.passwd, owner.uid);
                    entry.group = try account(l.alloc, l.groups, owner.gid);
                }
            }
        }
        l.sizes = @max(l.sizes, digits(entry.size()));
        l.versions = @max(l.versions, digits(entry.version));
        l.users = @max(l.users, entry.user.len);
        l.lengths = @max(l.lengths, entry.group.len + digits(info.size));
        try l.entries.append(l.alloc, entry);
    }

    fn less(l: *Listing, a: Entry, b: Entry) bool {
        var order: std.math.Order = .eq;
        if (l.flags['t']) {
            order = std.math.order(b.stamp, a.stamp);
        } else {
            order = std.mem.order(u8, a.prefix orelse a.name, b.prefix orelse b.name);
            if (order == .eq) {
                if (a.prefix != null and b.prefix != null) order = std.mem.order(u8, a.name, b.name) else order = std.math.order(@intFromBool(a.prefix != null), @intFromBool(b.prefix != null));
            }
        }
        if (order == .eq) order = std.math.order(a.index, b.index);
        return if (l.flags['r']) order == .gt else order == .lt;
    }

    fn flush(l: *Listing) !void {
        const out = l.out;
        const flags = &l.flags;
        if (!flags['n']) std.mem.sortUnstable(Entry, l.entries.items, l, less);
        for (l.entries.items) |e| {
            const dir = e.info.kind == .directory;
            const mode = e.permissions();
            if (flags['s']) {
                try out.splatByteAll(' ', l.sizes - digits(e.size()));
                try out.print("{d} ", .{e.size()});
            }
            if (flags['m']) try out.writeAll("[] ");
            if (flags['q']) {
                try out.print("({x:0>16} ", .{@as(@Int(.unsigned, @bitSizeOf(Io.File.INode)), @bitCast(e.info.inode))});
                try out.splatByteAll(' ', l.versions - digits(e.version));
                try out.print("{d} {s}) ", .{ e.version, if (dir) "80" else "00" });
            }
            if (flags['l']) {
                try out.print("{s} M 0 {s}", .{ mode, e.user });
                try out.splatByteAll(' ', l.users + 1 - e.user.len);
                try out.writeAll(e.group);
                try out.splatByteAll(' ', l.lengths + 1 - e.group.len - digits(e.info.size));
                try out.print("{d} ", .{e.info.size});
                try @import("calendar.zig").fileTime(out, l.zone, l.now, e.stamp);
                try out.writeByte(' ');
            }
            const display = if (flags['p']) e.name else e.path;
            if (flags['Q']) try out.writeAll(display) else try @import("flags.zig").quote(out, display);
            if (flags['F']) {
                if (dir) try out.writeByte('/') else if (std.mem.findScalar(u8, &mode, 'x') != null) try out.writeByte('*');
            }
            try out.writeByte('\n');
        }
        l.entries.clearRetainingCapacity();
        try out.flush();
    }

    fn list(l: *Listing, io: Io, raw: Str, explicit: bool) !void {
        var path = raw;
        while (path.len > 1 and path[path.len - 1] == '/') path = path[0 .. path.len - 1];
        const cwd = Io.Dir.cwd();
        const stat = try meta.stat(io, cwd, path);
        if (stat.kind != .directory or l.flags['d']) {
            if (std.mem.cutScalarLast(u8, path, '/')) |parts| return l.add(path, parts[0], parts[1], stat);
            return l.add(path, null, path, stat);
        }
        try l.flush();
        const dir = try cwd.openDir(io, path, .{ .iterate = true });
        defer dir.close(io);
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            const info = meta.stat(io, dir, entry.name) catch continue;
            const name = try l.alloc.dupe(u8, entry.name);
            const full = if (!explicit) name else try std.fmt.allocPrint(l.alloc, "{s}/{s}", .{ if (std.mem.eql(u8, path, "/")) "" else path, name });
            try l.add(full, if (explicit) path else null, name, info);
        }
        try l.flush();
    }
};

pub fn run(io: Io, alloc: std.mem.Allocator, tz: ?Str, argv: Args, out: *Io.Writer) !u8 {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var l: Listing = .{ .alloc = arena.allocator(), .out = out };
    var args = argv;
    while (args.len != 0 and args[0].len > 1 and args[0][0] == '-') {
        const arg = args[0];
        args = args[1..];
        if (std.mem.eql(u8, arg, "--")) break;
        for (arg[1..]) |flag| {
            if (std.mem.findScalar(u8, "dlmnpqrstuFQ", flag) == null) {
                std.debug.print("usage: ls [-dlmnpqrstuFQ] [file ...]\n", .{});
                return 1;
            }
            l.flags[flag] = true;
        }
    }
    if (l.flags['l']) {
        l.now = Io.Timestamp.now(io, .real).toSeconds();
        const cwd = Io.Dir.cwd();
        l.zone = cwd.readFileAlloc(io, tz orelse "/etc/localtime", l.alloc, .limited(65536)) catch "";
        if (@import("builtin").os.tag != .windows) {
            l.passwd = cwd.readFileAlloc(io, "/etc/passwd", l.alloc, .limited(1 << 24)) catch "";
            l.groups = cwd.readFileAlloc(io, "/etc/group", l.alloc, .limited(1 << 24)) catch "";
        }
    }
    var status: u8 = 0;
    const explicit = args.len != 0;
    if (!explicit) args = &.{"."};
    for (args) |path| l.list(io, path, explicit) catch |err| {
        std.debug.print("ls: {s}: {s}\n", .{ path, meta.errorText(err) });
        status = 1;
    };
    try l.flush();
    return status;
}
