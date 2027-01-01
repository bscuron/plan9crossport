// Dynamic, read-only mount point directories managed by walk and clunk.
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
    fn clone(h: *Host, path: u64, _: *u64) !?Str {
        try h.acquire(path, "");
        return null;
    }
    fn walk1(h: *Host, path: *u64, component: Str) !?Str {
        if (std.mem.eql(u8, component, "..")) {
            // fswalk1 decrements the reference but only fsclunk removes
            // the directory when the last reference goes away.
            if (path.* != 0) h.entries.items[h.lookup(path.*).?].refs -= 1;
            path.* = 0;
            return null;
        }
        if (path.* != 0) return "path not found";
        const next = pathOf(component);
        if (next == 0) return "hash collision";
        if (h.lookup(next)) |i| if (!std.mem.eql(u8, component, h.entries.items[i].name)) return "hash collision";
        try h.acquire(next, component);
        path.* = next;
        return null;
    }
    fn generate(h: *Host, i: usize) ?p.Stat {
        if (i >= h.entries.items.len) return null;
        return h.entries.items[i].stat();
    }
    fn session(h: *Host, in: *Io.Reader, out: *Io.Writer) !void {
        var s = Session.init(h, out);
        defer s.reset();
        if (h.debug) s.server.debug_name = "mntgen";
        try s.server.serve(in, &s, .{ .dispatch = Session.handle });
    }
};

const Fid = struct {
    host: ?*Host = null,
    path: u64 = 0,
    state: lib.ReadOnlyFid = .{},

    fn destroy(ref: *Fids.Fid) void {
        // The responder can release the last reference after dispatch,
        // once the shared table lock has been released for output.
        if (ref.value.host) |h| {
            h.mutex.lockUncancelable(h.io);
            defer h.mutex.unlock(h.io);
            h.drop(ref.value.path);
        }
    }
};
const Fids = lib.FidPool(Fid);
const Server = lib.Responder(Fids.Fid);

fn failure(reason: Str) Msg {
    return .{ .kind = .Rerror, .ename = reason };
}

const Session = struct {
    host: *Host,
    fids: Fids,
    server: Server,
    buf: [max]u8 = undefined,

    fn init(h: *Host, out: *Io.Writer) Session {
        return .{
            .host = h,
            .fids = .{ .io = h.io, .allocator = h.a, .destroy = Fid.destroy },
            .server = Server.init(h.io, h.a, out),
        };
    }
    fn reset(s: *Session) void {
        s.server.deinit();
        s.fids.deinit();
    }
    fn walk(s: *Session, t: *const Msg, request: *Server.Request) !Msg {
        const source = request.value.fid.?;
        const same = t.fid == t.newfid;
        const dest = if (same) source.retain() else try s.fids.alloc(t.newfid) orelse return failure("duplicate fid");
        request.value.newfid = dest;
        var complete = false;
        defer if (!same and !complete) s.fids.remove(t.newfid).?.close();
        dest.value.host = s.host;
        const r = try lib.walkAndClone(t, source.value.path, &dest.value.path, s.host, .{
            .clone = Host.clone,
            .walk1 = Host.walk1,
            .qid = qid,
        });
        complete = r.kind == .Rwalk and r.nwalk == t.nwalk;
        return r;
    }
    fn handle(s: *Session, server: *Server, request: *Server.Request, t: *const Msg) !?Msg {
        const h = s.host;
        switch (t.kind) {
            .Tauth => return try lib.rejectAuth(&s.fids, request, t, "mntgen"),
            .Tattach => return try lib.attachRoot(&s.fids, request, t, qid(0), if (t.aname.len > 0) "invalid attach specifier" else null),
            else => {},
        }
        // Only operations on shared generated directories need this lock.
        // Final fid destruction acquires it independently.
        try h.mutex.lock(h.io);
        defer h.mutex.unlock(h.io);
        request.value.fid = switch (t.kind) {
            .Tclunk, .Tremove => s.fids.remove(t.fid),
            else => s.fids.lookup(t.fid),
        };
        const f = &(request.value.fid orelse return failure("unknown fid")).value;
        if (f.state.check(t, true)) |reason| return failure(reason);
        switch (t.kind) {
            .Twalk => return try s.walk(t, request),
            .Topen => {
                return .{ .kind = .Ropen, .qid = qid(f.path) };
            },
            .Tstat => {
                const e = if (f.path == 0) h.root else h.entries.items[h.lookup(f.path).?];
                return .{ .kind = .Rstat, .stat = e.stat().encode(&s.buf) catch return failure("stat too large") };
            },
            .Tread => {
                if (f.path != 0) return .{ .kind = .Rread };
                const buf = s.buf[0..lib.ReadOnlyFid.readCount(t.count, server.limit)];
                return .{ .kind = .Rread, .data = f.state.dir.read(t.offset, buf, h, Host.generate) catch return failure("bad offset") };
            },
            .Tclunk, .Tremove => {
                return if (t.kind == .Tclunk) .{ .kind = .Rclunk } else failure("remove prohibited");
            },
            else => return failure("permission denied"),
        }
    }

    // Drive individual test requests through the same tag and reply path.
    fn dispatch(s: *Session, t: *const Msg) !Msg {
        const out = s.server.output;
        out.undo(out.buffered().len);
        var frame: [max]u8 = undefined;
        var input = Io.Reader.fixed(try t.encode(&frame));
        try s.server.serve(&input, s, .{ .dispatch = Session.handle });
        return Msg.decode(out.buffered());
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
    var buf: [max]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    var a = Session.init(&h, &out);
    defer a.reset();
    var b = Session.init(&h, &out);
    defer b.reset();
    var walk = Msg{ .kind = .Twalk, .fid = 1, .newfid = 2, .nwalk = 1 };
    walk.names[0] = "example";
    for ([_]*Session{ &a, &b }) |s| {
        _ = try s.dispatch(&.{ .kind = .Tattach, .fid = 1 });
        try t.expectEqual(.Rwalk, (try s.dispatch(&walk)).kind);
    }
    a.fids.deinit();
    try t.expectEqual(1, h.entries.items.len);
    _ = try b.dispatch(&.{ .kind = .Twalk, .fid = 2, .newfid = 3 });
    walk.fid = 2;
    walk.names[0] = "..";
    _ = try b.dispatch(&walk);
    try t.expectEqual(1, h.entries.items[0].refs);
    _ = try b.dispatch(&.{ .kind = .Topen, .fid = 1 });
    const read = Msg{ .kind = .Tread, .fid = 1, .count = 500 };
    const entry = try p.Stat.decode((try b.dispatch(&read)).data);
    try t.expectEqualStrings("example", entry.name);
    _ = try b.dispatch(&.{ .kind = .Tclunk, .fid = 3 });
    try t.expectEqual(0, (try b.dispatch(&read)).data.len);
}

test "mntgen uses lib9p read-only fid checks before dispatching callbacks" {
    const t = std.testing;
    var h = Host{ .a = t.allocator, .io = t.io, .root = .{ .name = "/", .time = 0, .path = 0 } };
    defer h.deinit();
    var buf: [max]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    var s = Session.init(&h, &out);
    defer s.reset();
    _ = try s.dispatch(&.{ .kind = .Tattach, .fid = 1 });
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
        const r = try s.dispatch(&request);
        try t.expectEqual(case[1].len != 0, r.kind == .Rerror);
        try t.expectEqualStrings(case[1], r.ename);
    }
}

test "mntgen duplicate tags leave the original request and generated directory live" {
    const t = std.testing;
    var h = Host{ .a = t.allocator, .io = t.io, .root = .{ .name = "/", .time = 0, .path = 0 } };
    defer h.deinit();
    var buf: [max]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    var s = Session.init(&h, &out);
    defer s.reset();
    _ = try s.dispatch(&.{ .kind = .Tattach, .fid = 1 });
    var walk = Msg{ .kind = .Twalk, .fid = 1, .newfid = 2, .nwalk = 2 };
    walk.names[0] = "generated";
    walk.names[1] = "absent";
    try t.expectEqual(1, (try s.dispatch(&walk)).nwalk);
    try t.expect(s.fids.lookup(2) == null);
    walk.nwalk = 1;
    try t.expectEqual(.Rwalk, (try s.dispatch(&walk)).kind);
    const held = (try s.server.requests.alloc(7)).?;
    held.value.fid = s.fids.lookup(2).?;
    var clunk = Msg{ .kind = .Tclunk, .tag = 7, .fid = 2 };
    try t.expectEqualStrings("duplicate tag", (try s.dispatch(&clunk)).ename);
    clunk.tag = 8;
    try t.expectEqual(.Rclunk, (try s.dispatch(&clunk)).kind);
    try t.expectEqual(1, h.entries.items.len);
    s.server.requests.remove(7).?.close();
    held.close();
    try t.expectEqual(0, h.entries.items.len);
    walk.tag = 7;
    try t.expectEqual(.Rwalk, (try s.dispatch(&walk)).kind);
}

test "mntgen responder checks auth and attach fids before validating names" {
    const t = std.testing;
    var h = Host{ .a = t.allocator, .io = t.io, .root = .{ .name = "/", .time = 0, .path = 0 } };
    defer h.deinit();
    var walk = Msg{ .kind = .Twalk, .fid = 2, .newfid = 3, .nwalk = 1 };
    walk.names[0] = "x";
    const Case = struct { Msg, p.Kind, Str };
    const cases = [_]Case{
        .{ .{ .kind = .Tversion, .version = "9P2000", .msize = 128 }, .Rversion, "" },
        .{ .{ .kind = .Tauth, .afid = 1 }, .Rerror, "mntgen: authentication not required" },
        .{ .{ .kind = .Tattach, .fid = 1, .afid = 77 }, .Rerror, "unknown fid" },
        .{ .{ .kind = .Tattach, .fid = 1 }, .Rattach, "" },
        .{ .{ .kind = .Tattach, .fid = 1, .afid = 77, .aname = "x" }, .Rerror, "duplicate fid" },
        .{ .{ .kind = .Tauth, .afid = 1 }, .Rerror, "duplicate fid" },
        .{ .{ .kind = .Tattach, .fid = 2, .afid = 1, .aname = "x" }, .Rerror, "invalid attach specifier" },
        .{ .{ .kind = .Tattach, .fid = 2, .afid = 1 }, .Rattach, "" },
        .{ walk, .Rwalk, "" },
        .{ .{ .kind = .Tflush, .oldtag = 9 }, .Rflush, "" },
        .{ .{ .kind = .Tclunk, .fid = 3 }, .Rclunk, "" },
        .{ .{ .kind = .Tread, .fid = 1, .count = 100 }, .Rread, "" },
        .{ walk, .Rwalk, "" },
    };
    var wire: [512]u8 = undefined;
    var len: usize = 0;
    for (cases) |case| {
        var msg = case[0];
        msg.tag = 1;
        len += (try msg.encode(wire[len..])).len;
    }
    var input = Io.Reader.fixed(wire[0..len]);
    var out = Io.Writer.Allocating.init(t.allocator);
    defer out.deinit();
    try h.session(&input, &out.writer);
    try t.expectEqual(0, h.entries.items.len);
    var replies = Io.Reader.fixed(out.written());
    for (cases) |case| {
        const msg = (try lib.receive(&replies, &wire)).?;
        try t.expectEqual(1, msg.tag);
        try t.expectEqual(case[1], msg.kind);
        try t.expectEqualStrings(case[2], msg.ename);
        if (msg.kind == .Rread) try t.expectEqual(0, msg.data.len);
    }
    try t.expectEqual(0, replies.bufferedLen());
}

test "mntgen lib9p renegotiation retains attached and open fids at IOHDRSZ" {
    const t = std.testing;
    var h = Host{ .a = t.allocator, .io = t.io, .root = .{ .name = "/", .time = 0, .path = 0 } };
    defer h.deinit();
    var buf: [max]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    var s = Session.init(&h, &out);
    defer s.reset();
    var version = Msg{ .kind = .Tversion, .tag = p.notag, .version = "9P2000", .msize = 512 };
    const attach = Msg{ .kind = .Tattach, .fid = 1 };
    try t.expectEqual(512, (try s.dispatch(&version)).msize);
    try t.expectEqual(.Rattach, (try s.dispatch(&attach)).kind);
    version.msize = 24;
    version.version = "9P2000.u";
    const reply = try s.dispatch(&version);
    try t.expectEqual(.Rversion, reply.kind);
    try t.expectEqual(24, reply.msize);
    try t.expectEqualStrings("9P2000", reply.version);
    try t.expectEqual(.Ropen, (try s.dispatch(&.{ .kind = .Topen, .fid = 1 })).kind);
    version.msize = 128;
    try t.expectEqual(128, (try s.dispatch(&version)).msize);
    try t.expectEqualStrings("duplicate fid", (try s.dispatch(&attach)).ename);
    try t.expectEqual(.Rread, (try s.dispatch(&.{ .kind = .Tread, .fid = 1, .count = 104 })).kind);
}

test "mntgen walkandclone retains a generated name after walking back up" {
    const t = std.testing;
    var h = Host{ .a = t.allocator, .io = t.io, .root = .{ .name = "/", .time = 0, .path = 0 } };
    defer h.deinit();
    var buf: [max]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    var s = Session.init(&h, &out);
    defer s.reset();
    _ = try s.dispatch(&.{ .kind = .Tattach, .fid = 1 });
    var walk = Msg{ .kind = .Twalk, .fid = 1, .newfid = 1, .nwalk = 2 };
    walk.names[0] = "a";
    walk.names[1] = "..";
    try t.expectEqualStrings("lib9p: unused documented feature not implemented", (try s.dispatch(&walk)).ename);
    try t.expectEqual(0, h.entries.items.len);
    const read = Msg{ .kind = .Tread, .fid = 1, .count = 512 };
    walk.newfid = 2;
    walk.names[1] = "b";
    try t.expectEqual(1, (try s.dispatch(&walk)).nwalk);
    try t.expectEqualStrings("unknown fid", (try s.dispatch(&.{ .kind = .Tstat, .fid = 2 })).ename);
    try t.expectEqual(0, (try s.dispatch(&read)).data.len);
    walk.names[1] = "..";
    try t.expectEqual(2, (try s.dispatch(&walk)).nwalk);
    try t.expectEqualStrings("a", (try p.Stat.decode((try s.dispatch(&read)).data)).name);
    walk.newfid = 3;
    walk.nwalk = 1;
    try t.expectEqual(.Rwalk, (try s.dispatch(&walk)).kind);
    _ = try s.dispatch(&.{ .kind = .Tclunk, .fid = 3 });
    try t.expectEqual(0, (try s.dispatch(&read)).data.len);
    walk.names[0] = "a/b";
    try t.expectEqual(.Rwalk, (try s.dispatch(&walk)).kind);
    const stat = try s.dispatch(&.{ .kind = .Tstat, .fid = 3 });
    try t.expectEqualStrings("a/b", (try p.Stat.decode(stat.stat)).name);
}
