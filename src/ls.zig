const std = @import("std");
const Io = std.Io;
const windows = @import("builtin").os.tag == .windows;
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
    readonly: bool = false,
    user: Str = "none",
    group: Str = "none",

    fn size(e: Entry) u64 {
        return (e.info.size +| 1023) / 1024;
    }

    fn permissions(e: Entry) [11]u8 {
        return @import("ninep.zig").dirmodefmt(meta.dirMode(e.name, e.info, e.readonly));
    }
};

fn digits(n: u64) usize {
    return if (n == 0) 1 else std.math.log10_int(n) + 1;
}

pub fn accountName(db: Str, id: u32) ?Str {
    var lines = std.mem.tokenizeScalar(u8, db, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.splitScalar(u8, line, ':');
        const name = fields.next() orelse continue;
        _ = fields.next();
        const num = std.fmt.parseInt(u32, fields.next() orelse continue, 10) catch continue;
        if (num == id) return name;
    }
    return null;
}

pub fn account(alloc: std.mem.Allocator, db: Str, id: u32) !Str {
    return accountName(db, id) orelse std.fmt.allocPrint(alloc, "{d}", .{id});
}

// Keep names for this invocation only. The reentrant libc calls include
// platform directory services and do not expose static libc buffers.
pub const Names = struct {
    files: Str = "",
    by_id: std.AutoHashMapUnmanaged(u32, Str) = .empty,

    pub const native = @import("builtin").link_libc and std.c.passwd != void and std.c.group != void;

    pub fn init(io: Io, alloc: std.mem.Allocator, comptime group: bool) Names {
        if (windows or native) return .{};
        return .{ .files = Io.Dir.cwd().readFileAlloc(io, if (group) "/etc/group" else "/etc/passwd", alloc, .limited(1 << 24)) catch "" };
    }

    pub fn resolve(names: *Names, alloc: std.mem.Allocator, id: u32, comptime group: bool) !Str {
        if (names.by_id.get(id)) |name| return name;
        const name = if (native) try systemName(alloc, id, group) else try account(alloc, names.files, id);
        try names.by_id.put(alloc, id, name);
        return name;
    }

    pub fn systemLookup(buffer: *[16384]u8, id: u32, comptime group: bool) ?Str {
        const Record = if (group) std.c.group else std.c.passwd;
        const lookup = if (group) std.c.getgrgid_r else std.c.getpwuid_r;
        var record: Record = undefined;
        var result: ?*Record = null;
        if (lookup(id, &record, buffer, buffer.len, &result) == 0 and result != null) {
            if (record.name) |name| return std.mem.span(name);
        }
        return null;
    }

    fn systemName(alloc: std.mem.Allocator, id: u32, comptime group: bool) !Str {
        var buffer: [16384]u8 = undefined;
        if (systemLookup(&buffer, id, group)) |name| return alloc.dupe(u8, name);
        return std.fmt.allocPrint(alloc, "{d}", .{@as(i32, @bitCast(id))});
    }
};

pub fn realUid() ?u32 {
    return switch (@import("builtin").os.tag) {
        .linux => std.os.linux.getuid(),
        .openbsd, .netbsd, .freebsd, .dragonfly, .macos => std.c.getuid(),
        else => return null,
    };
}

// The native plan9port 9p client identifies the local account by uid.
// Keep ownership lookup identical to ls even in a libc-free Linux build.
pub fn localUser(io: Io, a: std.mem.Allocator) !?Str {
    const id = realUid() orelse return null;
    if (Names.native) return try Names.systemName(a, id, false);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    const db = Io.Dir.cwd().readFileAlloc(io, "/etc/passwd", scratch, .limited(4 * 1024 * 1024)) catch return null;
    return try a.dupe(u8, try account(scratch, db, id));
}

// Zig's Windows stat reports default_file for permissions. Query the native
// attributes and the two ownership fields only for long-format output.
pub const WindowsNames = struct {
    by_sid: std.StringHashMapUnmanaged(Str) = .empty,

    const Sid = *const anyopaque;
    extern "kernel32" fn LocalFree(*anyopaque) callconv(.winapi) ?*anyopaque;
    extern "advapi32" fn GetSecurityInfo(std.os.windows.HANDLE, u32, u32, *?Sid, *?Sid, ?*anyopaque, ?*anyopaque, *?*anyopaque) callconv(.winapi) u32;
    extern "advapi32" fn GetNamedSecurityInfoW([*:0]const u16, u32, u32, *?Sid, *?Sid, ?*anyopaque, ?*anyopaque, *?*anyopaque) callconv(.winapi) u32;
    extern "advapi32" fn GetLengthSid(Sid) callconv(.winapi) u32;
    extern "advapi32" fn LookupAccountSidW(?[*:0]const u16, Sid, [*]u16, *u32, [*]u16, *u32, *u32) callconv(.winapi) i32;

    fn resolve(names: *WindowsNames, alloc: std.mem.Allocator, sid: Sid) !Str {
        const key = @as([*]const u8, @ptrCast(sid))[0..GetLengthSid(sid)];
        if (names.by_sid.get(key)) |name| return name;
        var user: [512]u16 = undefined;
        var domain: [512]u16 = undefined;
        var n: u32 = user.len;
        var m: u32 = domain.len;
        var kind: u32 = undefined;
        if (LookupAccountSidW(null, sid, &user, &n, &domain, &m, &kind) == 0) return "none";
        const name = try std.unicode.wtf16LeToWtf8Alloc(alloc, std.mem.sliceTo(user[0..n], 0));
        try names.by_sid.put(alloc, try alloc.dupe(u8, key), name);
        return name;
    }

    pub fn fromHandle(names: *WindowsNames, alloc: std.mem.Allocator, handle: std.os.windows.HANDLE, user: *Str, group: *Str) !void {
        var owner_sid: ?Sid = null;
        var group_sid: ?Sid = null;
        var descriptor: ?*anyopaque = null;
        if (GetSecurityInfo(handle, 1, 1 | 2, &owner_sid, &group_sid, null, null, &descriptor) != 0) return;
        defer if (descriptor) |d| {
            _ = LocalFree(d);
        };
        if (owner_sid) |sid| user.* = try names.resolve(alloc, sid);
        if (group_sid) |sid| group.* = try names.resolve(alloc, sid);
    }

    fn fill(names: *WindowsNames, alloc: std.mem.Allocator, entry: *Entry) !void {
        const win = std.os.windows;
        var wide: [win.PATH_MAX_WIDE + 1]u16 = undefined;
        const n = win.wtf8ToWtf16Le(wide[0..win.PATH_MAX_WIDE], entry.path) catch return;
        wide[n] = 0;
        const path = wide[0..n :0].ptr;
        entry.readonly = meta.windowsReadOnlyW(path);
        const file_object = 1;
        const owner_and_group = 1 | 2;
        var owner: ?Sid = null;
        var group: ?Sid = null;
        var descriptor: ?*anyopaque = null;
        if (GetNamedSecurityInfoW(path, file_object, owner_and_group, &owner, &group, null, null, &descriptor) != 0) return;
        defer if (descriptor) |d| {
            _ = LocalFree(d);
        };
        if (owner) |sid| entry.user = try names.resolve(alloc, sid);
        if (group) |sid| entry.group = try names.resolve(alloc, sid);
    }
};

const Listing = struct {
    alloc: std.mem.Allocator,
    out: *Io.Writer,
    flags: [256]bool = @splat(false),
    entries: std.ArrayList(Entry) = .empty,
    now: i64 = 0,
    zone: Str = "",
    passwd: Names = .{},
    groups: Names = .{},
    windows_names: WindowsNames = .{},
    sizes: usize = 0,
    versions: usize = 0,
    users: usize = 0,
    lengths: usize = 0,

    fn add(l: *Listing, path: Str, prefix: ?Str, name: Str, info: Io.File.Stat) !void {
        var entry: Entry = .{ .path = path, .prefix = prefix, .name = name, .info = info, .index = l.entries.items.len, .stamp = meta.seconds(info, l.flags['u']), .version = meta.qidVersion(info) };
        if (windows and l.flags['l']) try l.windows_names.fill(l.alloc, &entry);
        if (l.flags['l'] or l.flags['q']) {
            const account_info = meta.owner(path) orelse if (info.kind == .sym_link) meta.ownerAt(path, false) else null;
            if (account_info) |owner| {
                if (owner.generation != 0) entry.version = owner.generation;
                if (l.flags['l']) {
                    entry.user = try l.passwd.resolve(l.alloc, owner.uid, false);
                    entry.group = try l.groups.resolve(l.alloc, owner.gid, true);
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
                try out.print("({x:0>16} ", .{meta.qidPath(e.path, e.info)});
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

    fn list(l: *Listing, io: Io, path: Str, explicit: bool) !void {
        const cwd = Io.Dir.cwd();
        const stat = try meta.stat(io, cwd, path);
        if (stat.kind != .directory or l.flags['d']) {
            if (std.mem.findLastAny(u8, path, if (windows) "/\\" else "/")) |i| return l.add(path, path[0..i], path[i + 1 ..], stat);
            return l.add(path, null, path, stat);
        }
        try l.flush();
        const dir = try cwd.openDir(io, path, .{ .iterate = true });
        defer dir.close(io);
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            const info = meta.stat(io, dir, entry.name) catch continue;
            const name = try l.alloc.dupe(u8, entry.name);
            const full = if (!explicit) name else try std.fmt.allocPrint(l.alloc, "{s}/{s}", .{ if (path.len > 0 and std.fs.path.isSep(path[path.len - 1])) path[0 .. path.len - 1] else path, name });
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
        l.passwd = Names.init(io, l.alloc, false);
        l.groups = Names.init(io, l.alloc, true);
    }
    var status: u8 = 0;
    const explicit = args.len != 0;
    if (!explicit) args = &.{"."};
    for (args) |raw| {
        var path: Str = raw;
        const root: usize = if (windows and path.len >= 3 and path[1] == ':') 3 else 1;
        while (path.len > root and std.fs.path.isSep(path[path.len - 1])) path = path[0 .. path.len - 1];
        l.list(io, path, explicit) catch |err| {
            std.debug.print("ls: {s}: {s}\n", .{ path, meta.errorText(meta.pathError(io, path, err)) });
            status = 1;
        };
    }
    try l.flush();
    return status;
}

test "Windows listing maps file attributes and executable suffixes" {
    try std.testing.expectEqual(0o444, meta.windowsMode("notes.txt", false, true));
    try std.testing.expectEqual(0o555, meta.windowsMode("VIEW.ExE", false, true));
    try std.testing.expectEqual(0o666, meta.windowsMode("view.exe.txt", false, false));
    try std.testing.expectEqual(0o777, meta.windowsMode("build.cmd", false, false));
    try std.testing.expectEqual(0o777, meta.windowsMode("folder", true, false));
}
