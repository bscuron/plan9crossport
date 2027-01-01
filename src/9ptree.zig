// In-memory file trees from lib9p/file.c and uid.c.
const std = @import("std");
const Io = std.Io;
const getuser = @import("environment.zig").getuser;
const p = @import("ninep.zig");
const lib = @import("lib9p.zig");
const post9p = @import("post9p.zig");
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
        /// Called once before and after each connection with its current msize.
        start: ?*const fn (*Tree, u32) void = null,
        end: ?*const fn (*Tree, u32) void = null,
        /// Cleanup receives borrowed fields at final release, possibly
        /// under a server lock. Do not re-enter the responder here.
        destroyfid: ?*const fn (*Tree, FidInfo) void = null,
        destroyreq: ?*const fn (*Tree, RequestInfo) void = null,
        /// Handles Tauth and reads and writes on its fid. The service
        /// must still validate the resulting state in its attach handler.
        auth: ?*const fn (*AuthCall) anyerror!?Str = null,
        attach: ?Handler = null,
        open: ?Handler = null,
        create: ?Handler = null,
        read: ?Handler = null,
        write: ?Handler = null,
        stat: ?Handler = null,
        wstat: ?Handler = null,
        remove: ?Handler = null,
    };

    pub const FidInfo = struct {
        id: u32,
        file: ?*File,
        user: Str,
        mode: ?u8,
        aux: ?*anyopaque,
    };
    pub const RequestInfo = struct {
        tag: u16,
        input: ?*const Msg,
        responded: bool,
        aux: ?*anyopaque,
    };

    /// Handler-owned state for this fid and for the current request.
    /// The corresponding destroy hook can release it after the last use.
    pub const Aux = struct {
        fid: *?*anyopaque,
        request: *?*anyopaque,

        fn init(req: *Server.Request) Aux {
            const ref = req.value.fid orelse req.value.afid.?;
            return .{ .fid = &ref.aux, .request = &req.aux };
        }
    };

    /// Per-authentication-fid state. A Tauth callback sets the reply qid
    /// and any open mode needed for subsequent reads and writes. Cleanup
    /// runs even on failed authentication and connection teardown.
    pub const Auth = struct {
        qid: p.Qid = .{},
        mode: ?u8 = null,
        aux: ?*anyopaque = null,
        destroy: ?*const fn (*Auth) void = null,
    };
    pub const AuthCall = struct {
        aux: Aux,
        tree: *Tree,
        auth: *Auth,
        input: Msg,
        user: Str,
        data: []u8 = &.{},
        count: u32 = 0,
    };

    /// Borrowed for a single callback. Read handlers fill data and set count.
    /// Write handlers set count. Create handlers transfer a new file reference
    /// in created. The server uses that file as the open fid on success.
    /// Stat may edit dir for the reply. Wstat receives the validated changes
    /// in dir and applies them to file. Remove may veto the default unlink.
    /// Attach receives the root in file and may transfer a different file
    /// reference in attached. The optional afid is borrowed for this call.
    pub const Call = struct {
        aux: Aux,
        // The user is the name supplied by the client. A regular fid
        // referenced by number has a file but no authentication state.
        afid: ?struct { user: Str, file: ?*File, auth: ?*Auth } = null,
        attached: ?*File = null,
        dir: Stat = .{},
        file: *File,
        user: Str,
        input: Msg,
        data: []u8 = &.{},
        count: u32 = 0,
        iounit: u32 = 0,
        created: ?*File = null,
    };

    /// alloctree defaults the owner to getuser() and the group to the owner.
    pub fn init(io: Io, a: std.mem.Allocator, uid: ?Str, gid: ?Str, mode: u32, destroy: ?Destroy) !*Tree {
        const tree = try a.create(Tree);
        errdefer a.destroy(tree);
        tree.* = .{ .io = io, .allocator = a, .root = undefined, .destroy = destroy };
        var user_buf: [64]u8 = undefined;
        const owner = uid orelse getuser(io, &user_buf);
        const root = try tree.alloc("/", owner, gid orelse owner, owner, mode | directory);
        root.dir.qid.kind = 0x80;
        root.parent = root;
        tree.root = root;
        return tree;
    }

    /// Serve one connection. The caller retains the tree. Dispatch is
    /// serialized across connections, with transport I/O outside the lock.
    pub fn serve(tree: *Tree, comptime name: Str, in: *Io.Reader, out: *Io.Writer) !void {
        return tree.serveWithLong(name, in, out, c_ulong);
    }

    /// Named service branch of threadpostmountsrv. Publish synchronously
    /// so clients can dial immediately. Await or cancel the worker before
    /// freeing the shared tree. Each client gets its own fid and tag pools.
    pub fn post(tree: *Tree, comptime name: Str, user: Str, env: *const std.process.Environ.Map) !Io.Future(anyerror!void) {
        const Worker = struct {
            fn session(shared: *Tree, in: *Io.Reader, out: *Io.Writer) !void {
                try shared.serve(name, in, out);
            }

            fn run(shared: *Tree, posted: post9p.Service) anyerror!void {
                var service = posted;
                defer service.deinit(shared.io);
                try service.run(shared.io, shared, session);
            }
        };
        var service = try post9p.listen(tree.io, tree.allocator, user, env, name);
        errdefer service.deinit(tree.io);
        return tree.io.concurrent(Worker.run, .{ tree, service });
    }

    fn serveWithLong(tree: *Tree, comptime name: Str, in: *Io.Reader, out: *Io.Writer, comptime ULong: type) !void {
        const Session = TreeSession(name, ULong);
        var session = Session{
            .tree = tree,
            .fids = .{ .io = tree.io, .allocator = tree.allocator, .destroy = State.destroy, .context = tree },
        };
        defer session.fids.deinit();
        var server = Server.init(tree.io, tree.allocator, out);
        defer server.deinit();
        if (tree.callbacks.destroyreq != null) {
            server.requests.destroy = destroyRequest;
            server.requests.context = tree;
        }
        try server.serve(in, &session, .{ .start = Session.start, .end = Session.end, .dispatch = Session.dispatch });
    }

    fn destroyRequest(req: *Server.Request) void {
        const tree: *Tree = @ptrCast(@alignCast(req.context.?));
        tree.callbacks.destroyreq.?(tree, .{
            .tag = req.id,
            .input = if (req.value.bytes != null or req.value.kind == .Tflush) &req.value.input else null,
            .responded = req.value.responded,
            .aux = req.aux,
        });
    }

    fn alloc(tree: *Tree, name: Str, uid: Str, gid: Str, muid: Str, mode: u32) !*File {
        const a = tree.allocator;
        const f = try a.create(File);
        errdefer a.destroy(f);
        const now: u32 = @intCast(Io.Timestamp.now(tree.io, .real).toSeconds());
        f.* = .{ .tree = tree, .dir = .{ .mode = mode, .atime = now, .mtime = now } };
        errdefer for ([_]Str{ f.dir.name, f.dir.uid, f.dir.gid, f.dir.muid }) |text| a.free(text);
        inline for (.{ "name", "uid", "gid", "muid" }, .{ name, uid, gid, muid }) |field, text| {
            @field(f.dir, field) = try a.dupe(u8, std.mem.sliceTo(text, 0));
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

    pub fn hasperm(f: *const File, user: Str, perm: u32) bool {
        const uid = std.mem.sliceTo(user, 0);
        const d = f.dir;
        var mask = d.mode & 7;
        if (std.mem.eql(u8, uid, d.uid)) mask |= (d.mode >> 6) & 7;
        if (std.mem.eql(u8, uid, d.gid)) mask |= (d.mode >> 3) & 7;
        return mask & perm == perm;
    }

    /// The parent is borrowed. The caller owns one reference to the child.
    pub fn createfile(parent: *File, filename: Str, uid: ?Str, mode: u32, aux: ?*anyopaque) !*File {
        const name = std.mem.sliceTo(filename, 0);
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
        var rest = std.mem.sliceTo(path, 0);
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
    auth: ?Tree.Auth = null,
    file: ?*File = null,
    user: Str = "",
    mode: ?u8 = null,
    cursor: ?Readdir = null,
    offset: u64 = 0,

    fn destroy(ref: *Pool.Fid) void {
        if (ref.value.cursor) |*cursor| cursor.closedirfile();
        const tree: *Tree = @ptrCast(@alignCast(ref.context.?));
        if (tree.callbacks.destroyfid) |drop| drop(tree, .{
            .id = ref.id,
            .user = ref.value.user,
            .mode = if (ref.value.auth) |a| a.mode else ref.value.mode,
            .file = ref.value.file,
            .aux = ref.aux,
        });
        if (ref.value.auth) |*auth| {
            if (auth.destroy) |drop| drop(auth);
        }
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

fn TreeSession(comptime name: Str, comptime ULong: type) type {
    return struct {
        const Self = @This();
        const denied = "permission denied";
        const botch = "9P protocol botch";

        tree: *Tree,
        fids: Pool,
        buf: [lib.max_frame]u8 = undefined,

        fn start(s: *Self, server: *Server) !void {
            if (s.tree.callbacks.start) |hook| {
                s.tree.service_lock.lockUncancelable(s.tree.io);
                defer s.tree.service_lock.unlock(s.tree.io);
                hook(s.tree, server.limit);
            }
        }

        fn end(s: *Self, server: *Server) void {
            if (s.tree.callbacks.end) |hook| {
                s.tree.service_lock.lockUncancelable(s.tree.io);
                defer s.tree.service_lock.unlock(s.tree.io);
                hook(s.tree, server.limit);
            }
        }

        fn authenticate(s: *Self, req: *Server.Request, t: *const Msg) !Msg {
            const hook = s.tree.callbacks.auth orelse return lib.rejectAuth(&s.fids, req, t, name);
            const afid = try s.fids.alloc(t.afid) orelse return failure("duplicate fid");
            req.value.afid = afid;
            afid.value.user = try s.tree.allocator.dupe(u8, t.uname);
            afid.value.auth = .{};
            const auth = &afid.value.auth.?;
            var call = Tree.AuthCall{ .aux = .init(req), .tree = s.tree, .auth = auth, .input = t.*, .user = afid.value.user };
            if (try hook(&call)) |reason| {
                s.fids.remove(t.afid).?.close();
                return s.callbackError(reason);
            }
            return .{ .kind = .Rauth, .qid = auth.qid };
        }

        fn authOperation(s: *Self, server: *Server, req: *Server.Request, f: *State, t: *const Msg) !Msg {
            const auth = &f.auth.?;
            const mode: u32 = auth.mode orelse std.math.maxInt(u32);
            var call = Tree.AuthCall{ .aux = .init(req), .tree = s.tree, .auth = auth, .input = t.*, .user = f.user };
            const count = lib.ReadOnlyFid.readCount(t.count, server.limit);
            switch (t.kind) {
                .Tread => {
                    if (t.count > std.math.maxInt(i32)) return failure(botch);
                    if (t.offset > std.math.maxInt(i64)) return failure("bad offset");
                    if (mode & 3 == 1) return failure(botch);
                    call.data = s.buf[0..count];
                },
                .Twrite => {
                    if (t.offset > std.math.maxInt(i64)) return failure(botch);
                    if (mode & 3 != 1 and mode & 3 != 2)
                        return failure(try std.fmt.bufPrint(&s.buf, "write on fid with open mode 0x{x}", .{mode}));
                    call.input.data = t.data[0..count];
                },
                .Topen => {
                    if (auth.mode != null) return failure(botch);
                    auth.mode = t.mode;
                    return .{ .kind = .Ropen, .qid = auth.qid };
                },
                .Twalk => return failure(if (auth.mode != null) "cannot clone open fid" else "walk in non-directory"),
                .Tcreate => return failure(if (auth.mode != null) botch else "create in non-directory"),
                .Tstat => return failure("stat prohibited"),
                .Twstat => return failure("wstat prohibited"),
                .Tremove => return failure("remove prohibited"),
                .Tclunk => return .{ .kind = .Rclunk },
                else => return failure(botch),
            }
            call.input.count = count;
            if (try s.tree.callbacks.auth.?(&call)) |reason| return s.callbackError(reason);
            if (call.count > count) return failure(botch);
            if (t.kind == .Tread) return .{ .kind = .Rread, .data = s.buf[0..call.count] };
            return .{ .kind = .Rwrite, .count = call.count };
        }

        fn attach(s: *Self, req: *Server.Request, t: *const Msg) !Msg {
            var reply = try lib.attachRoot(&s.fids, req, t, s.tree.root.dir.qid, null);
            if (reply.kind != .Rattach) return reply;
            const state = &req.value.fid.?.value;
            state.user = try s.tree.allocator.dupe(u8, t.uname);
            state.file = s.tree.root.retain();
            if (s.tree.callbacks.attach) |hook| {
                var call = Tree.Call{ .aux = .init(req), .file = state.file.?, .user = state.user, .input = t.* };
                defer if (call.attached) |f| f.closefile();
                if (req.value.afid) |afid| call.afid = .{
                    .user = afid.value.user,
                    .file = afid.value.file,
                    .auth = if (afid.value.auth) |*a| a else null,
                };
                if (try hook(&call)) |reason| {
                    s.fids.remove(t.fid).?.close();
                    return s.callbackError(reason);
                }
                if (call.attached) |f| {
                    state.file.?.closefile();
                    state.file = f;
                    call.attached = null;
                    reply.qid = f.dir.qid;
                }
            }
            return reply;
        }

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
                .Tauth => return try s.authenticate(req, t),
                .Tattach => return try s.attach(req, t),
                .Tclunk, .Tremove => req.value.fid = s.fids.remove(t.fid),
                else => req.value.fid = s.fids.lookup(t.fid),
            }
            const f = &(req.value.fid orelse return failure("unknown fid")).value;
            if (f.auth != null) return try s.authOperation(server, req, f, t);
            const file = f.file.?;
            const is_dir = file.dir.qid.kind & 0x80 != 0;
            const hooks = s.tree.callbacks;
            var call = Tree.Call{ .aux = .init(req), .file = file, .user = f.user, .input = t.* };
            switch (t.kind) {
                .Twalk => return try s.walk(req, t),
                .Tstat => {
                    call.dir = file.dir;
                    if (hooks.stat) |stat| {
                        if (try stat(&call)) |reason| return s.callbackError(reason);
                    }
                    const n = try call.dir.convD2M(&s.buf);
                    if (n <= 2) return failure("stat too large");
                    return .{ .kind = .Rstat, .stat = s.buf[0..n] };
                },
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
                    if (hooks.remove) |remove| {
                        if (try remove(&call)) |reason| return s.callbackError(reason);
                    }
                    // rremove clears the file even when unlinking fails.
                    // Keep it alive while formatting the error.
                    defer {
                        f.file = null;
                        file.closefile();
                    }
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
                .Twstat => {
                    const wstat = hooks.wstat orelse return failure("wstat prohibited");
                    if (t.stat.len != 0) {
                        const decoded = Stat.convM2D(t.stat, &s.buf) catch return failure("bad directory in wstat");
                        if (decoded.consumed != t.stat.len) return failure("bad directory in wstat");
                        call.dir = decoded.entry;
                        inline for (.{ "name", "uid", "gid", "muid" }) |key| {
                            @field(call.dir, key) = std.mem.sliceTo(@field(call.dir, key), 0);
                        }
                    }
                    // A zero-length convM2D returns zero, matching nstat,
                    // and leaves the zeroed Dir for swstat's type check.
                    const d = call.dir;
                    if (~d.kind != 0) return failure("wstat -- attempt to change type");
                    if (~d.dev != 0) return failure("wstat -- attempt to change dev");
                    // lib9p complements Qid.vers as an unsigned long after
                    // widening the 32-bit wire value, including on LP64.
                    if (~d.qid.kind != 0 or ~@as(ULong, d.qid.version) != 0 or ~d.qid.path != 0)
                        return failure("wstat -- attempt to change qid");
                    if (d.muid.len != 0) return failure("wstat -- attempt to change muid");
                    if (~@as(ULong, d.mode) != 0 and (d.mode & directory != 0) != is_dir)
                        return failure("wstat -- attempt to change DMDIR bit");
                    if (try wstat(&call)) |reason| return s.callbackError(reason);
                    return .{ .kind = .Rwstat };
                },
                else => return failure(botch),
            }
        }
    };
}

test "lib9p tree validates wstat with native unsigned long width before calling hooks" {
    try checkMetadata(c_ulong);
    if (@sizeOf(c_ulong) != 4) try checkMetadata(u32);
}

fn checkMetadata(comptime ULong: type) !void {
    const t = std.testing;
    const Hooks = struct {
        fn stat(c: *Tree.Call) !?Str {
            c.dir.length += 7;
            return null;
        }
        fn wstat(c: *Tree.Call) !?Str {
            if (c.dir.length == 42) return "wstat denied";
            if (c.dir.length != std.math.maxInt(u64)) c.file.dir.length = c.dir.length;
            return null;
        }
        fn remove(c: *Tree.Call) !?Str {
            if (c.file.dir.length == 0) return "remove denied";
            return null;
        }
    };
    const tree = try Tree.init(t.io, t.allocator, "ann", "staff", 0o755, null);
    defer tree.deinit();
    tree.callbacks = .{ .stat = Hooks.stat, .wstat = Hooks.wstat, .remove = Hooks.remove };
    (try tree.root.createfile("x", "ann", 0o600, null)).closefile();
    const y = try tree.root.createfile("y", "ann", 0o600, null);
    y.dir.length = 1;
    y.closefile();

    const wide = @sizeOf(ULong) > 4;
    const qid_error = "wstat -- attempt to change qid";
    const bad_type = "wstat -- attempt to change type";
    var changes: [10]Stat = @splat(Stat.nulldir());
    changes[0].kind = 1;
    changes[0].dev = 2;
    changes[1].dev = 2;
    changes[2].qid.kind = 0;
    changes[3].qid.version = 1;
    changes[4].qid.path = 0;
    changes[5].muid = "ann";
    changes[6].mode = directory;
    changes[8].length = 42;
    changes[9].length = 12;
    var encoded: [10][64]u8 = undefined;
    var updates: [10]Msg = undefined;
    for (changes, &encoded, &updates) |change, *buf, *msg| {
        msg.* = .{ .kind = .Twstat, .fid = 2, .stat = try change.encode(buf) };
    }
    updates[7].stat = encoded[7][0 .. updates[7].stat.len + 1];
    encoded[7][updates[7].stat.len - 1] = 'x';
    encoded[9][0] = 1; // convM2D ignores the inner size word.
    var walk = Msg{ .kind = .Twalk, .fid = 1, .newfid = 2, .nwalk = 1 };
    walk.names[0] = "x";
    var second = walk;
    second.names[0] = "y";
    second.newfid = 3;
    const stat = Msg{ .kind = .Tstat, .fid = 2 };
    const remove = Msg{ .kind = .Tremove, .fid = 2 };
    const cases = [_]struct { Msg, p.Kind, Str }{
        .{ .{ .kind = .Tversion, .version = "9P2000", .msize = 256 }, .Rversion, "" },
        .{ .{ .kind = .Tattach, .fid = 1, .uname = "ann" }, .Rattach, "" },
        .{ walk, .Rwalk, "" },
        .{ stat, .Rstat, "" },
        .{ remove, .Rerror, "remove denied" },
        .{ stat, .Rerror, "unknown fid" },
        .{ walk, .Rwalk, "" },
        .{ .{ .kind = .Twstat, .fid = 2 }, .Rerror, bad_type },
        .{ updates[0], .Rerror, bad_type },
        .{ updates[1], .Rerror, "wstat -- attempt to change dev" },
        .{ updates[2], .Rerror, qid_error },
        .{ updates[3], .Rerror, qid_error },
        .{ updates[4], .Rerror, qid_error },
        .{ updates[5], .Rerror, if (wide) qid_error else "wstat -- attempt to change muid" },
        .{ updates[6], .Rerror, if (wide) qid_error else "wstat -- attempt to change DMDIR bit" },
        .{ updates[7], .Rerror, "bad directory in wstat" },
        .{ updates[8], .Rerror, if (wide) qid_error else "wstat denied" },
        .{ updates[9], if (wide) .Rerror else .Rwstat, if (wide) qid_error else "" },
        .{ stat, .Rstat, "" },
        .{ remove, if (wide) .Rerror else .Rremove, if (wide) "remove denied" else "" },
        .{ walk, if (wide) .Rwalk else .Rerror, if (wide) "" else "file not found" },
        .{ second, .Rwalk, "" },
        .{ .{ .kind = .Tremove, .fid = 3 }, .Rremove, "" },
        .{ second, .Rerror, "file not found" },
    };
    var wire: [2048]u8 = undefined;
    var len: usize = 0;
    for (cases) |case| len += (try case[0].encode(wire[len..])).len;
    var input = Io.Reader.fixed(wire[0..len]);
    var output = Io.Writer.Allocating.init(t.allocator);
    defer output.deinit();
    try tree.serveWithLong("tree", &input, &output.writer, ULong);
    var replies = Io.Reader.fixed(output.written());
    var first_stat = true;
    for (cases) |case| {
        const msg = (try lib.receive(&replies, &wire)).?;
        try t.expectEqual(case[1], msg.kind);
        if (msg.kind == .Rerror) try t.expectEqualStrings(case[2], msg.ename);
        if (msg.kind == .Rstat) {
            const result = try Stat.decode(msg.stat);
            try t.expectEqual(if (first_stat or wide) @as(u64, 7) else 19, result.length);
            first_stat = false;
        }
    }
    try t.expectEqual(0, replies.bufferedLen());
}

test "lib9p tree lifecycle and attach callbacks see allocated fids and negotiated sizes" {
    const t = std.testing;
    const Hooks = struct {
        initial: u32 = 0,
        final: u32 = 0,
        calls: u32 = 0,

        fn state(tree: *Tree) *@This() {
            return @ptrCast(@alignCast(tree.root.aux.?));
        }
        fn start(tree: *Tree, size: u32) void {
            state(tree).initial = size;
        }
        fn end(tree: *Tree, size: u32) void {
            state(tree).final = size;
        }
        fn attach(c: *Tree.Call) !?Str {
            const h = state(c.file.tree);
            try t.expectEqual(lib.max_frame, h.initial);
            try t.expectEqual(0, h.final);
            try t.expectEqualStrings("/", c.file.dir.name);
            h.calls += 1;
            if (c.input.aname.len == 0) return null;
            const auth = c.afid orelse return "attach rejected";
            if (!std.mem.eql(u8, auth.user, "ann")) return "attach rejected";
            c.attached = c.file.retain().walkfile(c.input.aname) orelse return "unknown tree";
            return null;
        }
    };
    var h = Hooks{};
    const tree = try Tree.init(t.io, t.allocator, "ann", "staff", 0o755, null);
    defer tree.deinit();
    tree.root.aux = &h;
    tree.callbacks = .{ .start = Hooks.start, .end = Hooks.end, .attach = Hooks.attach };
    (try tree.root.createfile("x", "ann", 0o600, null)).closefile();
    (try tree.root.createfile("private", "ann", directory | 0o700, null)).closefile();

    const open = Msg{ .kind = .Topen, .fid = 2 };
    const cases = [_]struct { Msg, p.Kind, Str }{
        .{ .{ .kind = .Tversion, .msize = 256, .version = "9P2000" }, .Rversion, "" },
        .{ .{ .kind = .Tattach, .fid = 1, .uname = "ann" }, .Rattach, "" },
        .{ .{ .kind = .Tattach, .fid = 2, .uname = "bob", .aname = "private", .afid = 99 }, .Rerror, "unknown fid" },
        .{ .{ .kind = .Tattach, .fid = 2, .uname = "bob", .aname = "private" }, .Rerror, "attach rejected" },
        .{ .{ .kind = .Tattach, .fid = 2, .uname = "bob", .aname = "private", .afid = 1 }, .Rattach, "" },
        .{ .{ .kind = .Tattach, .fid = 2, .uname = "bob", .aname = "private", .afid = 77 }, .Rerror, "duplicate fid" },
        .{ .{ .kind = .Tstat, .fid = 2 }, .Rstat, "private" },
        .{ open, .Rerror, "permission denied" },
        .{ .{ .kind = .Tclunk, .fid = 2 }, .Rclunk, "" },
        .{ .{ .kind = .Tattach, .fid = 2, .uname = "ann", .aname = "private", .afid = 1 }, .Rattach, "" },
        .{ open, .Ropen, "" },
    };
    var wire: [512]u8 = undefined;
    var len: usize = 0;
    for (cases) |case| len += (try case[0].encode(wire[len..])).len;
    var input = Io.Reader.fixed(wire[0..len]);
    var output = Io.Writer.Allocating.init(t.allocator);
    defer output.deinit();
    try tree.serve("tree", &input, &output.writer);
    try t.expectEqual(4, h.calls);
    try t.expectEqual(256, h.final);
    var replies = Io.Reader.fixed(output.written());
    for (cases) |case| {
        const msg = (try lib.receive(&replies, &wire)).?;
        try t.expectEqual(case[1], msg.kind);
        switch (msg.kind) {
            .Rerror => try t.expectEqualStrings(case[2], msg.ename),
            .Rstat => try t.expectEqualStrings(case[2], (try Stat.decode(msg.stat)).name),
            .Rattach => try t.expectEqual(@intFromBool(case[0].aname.len != 0), msg.qid.path),
            else => {},
        }
    }
    try t.expectEqual(0, replies.bufferedLen());
}

test "lib9p auth fids survive rejected attaches and are destroyed on rejection, clunk and remove" {
    const t = std.testing;
    const Hooks = struct {
        var destroyed: usize = 0;
        fn drop(a: *Tree.Auth) void {
            destroyed += 1;
            if (a.aux) |ptr| t.allocator.destroy(@as(*bool, @ptrCast(ptr)));
        }
        fn auth(c: *Tree.AuthCall) !?Str {
            switch (c.input.kind) {
                .Tauth => {
                    c.auth.destroy = drop;
                    if (!std.mem.eql(u8, c.user, "ann")) return "auth rejected";
                    const written = try t.allocator.create(bool);
                    written.* = false;
                    c.auth.aux = written;
                    c.auth.mode = 2;
                    c.auth.qid = .{ .kind = 8, .path = 99 };
                },
                .Tread => {
                    const result = lib.readStr("hello", c.input.offset, c.input.count);
                    @memcpy(c.data[0..result.len], result);
                    c.count = @intCast(result.len);
                },
                .Twrite => {
                    try t.expectEqual(104, c.input.data.len);
                    const written: *bool = @ptrCast(c.auth.aux.?);
                    written.* = true;
                    c.count = c.input.count;
                },
                else => return error.UnexpectedMessage,
            }
            return null;
        }
        fn attach(c: *Tree.Call) !?Str {
            const afid = c.afid orelse return "attach rejected";
            const a = afid.auth orelse return "attach rejected";
            const written: *bool = @ptrCast(a.aux.?);
            if (!written.* or !std.mem.eql(u8, afid.user, c.user)) return "attach rejected";
            return null;
        }
    };
    Hooks.destroyed = 0;
    const tree = try Tree.init(t.io, t.allocator, "ann", "staff", 0o755, null);
    defer tree.deinit();
    tree.callbacks = .{ .auth = Hooks.auth, .attach = Hooks.attach };
    const auth = Msg{ .kind = .Tauth, .afid = 1, .uname = "ann" };
    const attach = Msg{ .kind = .Tattach, .fid = 2, .afid = 1, .uname = "ann" };
    const payload: [105]u8 = @splat('x');
    const cases = [_]struct { Msg, p.Kind, Str }{
        .{ .{ .kind = .Tversion, .msize = 128, .version = "9P2000" }, .Rversion, "" },
        .{ .{ .kind = .Tauth, .afid = 1, .uname = "bob" }, .Rerror, "auth rejected" },
        .{ auth, .Rauth, "" },
        .{ auth, .Rerror, "duplicate fid" },
        .{ attach, .Rerror, "attach rejected" },
        .{ .{ .kind = .Tread, .fid = 1, .offset = 1, .count = 3 }, .Rread, "ell" },
        .{ .{ .kind = .Twrite, .fid = 1, .data = &payload }, .Rwrite, "" },
        .{ .{ .kind = .Tattach, .fid = 2, .afid = 1, .uname = "bob" }, .Rerror, "attach rejected" },
        .{ attach, .Rattach, "" },
        .{ .{ .kind = .Topen, .fid = 1, .mode = 2 }, .Rerror, "9P protocol botch" },
        .{ .{ .kind = .Tstat, .fid = 1 }, .Rerror, "stat prohibited" },
        .{ .{ .kind = .Twalk, .fid = 1, .newfid = 3 }, .Rerror, "cannot clone open fid" },
        .{ .{ .kind = .Tclunk, .fid = 1 }, .Rclunk, "" },
        .{ .{ .kind = .Tclunk, .fid = 2 }, .Rclunk, "" },
        .{ attach, .Rerror, "unknown fid" },
        .{ auth, .Rauth, "" },
        .{ .{ .kind = .Tremove, .fid = 1 }, .Rerror, "remove prohibited" },
    };
    var wire: [1024]u8 = undefined;
    var len: usize = 0;
    for (cases) |case| len += (try case[0].encode(wire[len..])).len;
    var input = Io.Reader.fixed(wire[0..len]);
    var output = Io.Writer.Allocating.init(t.allocator);
    defer output.deinit();
    try tree.serve("tree", &input, &output.writer);
    try t.expectEqual(3, Hooks.destroyed);
    var replies = Io.Reader.fixed(output.written());
    for (cases) |case| {
        const msg = (try lib.receive(&replies, &wire)).?;
        try t.expectEqual(case[1], msg.kind);
        switch (msg.kind) {
            .Rerror => try t.expectEqualStrings(case[2], msg.ename),
            .Rauth => try t.expectEqual(p.Qid{ .kind = 8, .path = 99 }, msg.qid),
            .Rread => try t.expectEqualStrings(case[2], msg.data),
            .Rwrite => try t.expectEqual(104, msg.count),
            else => {},
        }
    }
    try t.expectEqual(0, replies.bufferedLen());
}

test "tree destruction hooks see auxiliary state and C file release ordering" {
    const t = std.testing;
    const Hooks = struct {
        var log: [15]u8 = undefined;
        var n: usize = 0;
        var markers = [_]u8{ 'A', 'a', 'O', 'o' };

        fn record(c: u8) void {
            log[n] = c;
            n += 1;
        }
        fn attach(c: *Tree.Call) !?Str {
            c.aux.fid.* = &markers[0];
            c.aux.request.* = &markers[1];
            return null;
        }
        fn open(c: *Tree.Call) !?Str {
            try t.expect(c.aux.fid.* == null);
            c.aux.fid.* = &markers[2];
            c.aux.request.* = &markers[3];
            return null;
        }
        fn dropFile(file: *File) void {
            if (std.mem.eql(u8, file.dir.name, "x")) record('x');
        }
        fn dropFid(_: *Tree, f: Tree.FidInfo) void {
            if (f.aux) |ptr| {
                std.debug.assert(std.mem.eql(u8, f.user, "ann"));
                if (f.id == 2) {
                    std.debug.assert(f.mode.? == 0 and std.mem.eql(u8, f.file.?.dir.name, "x"));
                } else std.debug.assert(f.file == null);
                record(@as(*u8, @ptrCast(ptr)).*);
            } else {
                std.debug.assert(f.file == null);
                record(if (f.user.len == 0) 'D' else 'R');
            }
        }
        fn dropRequest(_: *Tree, r: Tree.RequestInfo) void {
            std.debug.assert(r.responded and r.input.?.tag == r.tag);
            if (r.aux) |ptr| {
                record(@as(*u8, @ptrCast(ptr)).*);
            } else record(if (r.input.?.kind == .Tflush) 'F' else @intCast('0' + r.tag));
        }
    };
    Hooks.n = 0;
    const tree = try Tree.init(t.io, t.allocator, "ann", "staff", 0o755, Hooks.dropFile);
    defer tree.deinit();
    tree.callbacks = .{ .attach = Hooks.attach, .open = Hooks.open, .destroyfid = Hooks.dropFid, .destroyreq = Hooks.dropRequest };
    (try tree.root.createfile("x", "ann", 0o600, null)).closefile();
    const attach = Msg{ .kind = .Tattach, .fid = 1, .uname = "ann" };
    var walk = Msg{ .kind = .Twalk, .fid = 1, .newfid = 2, .nwalk = 1 };
    walk.names[0] = "x";
    var wire: [512]u8 = undefined;
    var len: usize = 0;
    for ([_]Msg{
        .{ .kind = .Tversion, .msize = 128, .version = "9P2000" },
        attach,
        attach,
        walk,
        .{ .kind = .Topen, .fid = 2 },
        .{ .kind = .Tclunk, .fid = 2 },
        walk,
        .{ .kind = .Tremove, .fid = 2 },
        .{ .kind = .Tremove, .fid = 1 },
        .{ .kind = .Tflush, .oldtag = 2 },
    }, 1..) |msg, tag| {
        var request = msg;
        request.tag = @intCast(tag);
        len += (try request.encode(wire[len..])).len;
    }
    var input = Io.Reader.fixed(wire[0..len]);
    var output = Io.Writer.Allocating.init(t.allocator);
    defer output.deinit();
    try tree.serve("tree", &input, &output.writer);
    try t.expectEqualStrings("1aD34oO67xR8A9F", Hooks.log[0..Hooks.n]);
}

test "lib9p alloctree defaults missing owners and groups independently" {
    const t = std.testing;
    var buf: [64]u8 = undefined;
    const user = getuser(t.io, &buf);
    for ([_]?Str{ null, "staff", "" }) |group| {
        const tree = try Tree.init(t.io, t.allocator, null, group, 0o755, null);
        defer tree.deinit();
        const d = tree.root.dir;
        try t.expectEqualStrings(user, d.uid);
        try t.expectEqualStrings(user, d.muid);
        try t.expectEqualStrings(group orelse user, d.gid);
    }
}

test "lib9p file helpers use C names for creation, permissions and walk" {
    const t = std.testing;
    const tree = try Tree.init(t.io, t.allocator, "ann\x00tail", "staff\x00tail", 0o755, null);
    defer tree.deinit();
    const file = try tree.root.createfile("report\x00suffix", "bob\x00tail", 0o640, null);
    defer file.closefile();
    try t.expectEqualStrings("ann", tree.root.dir.uid);
    try t.expectEqualStrings("report", file.dir.name);
    try t.expectEqualStrings("bob", file.dir.muid);
    try t.expect(file.hasperm("bob\x00ignored", 6));
    try t.expect(file.hasperm("staff", 4));
    try t.expectError(error.FileAlreadyExists, tree.root.createfile("report\x00other", null, 0o600, null));
    const walked = tree.root.retain().walkfile("report\x00/other") orelse return error.FileNotFound;
    defer walked.closefile();
    try t.expectEqual(file, walked);
}

test "lib9p posted tree publishes before return and isolates clients until cancellation" {
    if (!Io.net.has_unix_sockets) return error.SkipZigTest;
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const ns = try std.fs.path.join(t.allocator, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path });
    defer t.allocator.free(ns);
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    try env.put("NAMESPACE", ns);
    const path = try std.fs.path.join(t.allocator, &.{ ns, "tree" });
    defer t.allocator.free(path);
    const addr = try Io.net.UnixAddress.init(path);
    const tree = try Tree.init(t.io, t.allocator, "ann", null, 0o755, null);
    defer tree.deinit();
    const file = try tree.root.createfile("file", null, 0o644, null);
    defer file.closefile();
    {
        var worker = try tree.post("tree", "ann", &env);
        defer worker.cancel(t.io) catch {};
        try t.expectError(error.AddressInUse, tree.post("tree", "ann", &env));
        const first = try addr.connect(t.io);
        defer first.close(t.io);
        const second = try addr.connect(t.io);
        defer second.close(t.io);
        for ([_]Io.net.Stream{ first, second }) |stream| {
            var rb: [512]u8 = undefined;
            var wb: [512]u8 = undefined;
            var frame: [512]u8 = undefined;
            var in = stream.reader(t.io, &rb);
            var out = stream.writer(t.io, &wb);
            const attach = Msg{ .kind = .Tattach, .fid = 1, .uname = "ann" };
            try lib.send(&out.interface, try attach.encode(&frame));
            try t.expectEqual(p.Kind.Rattach, (try lib.receive(&in.interface, &frame)).?.kind);
            var walk = Msg{ .kind = .Twalk, .fid = 1, .newfid = 2, .nwalk = 1 };
            walk.names[0] = "file";
            try lib.send(&out.interface, try walk.encode(&frame));
            const reply = (try lib.receive(&in.interface, &frame)).?;
            try t.expectEqual(p.Kind.Rwalk, reply.kind);
            try t.expectEqual(1, reply.nwalk);
            try t.expectEqual(file.dir.qid, reply.qids[0]);
        }
    }
    try t.expectError(error.FileNotFound, post9p.socketInode(t.io, path));
}
