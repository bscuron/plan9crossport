// Dynamic, read-only mount point directories live for the lifetime of fids.
const std = @import("std");
const Io = std.Io;
const Alloc = std.mem.Allocator;
const Str = []const u8;
const p = @import("ninep.zig");
const Msg = p.Message;
const lib = @import("lib9p.zig");
const max = lib.max_frame;

const Entry = struct {
    path: u64,
    time: u32,
    name: Str,
    refs: usize = 0,

    fn stat(e: Entry) p.Stat {
        return .{ .name = e.name, .qid = qid(e.path), .uid = "sys", .gid = "sys", .mode = 0x80000000 | 0o555, .mtime = e.time, .atime = e.time };
    }
};

fn qid(path: u64) p.Qid {
    return .{ .kind = 0x80, .path = path };
}
fn now(io: Io) u32 {
    return @intCast(Io.Timestamp.now(io, .real).toSeconds());
}
fn pathOf(name: Str) u64 {
    var digest: [16]u8 = undefined;
    std.crypto.hash.Md5.hash(name, &digest, .{});
    return std.mem.readInt(u64, digest[0..8], .little) & 0xffffffffffff;
}

const Host = struct {
    a: Alloc,
    io: Io,
    debug: bool = false,
    root: Entry,
    entries: std.ArrayList(Entry) = .empty,
    mutex: Io.Mutex = .init,

    fn deinit(h: *Host) void {
        for (h.entries.items) |e| h.a.free(e.name);
        h.entries.deinit(h.a);
    }
    fn lookup(h: *Host, path: u64) ?usize {
        for (h.entries.items, 0..) |e, i| if (e.path == path) return i;
        return null;
    }
    fn drop(h: *Host, path: u64) void {
        if (path == 0) return;
        const i = h.lookup(path).?;
        const e = &h.entries.items[i];
        e.refs -= 1;
        if (e.refs == 0) h.a.free(h.entries.swapRemove(i).name);
    }
    fn acquire(h: *Host, path: u64, name: Str) !void {
        if (path == 0) return;
        if (h.lookup(path)) |i| {
            h.entries.items[i].refs += 1;
        } else {
            const copy = try h.a.dupe(u8, name);
            errdefer h.a.free(copy);
            try h.entries.append(h.a, .{ .path = path, .time = now(h.io), .name = copy, .refs = 1 });
        }
    }
    fn generate(h: *Host, i: usize) ?p.Stat {
        if (i >= h.entries.items.len) return null;
        return h.entries.items[i].stat();
    }
    fn session(h: *Host, in: *Io.Reader, out: *Io.Writer) !void {
        var s = Session{ .host = h };
        defer {
            h.mutex.lockUncancelable(h.io);
            defer h.mutex.unlock(h.io);
            s.reset();
        }
        try lib.serve(h.io, in, out, .{ .mutex = &h.mutex, .debug_name = if (h.debug) "mntgen" else null }, &s, Session.dispatch);
    }
};

const Fid = struct { path: u64 = 0, state: lib.ReadOnlyFid = .{} };

fn failure(reason: Str) Msg {
    return .{ .kind = .Rerror, .ename = reason };
}

const Session = struct {
    host: *Host,
    fids: std.AutoHashMapUnmanaged(u32, Fid) = .empty,
    limit: u32 = max,
    buf: [max]u8 = undefined,

    fn reset(s: *Session) void {
        var it = s.fids.valueIterator();
        while (it.next()) |f| s.host.drop(f.path);
        s.fids.deinit(s.host.a);
        s.fids = .empty;
    }
    fn walk(s: *Session, t: *const Msg, fid: Fid) !Msg {
        const same = t.fid == t.newfid;
        if (!same and s.fids.contains(t.newfid)) return failure("duplicate fid");
        const h = s.host;
        var r = Msg{ .kind = .Rwalk };
        var path = fid.path;
        var name: Str = "";
        for (t.names[0..t.nwalk]) |component| {
            if (std.mem.eql(u8, component, "..")) {
                path = 0;
            } else if (path == 0 and component.len != 0 and std.mem.indexOfScalar(u8, component, '/') == null) {
                name = component;
                path = pathOf(name);
                if (path == 0) return failure("hash collision");
                if (h.lookup(path)) |i| if (!std.mem.eql(u8, name, h.entries.items[i].name)) return failure("hash collision");
            } else return if (r.nwalk > 0) r else failure("path not found");
            r.qids[r.nwalk] = qid(path);
            r.nwalk += 1;
        }
        // Commit only complete walks. A partial walk does not create a fid.
        if (!same) try s.fids.ensureUnusedCapacity(h.a, 1);
        try h.acquire(path, name);
        if (same) h.drop(fid.path);
        s.fids.putAssumeCapacity(t.newfid, .{ .path = path });
        return r;
    }
    fn dispatch(s: *Session, t: *const Msg, _: Io) !Msg {
        const h = s.host;
        switch (t.kind) {
            .Tversion => {
                s.reset();
                if (t.msize <= 24 or !std.mem.startsWith(u8, t.version, "9P2000")) return failure("unknown 9P version");
                s.limit = @min(t.msize, max);
                return .{ .kind = .Rversion, .msize = s.limit, .version = "9P2000" };
            },
            .Tauth => return failure("authentication not required"),
            .Tflush => return .{ .kind = .Rflush },
            .Tattach => {
                if (t.aname.len > 0) return failure("invalid attach specifier");
                if (s.fids.contains(t.fid)) return failure("duplicate fid");
                try s.fids.put(h.a, t.fid, .{});
                return .{ .kind = .Rattach, .qid = qid(0) };
            },
            else => {},
        }
        const f = s.fids.getPtr(t.fid) orelse return failure("unknown fid");
        if (f.state.check(t, true)) |reason| return failure(reason);
        switch (t.kind) {
            .Twalk => return s.walk(t, f.*),
            .Topen => {
                return .{ .kind = .Ropen, .qid = qid(f.path) };
            },
            .Tstat => {
                const e = if (f.path == 0) h.root else h.entries.items[h.lookup(f.path).?];
                return .{ .kind = .Rstat, .stat = e.stat().encode(&s.buf) catch return failure("stat too large") };
            },
            .Tread => {
                if (f.path != 0) return .{ .kind = .Rread };
                const buf = s.buf[0..lib.ReadOnlyFid.readCount(t.count, s.limit)];
                return .{ .kind = .Rread, .data = f.state.dir.read(t.offset, buf, h, Host.generate) catch return failure("bad offset") };
            },
            .Tclunk, .Tremove => {
                h.drop(f.path);
                _ = s.fids.remove(t.fid);
                return if (t.kind == .Tclunk) .{ .kind = .Rclunk } else failure("remove prohibited");
            },
            else => return failure("permission denied"),
        }
    }
};

pub fn run(io: Io, a: Alloc, user: Str, env: *const std.process.Environ.Map, argv: []const [:0]const u8) !u8 {
    var args = argv;
    var name: ?Str = null;
    var h = Host{ .a = a, .io = io, .root = .{ .name = "/", .path = 0, .time = now(io) } };
    defer h.deinit();
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        const arg = args[0];
        args = args[1..];
        for (arg[1..], 2..) |flag, end| switch (flag) {
            'D' => h.debug = true,
            's' => {
                name = try @import("services.zig").value(arg[end..], &args);
                break;
            },
            else => return error.Usage,
        };
    }
    if (args.len > 1) return error.Usage;
    if (args.len != 0 or name == null) return error.MountUnsupported;
    try @import("post9p.zig").serve(io, a, user, env, name.?, &h, Host.session);
    return 0;
}

test "an outstanding clone keeps a generated directory alive after disconnect" {
    const t = std.testing;
    var h = Host{ .a = t.allocator, .io = t.io, .root = .{ .name = "/", .time = 0, .path = 0 } };
    defer h.deinit();
    var a = Session{ .host = &h };
    defer a.reset();
    var b = Session{ .host = &h };
    defer b.reset();
    var walk = Msg{ .kind = .Twalk, .fid = 1, .newfid = 2, .nwalk = 1 };
    walk.names[0] = "example";
    for ([_]*Session{ &a, &b }) |s| {
        _ = try s.dispatch(&.{ .kind = .Tattach, .fid = 1 }, t.io);
        try t.expectEqual(.Rwalk, (try s.dispatch(&walk, t.io)).kind);
    }
    a.reset();
    try t.expectEqual(1, h.entries.items.len);
    _ = try b.dispatch(&.{ .kind = .Twalk, .fid = 2, .newfid = 3 }, t.io);
    walk.fid = 2;
    walk.names[0] = "..";
    _ = try b.dispatch(&walk, t.io);
    try t.expectEqual(1, h.entries.items[0].refs);
    _ = try b.dispatch(&.{ .kind = .Topen, .fid = 1 }, t.io);
    const read = Msg{ .kind = .Tread, .fid = 1, .count = 500 };
    const entry = try p.Stat.decode((try b.dispatch(&read, t.io)).data);
    try t.expectEqualStrings("example", entry.name);
    _ = try b.dispatch(&.{ .kind = .Tclunk, .fid = 3 }, t.io);
    try t.expectEqual(0, (try b.dispatch(&read, t.io)).data.len);
}

test "mntgen uses lib9p read-only fid checks before dispatching callbacks" {
    const t = std.testing;
    var h = Host{ .a = t.allocator, .io = t.io, .root = .{ .name = "/", .time = 0, .path = 0 } };
    defer h.deinit();
    var s = Session{ .host = &h };
    defer s.reset();
    _ = try s.dispatch(&.{ .kind = .Tattach, .fid = 1 }, t.io);
    const Case = struct { Msg, []const u8 };
    for ([_]Case{
        .{ .{ .kind = .Tcreate }, "create prohibited" },
        .{ .{ .kind = .Topen, .mode = 1 }, "is a directory" },
        .{ .{ .kind = .Topen, .mode = 64 }, "permission denied" },
        .{ .{ .kind = .Twrite }, "write on fid with open mode 0xffffffff" },
        .{ .{ .kind = .Tread, .count = 90 }, "" },
        .{ .{ .kind = .Topen }, "" },
        .{ .{ .kind = .Topen }, "9P protocol botch" },
        .{ .{ .kind = .Twalk }, "cannot clone open fid" },
        .{ .{ .kind = .Tcreate }, "9P protocol botch" },
        .{ .{ .kind = .Tread, .count = 1 << 31 }, "9P protocol botch" },
        .{ .{ .kind = .Tread, .offset = 1 << 63 }, "bad offset" },
        .{ .{ .kind = .Twrite }, "write on fid with open mode 0x0" },
        .{ .{ .kind = .Twstat }, "wstat prohibited" },
        .{ .{ .kind = .Tremove }, "remove prohibited" },
        .{ .{ .kind = .Tclunk }, "unknown fid" },
    }) |case| {
        var request = case[0];
        request.fid = 1;
        const r = try s.dispatch(&request, t.io);
        try t.expectEqual(case[1].len != 0, r.kind == .Rerror);
        try t.expectEqualStrings(case[1], r.ename);
    }
}
