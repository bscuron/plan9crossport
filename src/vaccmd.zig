const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const Args = []const [:0]const u8;
const Alloc = std.mem.Allocator;
const Env = std.process.Environ.Map;
const vt = @import("venti.zig");
const vac = @import("vac.zig");
const Destination = @import("archive.zig").Destination;
const value = @import("services.zig").value;

fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}
fn prefix(a: Str, b: Str) bool {
    return a.len < b.len and b[a.len] == '/' and std.mem.startsWith(u8, b, a);
}

pub fn archiveScore(io: Io, path: Str) !vt.Score {
    if (std.mem.startsWith(u8, path, "vac:")) return vt.parse(path);
    var buf: [128]u8 = undefined;
    const record = std.mem.trim(u8, try Io.Dir.cwd().readFile(io, path, &buf), " \n\r\t");
    if (!std.mem.startsWith(u8, record, "vac:")) return error.NotVac;
    return vt.parse(record);
}

const Extract = struct {
    a: Alloc,
    io: Io,
    client: *vt.Client,
    out: *Io.Writer,
    filters: Args = &.{},
    found: []bool = &.{},
    table: bool = false,
    stdout: bool = false,
    verbose: bool = false,
    times: bool = false,
    total: u64 = 0,
    skipped: u64 = 0,
    failed: bool = false,
    diff: bool = false,
    zone: Str = "",

    fn selected(x: *Extract, name: Str) bool {
        // wantfile stops at the first matching argument, including
        // ancestor and descendant matches that do not mark it found.
        for (x.filters, x.found) |target, *found| {
            if (eq(name, target)) {
                found.* = true;
                return true;
            }
            if (prefix(name, target) or prefix(target, name)) return true;
        }
        return x.filters.len == 0;
    }

    fn detail(x: *Extract, item: vac.Iterator.Item, name: Str) !void {
        const d = item.dir;
        var bits = "-----------".*;
        bits[0] = if (d.isDir()) 'd' else if (d.mode & (1 << 12) != 0) 'a' else if (d.mode & (1 << 21) != 0) 'D' else if (d.mode & (1 << 22) != 0) 'P' else '-';
        bits[1] = if (d.mode & (1 << 13) != 0) 'l' else if (d.mode & vac.symlink != 0) 'L' else '-';
        for ("rwxrwxrwx", 0..) |ch, i| if (d.mode & (@as(u32, 256) >> @intCast(i)) != 0) {
            bits[i + 2] = ch;
        };
        try x.out.print("{s} {s:<10} {s:<10} {d:>11} ", .{ bits, d.uid, d.gid, if (d.isDir()) 0 else item.data.size });
        try @import("calendar.zig").archiveTime(x.out, x.zone, d.mtime);
        try x.out.print(" {s}\n", .{name});
    }

    fn restore(x: *Extract, item: vac.Iterator.Item, dest: ?*Destination) !void {
        var file = try vt.File.open(x.a, x.client, item.data, vac.max_block);
        defer file.close(x.a);
        if (x.stdout) {
            try file.copy(x.out);
            x.total +|= item.data.size;
            return;
        }
        const d = dest.?;
        var buf: [8192]u8 = undefined;
        var output = d.file.?.file.writerStreaming(x.io, &buf);
        const old = if (x.diff) d.dir.openFile(x.io, item.dir.name, .{ .follow_symlinks = false }) catch null else null;
        defer if (old) |existing| existing.close(x.io);
        if (old) |existing| {
            const block = try x.a.alloc(u8, item.data.dsize);
            defer x.a.free(block);
            var offset: u64 = 0;
            while (offset < item.data.size) {
                const slice = block[0..@min(block.len, item.data.size - offset)];
                const n = try existing.readPositionalAll(x.io, slice, offset);
                if (n == slice.len and std.mem.eql(u8, &vt.score(vt.truncate(0, slice)), &try file.blockScore(offset / item.data.dsize))) {
                    x.skipped +|= n;
                } else {
                    if (try file.readAt(offset, slice) != slice.len) return error.TruncatedFile;
                    x.total +|= slice.len;
                }
                try output.interface.writeAll(slice);
                offset += slice.len;
            }
        } else {
            try file.copy(&output.interface);
            x.total +|= item.data.size;
        }
        try output.flush();
        try d.finish(x.io, if (x.times) item.dir.mtime else null, false);
    }

    fn walk(x: *Extract, dir: vac.Pair, path: Str, depth: u16) !void {
        if (depth > 256) return error.DirectoryTooDeep;
        var it = try vac.Iterator.init(x.a, x.client, dir);
        defer it.deinit();
        while (try it.next()) |item| {
            const d = item.dir;
            const name = if (path.len == 0) try x.a.dupe(u8, d.name) else try std.fmt.allocPrint(x.a, "{s}/{s}", .{ path, d.name });
            defer x.a.free(name);
            if (!x.selected(name)) continue;
            const suffix: Str = if (d.isDir()) "/" else "";
            if (x.table and x.verbose) try x.detail(item, name) else if (x.table) try x.out.print("{s}{s}\n", .{ name, suffix }) else if (x.verbose) std.debug.print("{s}{s}\n", .{ name, suffix });
            if (d.mode & vac.special != 0) {
                const what: Str = if (d.mode & (1 << 21) != 0) "device" else if (d.mode & vac.symlink != 0) "link" else if (d.mode & (1 << 22) != 0) "named pipe" else "lock";
                if (!x.table) std.debug.print("warning: ignoring {s} {s}\n", .{ what, name });
                continue;
            }
            var dest: ?Destination = null;
            defer if (dest) |*p| p.close(x.io);
            if (!x.stdout and !x.table) {
                const permissions: Io.File.Permissions = if (@import("builtin").os.tag == .windows) (if (d.isDir()) .default_dir else .default_file) else .fromMode(@intCast((d.mode & 0o777) | @as(u32, if (d.isDir()) 0o700 else 0)));
                dest = Destination.open(x.io, name, d.isDir(), permissions, false) catch |err| {
                    if (d.isDir() and err == error.NotDir) {
                        std.debug.print("{s} already exists and is not a directory\n", .{name});
                        x.failed = true;
                        continue;
                    }
                    return err;
                };
            }
            if (item.children) |children| {
                try x.walk(children, name, depth + 1);
                if (x.times and dest != null) try dest.?.setExistingMtime(x.io, d.mtime);
            } else if (!x.table) try x.restore(item, if (dest) |*d2| d2 else null);
        }
    }
};

pub fn unvac(io: Io, a: Alloc, env: *const Env, argv: Args, out: *Io.Writer) !u8 {
    var args = argv;
    var session: vt.Session = undefined;
    var x = Extract{ .a = a, .io = io, .client = &session.client, .out = out };
    var host = env.get("venti");
    var debug = false;
    var stats = false;
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        const arg = args[0];
        args = args[1..];
        if (eq(arg, "--")) break;
        for (arg[1..], 2..) |flag, end| switch (flag) {
            'd' => x.diff = true,
            't' => x.table = true,
            'T' => x.times = true,
            'v' => x.verbose = true,
            'V' => debug = true,
            's' => stats = true,
            'c' => x.stdout = true,
            'h' => {
                host = try value(arg[end..], &args);
                break;
            },
            else => return error.Usage,
        };
    }
    if (args.len == 0) return error.Usage;
    if (x.diff and x.stdout) {
        std.debug.print("cannot use -c with -d\n", .{});
        return error.Usage;
    }
    if (x.table and x.verbose) x.zone = Io.Dir.cwd().readFileAlloc(io, env.get("timezone") orelse "/etc/localtime", a, .limited(65536)) catch "";
    defer a.free(x.zone);
    const link = try archiveScore(io, args[0]);
    x.filters = args[1..];
    x.found = try a.alloc(bool, x.filters.len);
    defer a.free(x.found);
    @memset(x.found, false);
    try session.connect(io, host orelse return error.NoVentiAddress);
    defer session.close(io);
    session.client.debug = debug;
    const dir = try vac.Pair.open(x.client, link);
    try x.walk(dir, "", 0);
    for (x.found, x.filters) |found, name| if (!found) {
        std.debug.print("warning: didn't find {s}\n", .{name});
        x.failed = true;
    };
    if (x.failed) return 1;
    if (stats) std.debug.print("{d} bytes read, {d} bytes skipped\n", .{ x.total, x.skipped });
    return 0;
}

const metadata = @import("metadata.zig");
const Names = @import("ls.zig").Names;
const Rules = @import("vacglob.zig").Rules;
const Prior = struct {
    data: vt.Entry,
    mtime: u32,
    children: ?vac.Pair,
};
const Previous = std.StringHashMapUnmanaged(Prior);

fn previous(a: Alloc, client: *vt.Client, dir: ?vac.Pair) !Previous {
    var map: Previous = .empty;
    var it = try vac.Iterator.init(a, client, dir orelse return map);
    defer it.deinit();
    while (try it.next()) |item| {
        if (item.dir.mode & vac.special != 0) continue;
        const name = try a.dupe(u8, item.dir.name);
        try map.put(a, name, .{ .data = item.data, .mtime = item.dir.mtime, .children = item.children });
    }
    return map;
}

const Create = struct {
    merge: bool = false,
    quick: bool = false,
    skipfiles: u64 = 0,
    skipdata: u64 = 0,
    rules: *Rules,
    a: Alloc,
    io: Io,
    user: Str,
    // vac explicitly re-enables lib9 account lookups after thread startup.
    // Cache names for the archive, including accounts supplied by libc.
    names: Alloc,
    passwd: Names,
    groups: Names,
    qid: u64 = 0,
    verbose: bool = false,
    nfile: u64 = 0,
    ndir: u64 = 0,
    bytes: u64 = 0,

    fn children(x: *Create, b: *vac.Builder, path: Str, depth: u16, prior: Previous) anyerror!void {
        if (depth >= 256) return error.DirectoryTooDeep;
        const dir = try Io.Dir.cwd().openDir(x.io, path, .{ .iterate = true, .follow_symlinks = false });
        defer dir.close(x.io);
        var it = dir.iterate();
        while (try it.next(x.io)) |child| {
            const full = try std.fs.path.join(x.a, &.{ path, child.name });
            defer x.a.free(full);
            try x.add(b, full, depth + 1, prior);
        }
    }

    fn diff(x: *Create, b: *vac.Builder, in: *Io.Reader, entry: vt.Entry) !vt.Entry {
        var old = try vt.File.open(x.a, b.client, entry, vac.max_block);
        defer old.close(x.a);
        var builder = try vt.FileBuilder.init(x.a, b.client, vt.data_type, entry.psize, entry.dsize);
        defer builder.deinit(x.a);
        const buf = try x.a.alloc(u8, entry.dsize);
        defer x.a.free(buf);
        while (true) {
            const n = try in.readSliceShort(buf);
            if (n == 0) break;
            const data = vt.truncate(vt.data_type, buf[0..n]);
            const off = builder.entry.size;
            const score = vt.score(data);
            if (off < entry.size and std.mem.eql(u8, &score, &try old.blockScore(off / entry.dsize))) {
                x.skipdata +|= n;
                try builder.append(score, n);
            } else {
                x.bytes +|= n;
                try builder.append(try b.client.write(vt.data_type, data), n);
            }
            if (n != buf.len) break;
        }
        var e = try builder.finish();
        e.flags &= ~@as(u8, vt.Entry.local);
        return e;
    }

    fn file(x: *Create, b: *vac.Builder, path: Str, kind: Io.File.Kind, old: ?vt.Entry) !vt.Entry {
        const cwd = Io.Dir.cwd();
        if (kind == .sym_link) {
            var target: [std.fs.max_path_bytes]u8 = undefined;
            const n = try cwd.readLink(x.io, path, &target);
            var reader = Io.Reader.fixed(target[0..n]);
            return b.store(0, &reader);
        }
        if (kind != .file) {
            var reader = Io.Reader.fixed("");
            return b.store(0, &reader);
        }
        const f = try cwd.openFile(x.io, path, .{ .follow_symlinks = false });
        defer f.close(x.io);
        var reader = f.readerStreaming(x.io, &.{});
        if (old) |entry| return x.diff(b, &reader.interface, entry);
        return b.store(0, &reader.interface);
    }

    fn mergeArchive(x: *Create, b: *vac.Builder, path: Str) !bool {
        const score = archiveScore(x.io, path) catch |err| switch (err) {
            error.NotVac, error.FileTooBig => return false,
            else => return err,
        };
        const archive = try vac.Archive.open(x.a, b.client, score);
        if (x.verbose) std.debug.print("merging {s}\n", .{path});
        const offset = try std.math.add(u64, x.qid, 1);
        x.qid = try std.math.add(u64, offset, archive.maxqid);
        var it = try vac.Iterator.init(x.a, b.client, archive.pair);
        defer it.deinit();
        while (try it.next()) |item| {
            var d = item.dir;
            d.qidoffset = try std.math.add(u64, d.qidoffset, offset);
            d.qidmax = try std.math.add(u64, d.qidmax orelse archive.maxqid, offset);
            x.qid = @max(x.qid, d.qidmax.?, try std.math.add(u64, d.qid, d.qidoffset));
            try b.add(d, item.data, if (item.children) |child| child.meta else null);
        }
        return true;
    }

    fn add(x: *Create, b: *vac.Builder, path: Str, depth: u16, prior: Previous) !void {
        const info = try metadata.stat(x.io, .cwd(), path);
        const directory = info.kind == .directory;
        const base = std.fs.path.basename(path);
        if (directory and (base.len == 0 or eq(base, ".") or eq(base, ".."))) return x.children(b, path, depth, prior);
        if (!try x.rules.accept(path)) {
            std.debug.print("vac: excluding {s}{s}\n", .{ path, if (directory) "/" else "" });
            return;
        }
        if (!vac.validName(base)) return error.BadName;
        if (x.merge and info.kind == .file and std.mem.endsWith(u8, path, ".vac") and try x.mergeArchive(b, path)) return;
        if (x.verbose) std.debug.print("{s}{s}\n", .{ path, if (directory) "/" else "" });
        const stamp = metadata.seconds(info, false);
        x.qid = try std.math.add(u64, x.qid, 1);
        const mode: u32 = if (@import("builtin").os.tag == .windows) (if (directory) @as(u32, 0o777) else 0o666) else info.permissions.toMode() & 0o777;
        var d = vac.Dir{ .name = base, .index = 0, .qid = x.qid, .mode = mode, .uid = x.user, .gid = x.user, .mtime = stamp, .ctime = stamp, .atime = metadata.seconds(info, true) };
        var scratch = std.heap.ArenaAllocator.init(x.a);
        defer scratch.deinit();
        if (metadata.owner(path) orelse metadata.ownerAt(path, false)) |owner| {
            d.uid = try x.passwd.resolve(x.names, owner.uid, false);
            d.gid = try x.groups.resolve(x.names, owner.gid, true);
        }
        const prev = prior.get(base);
        if (directory) {
            d.mode |= vac.directory;
            x.ndir += 1;
            var child = vac.Builder{ .a = x.a, .client = b.client, .blocksize = b.blocksize };
            defer child.deinit();
            const prior_children = try previous(scratch.allocator(), b.client, if (prev) |item| item.children else null);
            try x.children(&child, path, depth, prior_children);
            const pair = try child.finish();
            try b.add(d, pair.data, pair.meta);
        } else {
            switch (info.kind) {
                .file => {},
                .sym_link => d.mode |= vac.symlink,
                .named_pipe, .unix_domain_socket => d.mode |= 1 << 22,
                else => d.mode |= 1 << 21,
            }
            var old: ?vt.Entry = null;
            if (info.kind == .file) if (prev) |item| {
                if (item.children == null) {
                    if (x.quick and item.mtime == stamp and info.size == item.data.size) {
                        x.skipfiles += 1;
                        return b.add(d, item.data, null);
                    }
                    old = item.data;
                }
            };
            const e = try x.file(b, path, info.kind, old);
            try b.add(d, e, null);
            x.nfile += 1;
            if (old == null) x.bytes +|= e.size;
        }
    }
};

// A dated archive reuses the older snapshots by reference. Only the
// directory for this year and the top level need to be rebuilt.
const Series = struct {
    years: vac.Builder,
    days: vac.Builder,
    year: [4]u8,
    today: [4]u8,
    stamp: u32,
    prev: vt.Score = @splat(0),
    prior: ?vac.Pair = null,
    qid: u64 = 0,

    fn open(io: Io, a: Alloc, client: *vt.Client, zone: ?Str, path: Str, size: u32) !Series {
        const stamp = Io.Timestamp.now(io, .real).toSeconds();
        const now = @import("calendar.zig").Civil.localTime(io, zone, stamp);
        const link: ?vt.Score = archiveScore(io, path) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        const archive = if (link) |score| try vac.Archive.open(a, client, score) else null;
        const b = vac.Builder{ .a = a, .client = client, .blocksize = if (archive) |old| old.blocksize else size };
        var s = Series{ .years = b, .days = b, .stamp = @intCast(stamp), .today = undefined, .year = undefined };
        errdefer s.deinit();
        _ = try std.fmt.bufPrint(&s.year, "{d:0>4}", .{@as(u32, @intCast(now.year))});
        _ = try std.fmt.bufPrint(&s.today, "{d:0>2}{d:0>2}", .{ now.month, now.day });
        if (archive) |old| {
            s.prev = link.?;
            s.qid = old.maxqid;
            var it = try vac.Iterator.init(a, client, old.pair);
            defer it.deinit();
            var newest: u16 = 0;
            var latest: ?vac.Pair = null;
            var current: ?vac.Pair = null;
            while (try it.next()) |item| {
                const name = item.dir.name;
                if (eq(name, &s.year)) {
                    current = item.children orelse return error.BadYear;
                } else try s.years.add(item.dir, item.data, if (item.children) |pair| pair.meta else null);
                if (name.len != 4 or item.children == null) continue;
                const n = std.fmt.parseInt(u16, name, 10) catch continue;
                if (n >= 1900 and n > newest) {
                    newest = n;
                    latest = item.children;
                }
            }
            if (current) |pair| try s.copyDays(pair, true, newest == now.year);
            if (newest != now.year) if (latest) |pair| try s.copyDays(pair, false, true);
        }
        return s;
    }
    fn deinit(s: *Series) void {
        s.years.deinit();
        s.days.deinit();
    }
    fn copyDays(s: *Series, dir: vac.Pair, copy: bool, select: bool) !void {
        var it = try vac.Iterator.init(s.days.a, s.days.client, dir);
        defer it.deinit();
        var rank: u64 = 0;
        while (try it.next()) |item| {
            if (copy) try s.days.add(item.dir, item.data, if (item.children) |pair| pair.meta else null);
            const name = item.dir.name;
            if (!select or item.children == null or name.len < 4) continue;
            const day = std.fmt.parseInt(u16, name[0..4], 10) catch continue;
            if (day < 100 or day > 1231) continue;
            var n: u32 = 0;
            if (name.len != 4) {
                if (name.len < 6 or name[4] != '.' or name[5] == '0') continue;
                n = std.fmt.parseInt(u32, name[5..], 10) catch continue;
            }
            const number = @as(u64, day) << 32 | n;
            if (number > rank) {
                rank = number;
                s.prior = item.children;
            }
        }
    }
    fn folder(s: *Series, x: *Create, name: Str) !vac.Dir {
        x.qid = try std.math.add(u64, x.qid, 1);
        return .{ .name = name, .index = 0, .uid = x.user, .gid = x.user, .mode = vac.directory | 0o555, .mtime = s.stamp, .ctime = s.stamp, .atime = s.stamp, .qid = x.qid };
    }
    fn publish(s: *Series, x: *Create, root: *vac.Builder) !vt.Score {
        var buf: [16]u8 = undefined;
        var name: Str = &s.today;
        var n: u32 = 0;
        while (s.days.names.contains(name)) {
            n = try std.math.add(u32, n, 1);
            name = try std.fmt.bufPrint(&buf, "{s}.{d}", .{ &s.today, n });
        }
        if (x.verbose) std.debug.print("archive {s}/{s}\n", .{ &s.year, name });
        const day = try root.finish();
        try s.days.add(try s.folder(x, name), day.data, day.meta);
        const year = try s.days.finish();
        try s.years.add(try s.folder(x, &s.year), year.data, year.meta);
        return s.years.publish(try std.math.add(u64, x.qid, 1), s.prev);
    }
};

fn blockSize(raw: Str) !u32 {
    const k = std.mem.endsWith(u8, raw, "k") or std.mem.endsWith(u8, raw, "K");
    const n = try std.fmt.parseInt(u32, raw[0 .. raw.len - @intFromBool(k)], 10);
    const bytes = if (k) n *| 1024 else n;
    if (bytes > 65535) return error.InvalidBlockSize;
    return @max(512, bytes);
}

pub fn create(io: Io, a: Alloc, user: Str, env: *const Env, argv: Args, out: *Io.Writer) !u8 {
    var args = argv;
    var host = env.get("venti");
    var dated: ?Str = null;
    var diff: ?Str = null;
    var merge = false;
    var quick = false;
    var rules = Rules{ .a = a };
    defer rules.deinit();
    var scorefile: ?Str = null;
    var input: ?Str = null;
    var size: u32 = 8192;
    var verbose = false;
    var debug = false;
    var stats = false;
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        const arg = args[0];
        args = args[1..];
        if (eq(arg, "--")) break;
        for (arg[1..], 2..) |flag, end| switch (flag) {
            'v' => verbose = true,
            'V' => debug = true,
            's' => stats = true,
            'm' => merge = true,
            'q' => quick = true,
            'h', 'i', 'f', 'b', 'x', 'e', 'd', 'a' => {
                const v = try value(arg[end..], &args);
                switch (flag) {
                    'h' => host = v,
                    'i' => input = v,
                    'f' => scorefile = v,
                    'a' => dated = v,
                    'd' => diff = v,
                    'e' => try rules.add(v, false),
                    'x' => {
                        const text = try Io.Dir.cwd().readFileAlloc(io, v, a, .limited(16 * 1024 * 1024));
                        defer a.free(text);
                        try rules.load(text);
                    },
                    else => size = try blockSize(v),
                }
                break;
            },
            else => return error.Usage,
        };
    }
    if (args.len == 0 and input == null) return error.Usage;
    if (dated != null) {
        if (scorefile != null or diff != null) return error.Usage;
        scorefile = dated;
    }
    var session: vt.Session = undefined;
    try session.connect(io, host orelse return error.NoVentiAddress);
    defer session.close(io);
    session.client.debug = debug;
    var series = if (dated) |path| try Series.open(io, a, &session.client, env.get("timezone"), path, size) else null;
    defer if (series) |*s| s.deinit();
    if (series) |*s| size = s.years.blocksize;
    var root = vac.Builder{ .a = a, .client = &session.client, .blocksize = size };
    defer root.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    const prev: vt.Score = if (diff) |path| try archiveScore(io, path) else @splat(0);
    const prior = try previous(scratch, root.client, if (series) |*s| s.prior else if (diff != null) try vac.Pair.open(root.client, prev) else null);
    var x = Create{
        .qid = if (series) |*s| s.qid else 0,
        .merge = merge,
        .quick = quick,
        .rules = &rules,
        .a = a,
        .io = io,
        .user = user,
        .verbose = verbose,
        .names = scratch,
        .passwd = Names.init(io, scratch, false),
        .groups = Names.init(io, scratch, true),
    };
    if (input) |name| {
        if (!vac.validName(name)) return error.BadName;
        var reader = Io.File.stdin().readerStreaming(io, &.{});
        const e = try root.store(0, &reader.interface);
        const stamp: u32 = @intCast(Io.Timestamp.now(io, .real).toSeconds());
        x.qid = try std.math.add(u64, x.qid, 1);
        try root.add(.{ .name = name, .index = 0, .qid = x.qid, .mode = 0o666, .uid = user, .gid = user, .mtime = stamp, .ctime = stamp, .atime = stamp }, e, null);
        x.nfile += 1;
        x.bytes += e.size;
    }
    for (args) |path| try x.add(&root, path, 0, prior);
    const link = if (series) |*s| try s.publish(&x, &root) else try root.publish(try std.math.add(u64, x.qid, 1), prev);
    var buf: [45]u8 = undefined;
    const line = try std.fmt.bufPrint(&buf, "vac:{x}\n", .{&link});
    if (scorefile) |path| {
        var dest = try Io.Dir.cwd().createFileAtomic(io, path, .{ .replace = true });
        defer dest.deinit(io);
        try dest.file.writeStreamingAll(io, line);
        try dest.replace(io);
    } else try out.writeAll(line);
    if (stats) std.debug.print("{d} files, {d} files skipped, {d} directories\n{d} data bytes written, {d} data bytes skipped\n", .{ x.nfile, x.skipfiles, x.ndir, x.bytes, x.skipdata });
    return 0;
}
