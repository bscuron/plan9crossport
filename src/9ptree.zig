// In-memory file trees from lib9p/file.c and uid.c.
const std = @import("std");
const Io = std.Io;
const p = @import("ninep.zig");
const lib = @import("lib9p.zig");
const Stat = p.Stat;
const Msg = p.Message;
const Str = []const u8;
const directory = 0x80000000;
const Destroy = *const fn (*File) void;

pub const Tree = struct {
    io: Io,
    allocator: std.mem.Allocator,
    root: *File,
    destroy: ?Destroy,
    mutex: Io.Mutex = .init,
    next: u64 = 0,
    service_lock: Io.Mutex = .init,
    callbacks: Callbacks = .{},

    /// Synchronous file callbacks run after the default permission checks.
    /// Return an error string for Rerror, null for success. A Zig error
    /// ends the connection. Configure these before serving connections.
    pub const Callbacks = struct {
        pub const Handler = *const fn (*Call) anyerror!?Str;
        open: ?Handler = null,
        create: ?Handler = null,
        read: ?Handler = null,
        write: ?Handler = null,
    };

    /// Borrowed for a single callback. Read handlers fill data and set count.
    /// Write handlers set count. Create handlers transfer a new file reference
    /// in created. The server uses that file as the open fid on success.
    pub const Call = struct {
        file: *File,
        user: Str,
        input: Msg,
        data: []u8 = &.{},
        count: u32 = 0,
        iounit: u32 = 0,
        created: ?*File = null,
    };

    /// Supply the server's user for uid. A missing group defaults to uid.
    pub fn init(io: Io, a: std.mem.Allocator, uid: Str, gid: ?Str, mode: u32, destroy: ?Destroy) !*Tree {
        const tree = try a.create(Tree);
        errdefer a.destroy(tree);
        tree.* = .{ .io = io, .allocator = a, .root = undefined, .destroy = destroy };
        const root = try tree.alloc("/", uid, gid orelse uid, uid, mode | directory);
        root.dir.qid.kind = 0x80;
        root.parent = root;
        tree.root = root;
        return tree;
    }

    /// Serve one connection. The caller retains the tree. Dispatch is
    /// serialized across connections, with transport I/O outside the lock.
    pub fn serve(tree: *Tree, comptime name: Str, in: *Io.Reader, out: *Io.Writer) !void {
        const Session = TreeSession(name);
        var session = Session{
            .tree = tree,
            .fids = .{ .io = tree.io, .allocator = tree.allocator, .destroy = State.destroy },
        };
        defer session.fids.deinit();
        var server = Server.init(tree.io, tree.allocator, out);
        defer server.deinit();
        try server.serve(in, &session, .{ .dispatch = Session.dispatch });
    }

    fn alloc(tree: *Tree, name: Str, uid: Str, gid: Str, muid: Str, mode: u32) !*File {
        const a = tree.allocator;
        const f = try a.create(File);
        errdefer a.destroy(f);
        const now: u32 = @intCast(Io.Timestamp.now(tree.io, .real).toSeconds());
        f.* = .{ .tree = tree, .dir = .{ .mode = mode, .atime = now, .mtime = now } };
        errdefer for ([_]Str{ f.dir.name, f.dir.uid, f.dir.gid, f.dir.muid }) |text| a.free(text);
        inline for (.{ "name", "uid", "gid", "muid" }, .{ name, uid, gid, muid }) |field, text| {
            @field(f.dir, field) = try a.dupe(u8, text);
        }
        return f;
    }

    /// Close callers' references and directory cursors first. Release the
    /// tree's references in postorder without recursing on directory depth.
    pub fn deinit(tree: *Tree) void {
        var f = tree.root;
        while (true) {
            if (f.children.pop()) |child| {
                if (child) |c| f = c;
                continue;
            }
            const parent = f.parent.?;
            const root = f == tree.root;
            std.debug.assert(f.refs.load(.acquire) == 1);
            f.closefile();
            if (root) break;
            f = parent;
        }
        tree.allocator.destroy(tree);
    }
};

pub const File = struct {
    tree: *Tree,
    parent: ?*File = null,
    dir: Stat,
    aux: ?*anyopaque = null,
    refs: std.atomic.Value(usize) = .init(1),
    // Append new slots and iterate in reverse, like the C linked list.
    children: std.ArrayList(?*File) = .empty,
    nchild: usize = 0,

    pub fn retain(f: *File) *File {
        _ = f.refs.fetchAdd(1, .monotonic);
        return f;
    }
    pub fn closefile(f: *File) void {
        if (f.refs.fetchSub(1, .acq_rel) != 1) return;
        if (f.tree.destroy) |drop| drop(f);
        const a = f.tree.allocator;
        f.children.deinit(a);
        for ([_]Str{ f.dir.name, f.dir.uid, f.dir.gid, f.dir.muid }) |text| a.free(text);
        a.destroy(f);
    }

    pub fn hasperm(f: *const File, uid: Str, perm: u32) bool {
        const d = f.dir;
        var mask = d.mode & 7;
        if (std.mem.eql(u8, uid, d.uid)) mask |= (d.mode >> 6) & 7;
        if (std.mem.eql(u8, uid, d.gid)) mask |= (d.mode >> 3) & 7;
        return mask & perm == perm;
    }

    /// The parent is borrowed. The caller owns one reference to the child.
    pub fn createfile(parent: *File, name: Str, uid: ?Str, mode: u32, aux: ?*anyopaque) !*File {
        const tree = parent.tree;
        tree.mutex.lockUncancelable(tree.io);
        defer tree.mutex.unlock(tree.io);
        if (parent.dir.qid.kind & 0x80 == 0) return error.CreateInNonDirectory;
        if (parent.parent == null) return error.NoParent;
        var hole: ?usize = null;
        for (parent.children.items, 0..) |slot, i| {
            if (slot) |child| {
                if (std.mem.eql(u8, child.dir.name, name)) return error.FileAlreadyExists;
            } else if (hole == null) {
                hole = i;
            }
        }
        if (hole == null) try parent.children.ensureUnusedCapacity(tree.allocator, 1);
        const f = try tree.alloc(name, uid orelse parent.dir.uid, parent.dir.gid, uid orelse "unknown", mode);
        f.dir.qid = .{ .path = tree.next, .kind = @intCast((mode >> 24) & 0xe0) };
        tree.next +%= 1;
        f.parent = parent;
        f.aux = aux;
        if (hole) |i| parent.children.items[i] = f else parent.children.appendAssumeCapacity(f);
        parent.nchild += 1;
        return f.retain();
    }

    /// Like removefile, consume the caller's reference even on failure.
    pub fn removefile(f: *File) !void {
        defer f.closefile();
        const tree = f.tree;
        tree.mutex.lockUncancelable(tree.io);
        defer tree.mutex.unlock(tree.io);
        const parent = f.parent orelse return error.NoParent;
        if (parent == f) return error.CannotRemoveRoot;
        if (f.nchild != 0) return error.HasChildren;
        for (parent.children.items) |*slot| {
            if (slot.* != f) continue;
            slot.* = null;
            parent.nchild -= 1;
            f.parent = null;
            f.closefile(); // The caller's reference keeps f alive until unlock.
            return;
        }
        unreachable;
    }

    /// Consume the starting reference and return a new one on success.
    pub fn walkfile(start: *File, path: Str) ?*File {
        defer start.closefile();
        const tree = start.tree;
        tree.mutex.lockUncancelable(tree.io);
        defer tree.mutex.unlock(tree.io);
        var f = start;
        var rest = path;
        while (true) {
            const end = std.mem.findScalar(u8, rest, '/') orelse rest.len;
            const elem = rest[0..end];
            if (std.mem.eql(u8, elem, "..")) {
                f = f.parent orelse return null;
            } else {
                for (f.children.items) |slot| {
                    const child = slot orelse continue;
                    if (std.mem.eql(u8, child.dir.name, elem)) {
                        f = child;
                        break;
                    }
                } else return null;
            }
            if (end + 1 >= rest.len) return f.retain();
            rest = rest[end + 1 ..];
        }
    }

    pub fn opendirfile(f: *File) ?Readdir {
        const tree = f.tree;
        tree.mutex.lockUncancelable(tree.io);
        defer tree.mutex.unlock(tree.io);
        if (f.dir.mode & directory == 0) return null;
        return .{ .dir = f.retain(), .remaining = f.children.items.len };
    }
};

pub const Readdir = struct {
    dir: *File,
    remaining: usize,

    pub fn closedirfile(r: *Readdir) void {
        r.dir.closefile();
        r.* = undefined;
    }
    pub fn readdirfile(r: *Readdir, buf: []u8) !usize {
        const tree = r.dir.tree;
        tree.mutex.lockUncancelable(tree.io);
        defer tree.mutex.unlock(tree.io);
        var pos: usize = 0;
        while (r.remaining > 0 and pos + 2 <= buf.len) : (r.remaining -= 1) {
            const f = r.dir.children.items[r.remaining - 1] orelse continue;
            const n = try f.dir.convD2M(buf[pos..]);
            if (n <= 2) break;
            pos += n;
        }
        return pos;
    }
};

const Pool = lib.FidPool(State);
const Server = lib.Responder(Pool.Fid);
const State = struct {
    file: ?*File = null,
    user: Str = "",
    mode: ?u8 = null,
    cursor: ?Readdir = null,
    offset: u64 = 0,

    fn destroy(ref: *Pool.Fid) void {
        if (ref.value.cursor) |*cursor| cursor.closedirfile();
        if (ref.value.file) |file| file.closefile();
        ref.allocator.free(ref.value.user);
    }

    fn canRemove(f: *State) bool {
        const file = f.file.?;
        const tree = file.tree;
        tree.mutex.lockUncancelable(tree.io);
        defer tree.mutex.unlock(tree.io);
        return (file.parent orelse return false).hasperm(f.user, 2);
    }
};

fn failure(reason: Str) Msg {
    return .{ .kind = .Rerror, .ename = reason };
}

fn TreeSession(comptime name: Str) type {
    return struct {
        const Self = @This();
        const denied = "permission denied";
        const botch = "9P protocol botch";

        tree: *Tree,
        fids: Pool,
        buf: [lib.max_frame]u8 = undefined,

        fn walk(s: *Self, req: *Server.Request, t: *const Msg) !Msg {
            const source = req.value.fid.?;
            const f = &source.value;
            if (f.mode != null) return failure("cannot clone open fid");
            if (t.nwalk != 0 and f.file.?.dir.qid.kind & 0x80 == 0) return failure("walk in non-directory");
            const same = t.fid == t.newfid;
            const dest = if (same) source.retain() else try s.fids.alloc(t.newfid) orelse return failure("duplicate fid");
            req.value.newfid = dest;
            var complete = false;
            defer if (!complete and !same) s.fids.remove(t.newfid).?.close();
            if (!same) dest.value.user = try s.tree.allocator.dupe(u8, f.user);
            var result = Msg{ .kind = .Rwalk };
            var file = f.file.?.retain();
            for (t.names[0..t.nwalk]) |elem| {
                file = file.walkfile(elem) orelse return if (result.nwalk == 0) failure("file not found") else result;
                result.qids[result.nwalk] = file.dir.qid;
                result.nwalk += 1;
            }
            if (same) f.file.?.closefile();
            dest.value.file = file;
            complete = true;
            return result;
        }

        fn callbackError(s: *Self, reason: Str) Msg {
            if (reason.len > s.buf.len) return failure("too large");
            @memmove(s.buf[0..reason.len], reason);
            return failure(s.buf[0..reason.len]);
        }

        fn dispatch(s: *Self, server: *Server, req: *Server.Request, t: *const Msg) !?Msg {
            s.tree.service_lock.lockUncancelable(s.tree.io);
            defer s.tree.service_lock.unlock(s.tree.io);
            switch (t.kind) {
                .Tauth => return try lib.rejectAuth(&s.fids, req, t, name),
                .Tattach => {
                    const reply = try lib.attachRoot(&s.fids, req, t, s.tree.root.dir.qid, null);
                    if (reply.kind == .Rattach) {
                        const state = &req.value.fid.?.value;
                        state.user = try s.tree.allocator.dupe(u8, t.uname);
                        state.file = s.tree.root.retain();
                    }
                    return reply;
                },
                .Tclunk, .Tremove => req.value.fid = s.fids.remove(t.fid),
                else => req.value.fid = s.fids.lookup(t.fid),
            }
            const f = &(req.value.fid orelse return failure("unknown fid")).value;
            const file = f.file.?;
            const is_dir = file.dir.qid.kind & 0x80 != 0;
            const hooks = s.tree.callbacks;
            var call = Tree.Call{ .file = file, .user = f.user, .input = t.* };
            switch (t.kind) {
                .Twalk => return try s.walk(req, t),
                .Tstat => return .{ .kind = .Rstat, .stat = file.dir.encode(&s.buf) catch return failure("stat too large") },
                .Tclunk => return .{ .kind = .Rclunk },
                .Topen => {
                    if (f.mode != null) return failure(botch);
                    if (is_dir and t.mode & ~@as(u8, 64) != 0) return failure("is a directory");
                    var perm = ([_]u32{ 4, 2, 6, 1 })[t.mode & 3];
                    if (t.mode & 16 != 0) perm |= 2;
                    if (!file.hasperm(f.user, perm) or (t.mode & 64 != 0 and !f.canRemove())) return failure(denied);
                    const qid = file.dir.qid;
                    if (is_dir) f.cursor = file.opendirfile() orelse return failure("opendirfile failed");
                    if (hooks.open) |open| {
                        if (try open(&call)) |reason| {
                            if (f.cursor) |*cursor| cursor.closedirfile();
                            f.cursor = null;
                            return s.callbackError(reason);
                        }
                    }
                    f.mode = t.mode;
                    return .{ .kind = .Ropen, .qid = qid, .iounit = call.iounit };
                },
                .Tread => {
                    if (t.count > std.math.maxInt(i32)) return failure(botch);
                    if (t.offset > std.math.maxInt(i64) or (is_dir and t.offset != 0 and t.offset != f.offset)) return failure("bad offset");
                    if ((f.mode orelse 3) & 3 == 1) return failure(botch);
                    const count = lib.ReadOnlyFid.readCount(t.count, server.limit);
                    if (!is_dir) {
                        const read = hooks.read orelse return failure("no srv->read");
                        call.input.count = count;
                        call.data = s.buf[0..count];
                        if (try read(&call)) |reason| return s.callbackError(reason);
                        if (call.count > count) return failure(botch);
                        return .{ .kind = .Rread, .data = s.buf[0..call.count] };
                    }
                    const cursor = if (f.cursor) |*c| c else return failure(botch);
                    const n = try cursor.readdirfile(s.buf[0..count]);
                    f.offset = t.offset + n;
                    return .{ .kind = .Rread, .data = s.buf[0..n] };
                },
                .Twrite => {
                    if (t.offset > std.math.maxInt(i64)) return failure(botch);
                    const mode: u32 = f.mode orelse std.math.maxInt(u32);
                    if (mode & 3 != 1 and mode & 3 != 2)
                        return failure(try std.fmt.bufPrint(&s.buf, "write on fid with open mode 0x{x}", .{mode}));
                    const write = hooks.write orelse return failure("no srv->write");
                    call.input.count = lib.ReadOnlyFid.readCount(t.count, server.limit);
                    call.input.data = t.data[0..call.input.count];
                    if (try write(&call)) |reason| return s.callbackError(reason);
                    if (call.count > call.input.count) return failure(botch);
                    file.dir.qid.version +%= 1;
                    return .{ .kind = .Rwrite, .count = call.count };
                },
                .Tcreate => {
                    if (f.mode != null) return failure(botch);
                    if (!is_dir) return failure("create in non-directory");
                    if (!file.hasperm(f.user, 2)) return failure(denied);
                    const create = hooks.create orelse return failure("create prohibited");
                    defer if (call.created) |c| c.closefile();
                    if (try create(&call)) |reason| return s.callbackError(reason);
                    const child = call.created orelse return failure(botch);
                    call.created = null;
                    file.closefile();
                    f.file = child;
                    f.mode = t.mode;
                    return .{ .kind = .Rcreate, .qid = child.dir.qid, .iounit = call.iounit };
                },
                .Tremove => {
                    if (!f.canRemove()) return failure(denied);
                    file.retain().removefile() catch |err| {
                        const reason: Str = switch (err) {
                            error.HasChildren => "has children",
                            error.NoParent => "no parent",
                            error.CannotRemoveRoot => "cannot remove root",
                        };
                        const n = try @import("format.zig").snprint(s.buf[0..128], "remove %s: %s", &.{ .{ .str = file.dir.name }, .{ .str = reason } });
                        return failure(s.buf[0..n]);
                    };
                    return .{ .kind = .Rremove };
                },
                .Twstat => return failure("wstat prohibited"),
                else => return failure(botch),
            }
        }
    };
}
