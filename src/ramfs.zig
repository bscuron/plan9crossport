const std = @import("std");
const Disk = @import("diskfs.zig").Disk;
const p = @import("ninep.zig");
const Msg = p.Message;
const Str = []const u8;
const Alloc = std.mem.Allocator;
const Io = std.Io;
const lib9p = @import("lib9p.zig");
const max_frame = lib9p.max_frame;
const max_size = 512 * 1024 * 1024;
const dir = 0x80000000;
const append = 0x40000000;
const exclusive = 0x20000000;
const denied = "permission denied";
const missing = "file does not exist";
const badfid = "bad fid";
const opened = "file already open for I/O";

fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}

pub const Node = struct {
    parent: usize,
    stat: p.Stat,
    data: std.ArrayList(u8) = .empty,
    opens: usize = 0,
    ctime: ?u32 = null,
    readonly: bool = false,

    pub fn init(a: Alloc, parent: usize, stat: p.Stat) !Node {
        var s = stat;
        s.name = try a.dupe(u8, s.name);
        errdefer a.free(s.name);
        s.uid = try a.dupe(u8, s.uid);
        errdefer a.free(s.uid);
        s.gid = try a.dupe(u8, s.gid);
        errdefer a.free(s.gid);
        s.muid = try a.dupe(u8, s.muid);
        return .{ .parent = parent, .stat = s };
    }
    pub fn deinit(n: *Node, a: Alloc) void {
        for ([_]Str{ n.stat.name, n.stat.uid, n.stat.gid, n.stat.muid }) |s| a.free(s);
        n.data.deinit(a);
    }
    pub fn isDir(n: *const Node) bool {
        return n.stat.mode & dir != 0;
    }
    fn permits(n: *const Node, user: Str, bit: u32) bool {
        return n.stat.mode & bit != 0 or (eq(n.stat.gid, user) and n.stat.mode & (bit << 3) != 0) or
            (eq(n.stat.uid, user) and n.stat.mode & (bit << 6) != 0);
    }
    pub fn resize(n: *Node, a: Alloc, len: usize) !void {
        const old = n.data.items.len;
        try n.data.resize(a, len);
        if (len > old) @memset(n.data.items[old..], 0);
        n.stat.length = len;
    }
};

const Fid = struct { id: u32, root: usize = 0, user: Str, index: usize, path: u64, mode: ?u8 = null, dir_offset: u64 = 0 };
pub const ImageReader = struct {
    context: *anyopaque,
    read: *const fn (*anyopaque, u64, []u8) anyerror!void,
};
pub const ImageWriter = struct {
    context: *anyopaque,
    write: *const fn (*anyopaque, Str) anyerror!void,
};
pub const ImageEntry = struct { parent: usize, stat: p.Stat, offset: u64, reader: ?ImageReader = null, writer: ?ImageWriter = null };
/// Run an administrative console alongside a posted server. The listener
/// and all client sessions have stopped before the console owner returns.
pub const Control = struct {
    pub const State = struct {
        mutex: *Io.Mutex,
        next_path: *u64,
        failed: *bool,
    };
    context: *anyopaque,
    run: *const fn (*anyopaque, ?State) anyerror!void,

    fn serve(c: Control, io: Io, a: Alloc, user: Str, env: *const std.process.Environ.Map, name: Str, ctx: anytype, comptime session: anytype, state: ?State) !void {
        var task = try lib9p.postService(io, a, user, env, name, ctx, session);
        defer task.cancel(io) catch {};
        try c.run(c.context, state);
    }
};

pub const Image = struct {
    control: ?Control = null,
    allocator: Alloc,
    debug: bool = false,
    name: Str = "9660srv",
    disk: Disk,
    entries: []const ImageEntry,
    fold: bool = false,
    iso9660: bool = false,
    enforce_permissions: bool = false,
    preserve_qids: bool = false,
    // When set, accept "volume/path" attaches and default to "volume/active".
    volume: ?Str = null,

    // 9660srv rejects these before looking up a fid. In particular a
    // failed remove leaves the fid usable, unlike a normal 9P remove.
    pub fn isoRequestError(kind: p.Kind) ?Str {
        return switch (kind) {
            .Tauth => "9660srv: authentication not required",
            .Tcreate => "no creates",
            .Tremove => "no removes",
            .Twstat => "no wstat",
            else => null,
        };
    }

    pub fn serve(image: *const Image, user: Str, env: *const std.process.Environ.Map, service: ?Str, out: *Io.Writer) !void {
        const io = image.disk.io;
        if (image.control) |control| return control.serve(io, image.allocator, user, env, service orelse return error.MissingService, image, session, null);
        if (service) |name| return @import("post9p.zig").serve(io, image.allocator, user, env, name, image, session);
        var buf: [max_frame]u8 = undefined;
        var input = Io.File.stdin().readerStreaming(io, &buf);
        try image.session(&input.interface, out);
    }

    pub fn session(image: *const Image, in: *Io.Reader, out: *Io.Writer) !void {
        var state = try ImageSession.init(image, max_frame);
        defer state.deinit();
        try serveLoop(image.disk.io, &state.server, in, out, image.debug);
    }
};

/// Image servers that multiplex several read-only trees on one connection
/// can route requests by fid. The borrowed image must outlive this session.
pub const ImageSession = struct {
    server: Server,

    pub fn init(image: *const Image, limit: u32) !ImageSession {
        if (limit < 24 or limit > max_frame) return error.InvalidLength;
        const entries = image.entries;
        if (entries.len == 0) return error.InvalidImage;
        const nodes = try image.allocator.alloc(?Node, entries.len);
        @memset(nodes, null);
        var s = Server{ .a = image.allocator, .nodes = nodes, .image = image, .limit = limit };
        errdefer s.deinit();
        for (nodes, entries) |*node, e| {
            if (e.parent >= nodes.len or e.offset +| e.stat.length == std.math.maxInt(u64)) return error.InvalidImage;
            node.* = .{ .parent = e.parent, .stat = e.stat };
        }
        return .{ .server = s };
    }

    pub fn deinit(state: *ImageSession) void {
        state.server.deinit();
    }

    pub fn contains(state: *ImageSession, fid: u32) bool {
        return state.server.lookup(fid) != null;
    }

    pub fn empty(state: *ImageSession) bool {
        return state.server.fids.items.len == 0;
    }

    pub fn respond(state: *ImageSession, t: *const Msg) !Msg {
        return dispatch(&state.server, t, state.server.image.?.disk.io);
    }
};

/// A persistent backend owns its nodes and must keep them live while serving.
/// All sessions serialize mutations and their associated commits.
pub const Persistence = struct {
    control: ?Control = null,
    context: *anyopaque,
    commit: *const fn (*anyopaque, u64) anyerror!void,
    tick: ?*const fn (*anyopaque, u32) anyerror!u64 = null,
    volume: Str,
    user: Str,
    failed: bool = false,

    pub fn serve(b: *Persistence, io: Io, a: Alloc, nodes: []?Node, next: u64, env: *const std.process.Environ.Map, service: ?Str, debug: bool, out: *Io.Writer) !void {
        var owner = Server{ .a = a, .nodes = nodes, .next_path = next, .backend = b };
        var host = Host{ .owner = &owner, .io = io, .debug = debug };
        var timer = if (b.tick != null) try io.concurrent(Host.timer, .{&host}) else null;
        defer if (timer) |*task| task.cancel(io) catch {};
        if (b.control) |control| return control.serve(io, a, b.user, env, service orelse return error.MissingService, &host, Host.session, .{
            .mutex = &host.mutex,
            .next_path = &owner.next_path,
            .failed = &b.failed,
        });
        if (service) |name| return @import("post9p.zig").serve(io, a, b.user, env, name, &host, Host.session);
        var buf: [max_frame]u8 = undefined;
        var input = Io.File.stdin().readerStreaming(io, &buf);
        try host.session(&input.interface, out);
    }
};

const Server = struct {
    backend: ?*Persistence = null,
    shared: ?*Host = null,
    image: ?*const Image = null,
    a: Alloc,
    nodes: []?Node,
    fids: std.ArrayList(Fid) = .empty,
    next_path: u64 = 1,
    limit: u32 = max_frame,
    scratch: [max_frame]u8 = undefined,

    fn init(a: Alloc, user: Str, now: u32) !Server {
        const nodes = try a.alloc(?Node, 2048);
        @memset(nodes, null);
        var s = Server{ .a = a, .nodes = nodes };
        errdefer s.deinit();
        nodes[0] = try Node.init(a, 0, .{ .name = ".", .mode = dir | 0o775, .qid = .{ .kind = 0x80 }, .uid = user, .gid = user, .muid = user, .mtime = now, .atime = now });
        nodes[1] = try Node.init(a, 0, .{ .name = "file", .mode = 0o666, .qid = .{ .path = 1 }, .uid = user, .gid = user, .muid = user, .mtime = now, .atime = now });
        return s;
    }
    fn deinit(s: *Server) void {
        if (s.image == null) for (s.nodes) |*node| if (node.*) |*n| n.deinit(s.a);
        s.a.free(s.nodes);
        for (s.fids.items) |f| s.a.free(f.user);
        s.fids.deinit(s.a);
    }
    fn lookup(s: *Server, id: u32) ?usize {
        for (s.fids.items, 0..) |f, i| if (f.id == id) return i;
        return null;
    }
    fn bind(s: *Server, id: u32, index: usize, user: Str, root: usize) !void {
        const copy = try s.a.dupe(u8, user);
        errdefer s.a.free(copy);
        try s.fids.append(s.a, .{ .id = id, .index = index, .root = root, .user = copy, .path = s.nodes[index].?.stat.qid.path });
    }
    fn child(s: *Server, parent: usize, name: Str) ?usize {
        for (s.nodes, 0..) |node, i| if (node) |n| {
            if (n.parent != parent) continue;
            if (s.image != null and s.image.?.fold) {
                if (std.ascii.eqlIgnoreCase(n.stat.name, name)) return i;
            } else if (eq(n.stat.name, name)) return i;
        };
        return null;
    }
    fn valid(s: *Server, f: *const Fid) bool {
        return if (s.nodes[f.index]) |n| n.stat.qid.path == f.path else false;
    }
    fn canResize(s: *Server, n: *const Node, len: u64) bool {
        if (len >= max_size) return false;
        if (s.backend == null or len <= n.stat.length) return true;
        var total = len - n.stat.length;
        for (s.nodes) |slot| if (slot) |other| {
            total += other.stat.length;
            if (total >= max_size) return false;
        };
        return true;
    }
    fn checkpoint(s: *Server) ?Str {
        const b = s.backend orelse return null;
        if (b.failed) return "storage unavailable";
        b.commit(b.context, s.shared.?.owner.next_path) catch |err| {
            b.failed = true;
            return @errorName(err);
        };
        return null;
    }
    fn close(s: *Server, i: usize, remove: bool, now: u32) ?Str {
        const f = s.fids.swapRemove(i);
        defer s.a.free(f.user);
        if (!s.valid(&f)) return if (remove) missing else null;
        const n = &s.nodes[f.index].?;
        if (f.mode != null) n.opens -= 1;
        if (!remove and (f.mode orelse 0) & 64 == 0) return null;
        const parent = &s.nodes[n.parent].?;
        if (s.image != null or n.readonly or parent.readonly or f.index == 0) return denied;
        // ramfs ropen/rcreate already checked parent write access for
        // ORCLOSE. Only an explicit rremove rechecks and timestamps it.
        if ((remove or s.backend != null) and !parent.permits(f.user, 2)) return denied;
        if (remove and s.backend == null) parent.stat.mtime = now;
        if (n.isDir()) for (s.nodes) |node| if (node) |other| {
            if (other.parent == f.index) return "directory not empty";
        };
        if (s.backend != null) {
            parent.stat.mtime = now;
            parent.stat.qid.version +%= 1;
        }
        n.deinit(s.a);
        s.nodes[f.index] = null;
        return s.checkpoint();
    }
    fn walk(s: *Server, t: *const Msg, r: *Msg, f: *Fid, now: u32) !?Str {
        const iso = s.image != null and s.image.?.iso9660;
        // ramfs checks open state in xclone. An in-place rwalk skips
        // that check, including on the open fid returned by rcreate.
        const in_place = s.image == null and s.backend == null and t.fid == t.newfid;
        if (f.mode != null and !iso and !in_place) return opened;
        if (t.newfid != t.fid and s.lookup(t.newfid) != null) return badfid;
        var index = f.index;
        for (t.names[0..t.nwalk]) |name| {
            const node = &s.nodes[index].?;
            if (!node.isDir()) {
                if (!iso) return "not a directory";
                return if (r.nwalk == 0) "walk in non-directory" else null;
            }
            if (s.backend != null and !node.permits(f.user, 1)) return denied;
            if (s.image == null) node.stat.atime = now;
            if (s.image) |image| if (image.enforce_permissions and !node.permits(f.user, 1)) return denied;
            if (!eq(name, ".")) {
                if (s.image == null and s.backend == null and !s.nodes[node.parent].?.permits(f.user, 1)) return denied;
                index = if (eq(name, "..")) (if (index == f.root) index else node.parent) else s.child(index, name) orelse break;
            }
            r.qids[r.nwalk] = s.nodes[index].?.stat.qid;
            if (s.image != null and !s.image.?.preserve_qids) r.qids[r.nwalk].version = 0;
            r.nwalk += 1;
        }
        if (r.nwalk != t.nwalk) return if (r.nwalk == 0) missing else null;
        // 9660srv doclone copies the open flags as well as the directory
        // cursor. Only a successful walk changes the original fid.
        const mode = f.mode;
        const dir_offset = if (f.index == index) f.dir_offset else 0;
        if (t.newfid == t.fid) {
            if (mode != null) s.nodes[f.index].?.opens -= 1;
            f.index = index;
            f.path = s.nodes[index].?.stat.qid.path;
            f.dir_offset = dir_offset;
        } else {
            try s.bind(t.newfid, index, f.user, f.root);
            const clone = &s.fids.items[s.fids.items.len - 1];
            clone.mode = mode;
            clone.dir_offset = dir_offset;
        }
        if (mode != null) s.nodes[index].?.opens += 1;
        return null;
    }
    fn create(s: *Server, t: *const Msg, r: *Msg, f: *Fid, n: *Node, now: u32) !?Str {
        if (f.mode != null) return opened;
        if (!n.isDir()) return "not a directory";
        if (n.readonly or !n.permits(f.user, 2)) return denied;
        if (s.backend != null) {
            if (!@import("vac.zig").validName(t.name) or t.name.len > 255) return "illegal name";
            if (t.perm & ~@as(u32, dir | append | exclusive | 0o777) != 0 or (t.perm & dir != 0 and t.mode & 3 != 0)) return denied;
        }
        if (eq(t.name, ".") or eq(t.name, "..")) return "illegal name";
        if (s.child(f.index, t.name) != null) return "file in use";
        const idx = for (s.nodes, 0..) |slot, i| {
            if (slot == null) break i;
        } else return "no free ram resources";
        const mask: u32 = if (t.perm & dir != 0) 0o777 else 0o666;
        const mode = t.perm & (n.stat.mode | ~mask);
        const next_path = if (s.shared) |host| &host.owner.next_path else &s.next_path;
        // Slot 1 originally holds the built-in file with qid.path 1.
        if (idx == 1 and next_path.* == 1) next_path.* = 2;
        if (next_path.* == std.math.maxInt(u64)) return "no free qids";
        r.qid = .{ .path = next_path.*, .kind = if (s.backend != null) @intCast(mode >> 24) else if (mode & dir != 0) 0x80 else 0 };
        next_path.* += 1;
        s.nodes[idx] = try Node.init(s.a, f.index, .{ .mode = mode, .name = t.name, .qid = r.qid, .uid = f.user, .gid = n.stat.gid, .muid = n.stat.muid, .mtime = now, .atime = now });
        n.stat.mtime = now;
        if (s.backend != null) n.stat.qid.version +%= 1;
        f.index = idx;
        f.path = r.qid.path;
        f.mode = t.mode;
        s.nodes[idx].?.opens = 1;
        r.iounit = s.limit - 24;
        return null;
    }
    fn open(s: *Server, t: *const Msg, r: *Msg, f: *Fid, n: *Node) !?Str {
        if (f.mode != null) return opened;
        if (s.image) |image| {
            const mode = t.mode & ~@as(u8, 32);
            if (image.entries[f.index].writer != null and (mode == 1 or mode == 17)) {
                if (!n.permits(f.user, 2)) return denied;
            } else {
                if (mode != 0 and mode != 3) return denied;
                if (image.enforce_permissions and ((n.isDir() and mode != 0) or !n.permits(f.user, if (mode == 3) 1 else 4))) return denied;
            }
            r.qid = n.stat.qid;
            if (!image.preserve_qids) r.qid.version = 0 else r.iounit = s.limit - 24;
            f.mode = t.mode;
            n.opens += 1;
            return null;
        }
        if (n.readonly and (t.mode & (16 | 64) != 0 or t.mode & 3 == 1 or t.mode & 3 == 2)) return denied;
        if (n.stat.mode & exclusive != 0 and n.opens > 0) return "exclusive use file already open";
        if (n.isDir()) {
            if (t.mode != 0) return denied;
            if (s.backend != null) {
                if (!n.permits(f.user, 4)) return denied;
                f.mode = t.mode;
                n.opens += 1;
            }
            r.qid = n.stat.qid;
            return null;
        }
        if (t.mode & 64 != 0 and !s.nodes[n.parent].?.permits(f.user, 2)) return denied;
        const mode = t.mode & 3;
        const trunc = t.mode & 16 != 0;
        if ((mode == 1 or mode == 2 or trunc) and !n.permits(f.user, 2)) return denied;
        if ((mode == 0 or mode == 2) and !n.permits(f.user, 4)) return denied;
        if (mode == 3 and !n.permits(f.user, 1)) return denied;
        if (trunc and n.stat.mode & append == 0) {
            try n.resize(s.a, 0);
            n.stat.qid.version +%= 1;
        }
        r.qid = n.stat.qid;
        r.iounit = s.limit - 24;
        f.mode = t.mode;
        n.opens += 1;
        return null;
    }
    fn read(s: *Server, t: *const Msg, r: *Msg, f: *Fid, n: *Node, now: u32) void {
        const count = @min(t.count, s.limit - 11);
        if (!n.isDir()) {
            if (t.offset >= n.stat.length) return;
            n.stat.atime = now;
            const start: usize = @intCast(t.offset);
            r.data = n.data.items[start..][0..@min(count, n.data.items.len - start)];
            return;
        }
        var skip = t.offset;
        var used: usize = 0;
        for (s.nodes[1..]) |node| {
            const child_node = node orelse continue;
            if (child_node.parent != f.index) continue;
            const record = child_node.stat.encode(s.scratch[used..]) catch break;
            if (skip != 0) {
                skip -|= record.len;
                continue;
            }
            if (used + record.len > count) break;
            used += record.len;
        }
        r.data = s.scratch[0..used];
    }
    fn wstat(s: *Server, t: *const Msg, f: *Fid, n: *Node, now: u32) !?Str {
        if (n.readonly) return denied;
        // rwstat reads one Dir with convM2D, ignoring the inner size
        // and any trailing bytes. Keep persistent storage framing strict.
        const changes = if (s.backend == null)
            (p.Stat.convM2D(t.stat, &s.scratch) catch return "bad stat").entry
        else
            p.Stat.decode(t.stat) catch return "bad stat";
        const parent = &s.nodes[n.parent].?;
        const resize = changes.length != std.math.maxInt(u64) and changes.length != n.stat.length;
        const rename = changes.name.len != 0 and !eq(changes.name, n.stat.name);
        const chmod = changes.mode != std.math.maxInt(u32) and changes.mode != n.stat.mode;
        const chgrp = changes.gid.len != 0 and !eq(changes.gid, n.stat.gid);
        if (s.backend != null) {
            if (rename and (!@import("vac.zig").validName(changes.name) or changes.name.len > 255)) return "illegal name";
            if (chmod and changes.mode & ~@as(u32, dir | append | exclusive | 0o777) != 0) return denied;
            if (resize and (n.isDir() or n.stat.mode & append != 0)) return denied;
        }
        if (resize and !n.permits(f.user, 2)) return denied;
        if (resize and !s.canResize(n, changes.length)) return "write too big";
        if (rename and !parent.permits(f.user, 2)) return denied;
        if (rename and s.child(n.parent, changes.name) != null) return "file exists";
        if (!eq(f.user, n.stat.uid)) {
            if (chmod and !eq(f.user, n.stat.gid)) return "not owner";
            if (chgrp and !(eq(f.user, n.stat.gid) and eq(f.user, changes.gid))) return "not owner";
        }
        const name = if (rename) try s.a.dupe(u8, changes.name) else null;
        errdefer if (name) |v| s.a.free(v);
        const group = if (chgrp) try s.a.dupe(u8, changes.gid) else null;
        errdefer if (group) |v| s.a.free(v);
        if (resize) try n.resize(s.a, @intCast(changes.length));
        if (name) |v| {
            s.a.free(n.stat.name);
            n.stat.name = v;
        }
        if (group) |v| {
            s.a.free(n.stat.gid);
            n.stat.gid = v;
        }
        if (chmod) n.stat.mode = (changes.mode & 0x7fffffff) | (n.stat.mode & dir);
        if (s.backend != null) {
            n.stat.qid.kind = @intCast(n.stat.mode >> 24);
            n.stat.qid.version +%= 1;
            n.ctime = now;
        }
        parent.stat.mtime = now;
        return null;
    }
    fn handle(s: *Server, t: *const Msg, r: *Msg, now: u32) !?Str {
        if (@backingInt(t.kind) & 1 != 0 or t.kind == .Topenfd) return "bad fcall type";
        r.kind = @fromBackingInt(@intCast(@backingInt(t.kind) + 1));
        const iso = s.image != null and s.image.?.iso9660;
        if (iso) if (Image.isoRequestError(t.kind)) |reason| return reason;
        switch (t.kind) {
            .Tversion => {
                while (s.fids.items.len > 0) _ = s.close(s.fids.items.len - 1, false, now);
                if (!std.mem.startsWith(u8, t.version, "9P2000")) return "unknown 9P version";
                if (t.msize < 24) return "message too small";
                s.limit = @min(t.msize, max_frame);
                r.msize = s.limit;
                r.version = "9P2000";
                return null;
            },
            .Tauth => return "ramfs: no authentication required",
            .Tflush => return null,
            .Tattach => {
                if (s.lookup(t.fid) != null) return badfid;
                const user: Str = if (t.uname.len == 0) "none" else t.uname;
                var root: usize = 0;
                if (s.backend) |b| if (!eq(user, b.user)) return denied;
                const attached = if (s.image) |image| image.volume else if (s.backend) |b| b.volume else null;
                if (attached) |volume| {
                    if (t.aname.len == 0) {
                        root = s.child(0, "active") orelse return missing;
                    } else {
                        var path = std.mem.splitScalar(u8, t.aname, '/');
                        if (!eq(path.next().?, volume)) return missing;
                        while (path.next()) |part| {
                            if (part.len == 0 or eq(part, ".")) continue;
                            if (eq(part, "..")) return missing;
                            if ((s.backend != null or s.image.?.enforce_permissions) and !s.nodes[root].?.permits(user, 1)) return denied;
                            root = s.child(root, part) orelse return missing;
                        }
                    }
                }
                try s.bind(t.fid, root, user, root);
                r.qid = s.nodes[root].?.stat.qid;
                return null;
            },
            else => {},
        }
        const index = s.lookup(t.fid) orelse {
            // ramfs newfid supplies a blank fid and rclunk accepts it.
            if (t.kind == .Tclunk and s.image == null and s.backend == null) return null;
            return if (s.image != null) "unassigned fid" else badfid;
        };
        if (t.kind == .Tclunk or t.kind == .Tremove) return s.close(index, t.kind == .Tremove, now);
        const f = &s.fids.items[index];
        if (!s.valid(f)) return missing;
        const n = &s.nodes[f.index].?;
        if (iso) switch (t.kind) {
            .Topen => {
                if (f.mode != null) return "open on open file";
                if (t.mode & 64 != 0) return "no removes";
            },
            .Tread => {
                if (f.mode == null) return "file not opened for reading";
                if (n.isDir() and t.offset != 0 and t.offset != f.dir_offset) return "seek in directory not allowed";
            },
            .Twrite => return "file not opened for writing",
            else => {},
        };
        if (s.backend != null and (t.kind == .Tread or t.kind == .Twrite)) {
            const mode = (f.mode orelse return denied) & 3;
            if (t.kind == .Twrite and mode != 1 and mode != 2) return denied;
            if (t.kind == .Tread and mode == 1) return denied;
        }
        if (s.image != null and s.image.?.enforce_permissions and t.kind == .Tread and f.mode == null) return denied;
        if (s.image) |image| switch (t.kind) {
            .Tcreate, .Twstat => return denied,
            .Twrite => {
                const writer = image.entries[f.index].writer orelse return denied;
                if (((f.mode orelse return denied) & 3) != 1) return denied;
                writer.write(writer.context, t.data) catch |err| return switch (err) {
                    error.Canceled => error.Canceled,
                    else => @errorName(err),
                };
                r.count = @intCast(t.data.len);
                return null;
            },
            .Tread => if (!n.isDir()) {
                const count = @min(t.count, s.limit - 11, n.stat.length -| t.offset);
                if (count == 0) return null;
                const buf = s.scratch[0..count];
                const entry = image.entries[f.index];
                if (entry.reader) |reader| {
                    reader.read(reader.context, t.offset, buf) catch return "I/O error";
                } else image.disk.read(entry.offset + t.offset, buf) catch return "I/O error";
                r.data = buf;
                return null;
            },
            .Tstat => {
                var stat = n.stat;
                if (!image.preserve_qids) {
                    stat.qid.version = 0;
                    if (f.index == 0) stat.qid.path = 0;
                }
                r.stat = stat.encode(&s.scratch) catch return "stat too large";
                return null;
            },
            else => {},
        };
        switch (t.kind) {
            .Twalk => return s.walk(t, r, f, now),
            .Tcreate => return s.create(t, r, f, n, now),
            .Topen => return s.open(t, r, f, n),
            .Tread => {
                s.read(t, r, f, n, now);
                if (iso) f.dir_offset = t.offset + r.data.len;
            },
            .Twrite => {
                if (n.readonly) return denied;
                if (n.isDir()) return "file is a directory";
                const off = if (n.stat.mode & append != 0) n.stat.length else t.offset;
                if (!s.canResize(n, off +| t.data.len)) return "write too big";
                const start: usize = @intCast(off);
                const end = start + t.data.len;
                if (end > n.data.items.len) try n.resize(s.a, end);
                @memcpy(n.data.items[start..end], t.data);
                n.stat.qid.version +%= 1;
                n.stat.mtime = now;
                r.count = @intCast(t.data.len);
            },
            .Tstat => r.stat = n.stat.encode(&s.scratch) catch return "stat too large",
            .Twstat => return s.wstat(t, f, n, now),
            else => return "bad fcall type",
        }
        return null;
    }
    fn respond(s: *Server, t: *const Msg, now: u32) !Msg {
        var r = Msg{ .kind = .Rerror, .tag = t.tag };
        if (s.backend) |b| if (b.failed) return .{ .kind = .Rerror, .tag = t.tag, .ename = "storage unavailable" };
        if (try s.handle(t, &r, now)) |reason| return .{ .kind = .Rerror, .tag = t.tag, .ename = reason };
        const changed = switch (t.kind) {
            .Topen => t.mode & 16 != 0,
            .Tcreate, .Twstat, .Twrite => true,
            else => false,
        };
        if (changed) if (s.checkpoint()) |reason| return .{ .kind = .Rerror, .tag = t.tag, .ename = reason };
        return r;
    }
};

fn seconds(io: Io) u32 {
    return @intCast(Io.Timestamp.now(io, .real).toSeconds());
}

const Host = struct {
    owner: *Server,
    io: Io,
    debug: bool,
    mutex: Io.Mutex = .init,

    fn timer(h: *Host) Io.Cancelable!void {
        const backend = h.owner.backend.?;
        while (true) {
            try Io.sleep(h.io, .fromSeconds(1), .awake);
            try h.mutex.lock(h.io);
            defer h.mutex.unlock(h.io);
            if (backend.failed) return;
            const prior = h.io.swapCancelProtection(.blocked);
            defer _ = h.io.swapCancelProtection(prior);
            h.owner.next_path = backend.tick.?(backend.context, seconds(h.io)) catch |err| {
                backend.failed = true;
                std.debug.print("scheduled update: {s}\n", .{@errorName(err)});
                return;
            };
        }
    }
    fn connect(h: *Host) Server {
        return .{ .a = h.owner.a, .nodes = h.owner.nodes, .shared = h, .backend = h.owner.backend };
    }
    fn disconnect(h: *Host, s: *Server) void {
        h.mutex.lockUncancelable(h.io);
        defer h.mutex.unlock(h.io);
        const now = seconds(h.io);
        while (s.fids.items.len > 0) _ = s.close(s.fids.items.len - 1, false, now);
        s.fids.deinit(s.a);
    }
    fn session(h: *Host, in: *Io.Reader, out: *Io.Writer) !void {
        var s = h.connect();
        defer h.disconnect(&s);
        try serveLoop(h.io, &s, in, out, h.debug);
    }
};

const Options = struct {
    stdio: bool = false,
    debug: bool = false,
    private: bool = false,
    name: Str = "ramfs",

    fn parse(args: []const [:0]const u8) !Options {
        var opts = Options{};
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (arg.len < 2 or arg[0] != '-' or eq(arg, "--")) break;
            for (arg[1..], 2..) |flag, end| switch (flag) {
                'i' => opts.stdio = true,
                'D' => opts.debug = true,
                'p' => opts.private = true,
                's' => {},
                'm', 'S' => {
                    // The Unix port consumes -m with ARGF but never mounts.
                    // Only -S requires its argument (EARGF).
                    if (end == arg.len) i += 1;
                    if (flag == 'S') {
                        if (i == args.len) return error.Usage;
                        opts.name = if (end == arg.len) args[i] else arg[end..];
                    }
                    break;
                },
                else => return error.Usage,
            };
        }
        return opts;
    }
};

fn protect(io: Io) !void {
    const pid = switch (@import("builtin").os.tag) {
        .windows => return error.Unsupported,
        .linux => std.os.linux.getpid(),
        else => std.c.getpid(),
    };
    var buf: [32]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, "/proc/{d}/ctl", .{pid});
    const ctl = try Io.Dir.openFileAbsolute(io, path, .{ .mode = .write_only });
    defer ctl.close(io);
    try ctl.writeStreamingAll(io, "noswap\n");
    try ctl.writeStreamingAll(io, "private\n");
}

pub fn run(io: Io, a: Alloc, user: Str, env: *const std.process.Environ.Map, argv0: Str, args: []const [:0]const u8, out: *Io.Writer) !u8 {
    const opts = Options.parse(args) catch {
        std.debug.print("usage: ramfs [-is] [-m mountpoint]\n", .{});
        return 1;
    };
    var protection_error: ?anyerror = null;
    if (opts.private) protect(io) catch |err| switch (@as(anyerror, err)) {
        error.Canceled => return error.Canceled,
        else => {
            protection_error = err;
            std.debug.print("can't protect ramfs\n", .{});
        },
    };
    if (!opts.stdio) {
        var owner = try Server.init(a, user, seconds(io));
        defer owner.deinit();
        owner.next_path = 2;
        var host = Host{ .owner = &owner, .io = io, .debug = opts.debug };
        try @import("post9p.zig").serve(io, a, user, env, opts.name, &host, Host.session);
        return 0;
    }
    var buf: [max_frame]u8 = undefined;
    var input = Io.File.stdin().readerStreaming(io, &buf);
    // The Unix parent exits successfully while the child diagnoses the
    // end of its stdio stream. A failed -p open leaves errno set for %r.
    serve(io, a, user, &input.interface, out, opts.debug) catch |err| switch (err) {
        error.InvalidLength => {
            std.debug.print("{s}: mount read: bad length in 9P2000 message header\n", .{argv0});
            return 0;
        },
        else => return err,
    };
    const reason = if (protection_error) |err|
        @import("metadata.zig").errorText(err)
    else
        @import("format.zig").zeroError();
    std.debug.print("{s}: mount eof: {s}\n", .{ argv0, reason });
    return 0;
}

pub fn serve(io: Io, a: Alloc, user: Str, in: *Io.Reader, out: *Io.Writer, debug: bool) !void {
    var s = try Server.init(a, user, seconds(io));
    defer s.deinit();
    try serveLoop(io, &s, in, out, debug);
}

fn serveLoop(io: Io, s: *Server, in: *Io.Reader, out: *Io.Writer, debug: bool) !void {
    const name = if (s.image) |image| image.name else "ramfs";
    const trace = debug and s.image == null and s.backend == null;
    const options = lib9p.Options{
        .read_message = if (s.image == null and s.backend == null) readRequest else null,
        .debug_name = if (debug and !trace) name else null,
        .mutex = if (s.shared) |host| &host.mutex else null,
    };
    if (trace) return lib9p.serve(io, in, out, options, s, traceDispatch);
    return lib9p.serve(io, in, out, options, s, dispatch);
}

// ramfs io() continues after convM2S rejects a complete message.
fn readRequest(in: *Io.Reader, buf: []u8) !?Msg {
    while (true) {
        const n = try p.read9pmsg(in, buf);
        if (n == 0) return null;
        return (Msg.convM2S(buf[0..n]) catch continue).message;
    }
}

// ramfs -D emits each %F before dispatch and again before encoding
// the response, while the message's borrowed fields are still live.
fn traceDispatch(s: *Server, t: *const Msg, io: Io) !Msg {
    const pid = switch (@import("builtin").os.tag) {
        .windows => std.os.windows.GetCurrentProcessId(),
        .linux => std.os.linux.getpid(),
        else => std.c.getpid(),
    };
    const fcallfmt = @import("fcallfmt.zig").fcallfmt;
    var buf: [512]u8 = undefined;
    std.debug.print("ramfs {d}:<-{s}\n", .{ pid, fcallfmt(&buf, t) });
    const reply = try dispatch(s, t, io);
    std.debug.print("ramfs {d}:->{s}\n", .{ pid, fcallfmt(&buf, &reply) });
    return reply;
}

fn dispatch(s: *Server, t: *const Msg, io: Io) !Msg {
    return s.respond(t, seconds(io));
}

test "ramfs sparse writes, stat update, rename, removal and fid lifetime" {
    const expect = std.testing.expectEqual;
    const strings = std.testing.expectEqualStrings;
    var s = try Server.init(std.testing.allocator, "u", 1);
    defer s.deinit();
    try expect(.Rversion, (try s.respond(&.{ .kind = .Tversion, .version = "9P2000", .msize = 8192 }, 1)).kind);
    try expect(.Rattach, (try s.respond(&.{ .kind = .Tattach, .fid = 1, .uname = "u" }, 1)).kind);
    try expect(.Rwalk, (try s.respond(&.{ .kind = .Twalk, .fid = 1, .newfid = 2 }, 1)).kind);
    try expect(.Rcreate, (try s.respond(&.{ .kind = .Tcreate, .fid = 2, .name = "abc", .mode = 2, .perm = 0o666 }, 1)).kind);
    try expect(2, (try s.respond(&.{ .kind = .Twrite, .fid = 2, .offset = 3, .data = "xy" }, 2)).count);
    try strings("\x00\x00\x00xy", (try s.respond(&.{ .kind = .Tread, .fid = 2, .count = 32 }, 2)).data);
    const stat = try p.Stat.decode((try s.respond(&.{ .kind = .Tstat, .fid = 2 }, 3)).stat);
    try expect(5, stat.length);
    try expect(2, stat.mtime);
    var buf: [512]u8 = undefined;
    const change = p.Stat{ .name = "other", .mode = 0o644, .length = 4 };
    try expect(.Rwstat, (try s.respond(&.{ .kind = .Twstat, .fid = 2, .stat = try change.encode(&buf) }, 4)).kind);
    var walk_req = Msg{ .kind = .Twalk, .fid = 1, .newfid = 3, .nwalk = 1 };
    walk_req.names[0] = "other";
    try expect(1, (try s.respond(&walk_req, 4)).nwalk);
    try expect(.Rremove, (try s.respond(&.{ .kind = .Tremove, .fid = 3 }, 5)).kind);
    try strings(missing, (try s.respond(&.{ .kind = .Tstat, .fid = 2 }, 6)).ename);
    try expect(.Rclunk, (try s.respond(&.{ .kind = .Tclunk, .fid = 2 }, 7)).kind);
    try strings(badfid, (try s.respond(&.{ .kind = .Tstat, .fid = 2 }, 8)).ename);
}

test "separate clients share nodes, release remove-on-close and reject stale fids" {
    const expect = std.testing.expectEqual;
    var owner = try Server.init(std.testing.allocator, "u", 1);
    defer owner.deinit();
    var host = Host{ .owner = &owner, .io = std.testing.io, .debug = false };
    var first = host.connect();
    defer host.disconnect(&first);
    try expect(.Rattach, (try first.respond(&.{ .kind = .Tattach, .fid = 1, .uname = "u" }, 1)).kind);
    {
        var second = host.connect();
        defer host.disconnect(&second);
        try expect(.Rattach, (try second.respond(&.{ .kind = .Tattach, .fid = 1, .uname = "u" }, 1)).kind);
        try expect(.Rcreate, (try second.respond(&.{ .kind = .Tcreate, .fid = 1, .name = "tmp", .mode = 64, .perm = 0o666 }, 1)).kind);
        var walk = Msg{ .kind = .Twalk, .fid = 1, .newfid = 2, .nwalk = 1 };
        walk.names[0] = "tmp";
        try expect(.Rwalk, (try first.respond(&walk, 1)).kind);
    }
    try std.testing.expect(first.child(0, "tmp") == null);
    try expect(.Rcreate, (try first.respond(&.{ .kind = .Tcreate, .fid = 1, .name = "tmp", .mode = 2, .perm = 0o666 }, 2)).kind);
    try expect(.Rerror, (try first.respond(&.{ .kind = .Tstat, .fid = 2 }, 2)).kind);
    try expect(.Rstat, (try first.respond(&.{ .kind = .Tstat, .fid = 1 }, 2)).kind);
}

test "ramfs checks parent permissions at ORCLOSE open and at explicit remove" {
    const t = std.testing;
    var s = try Server.init(t.allocator, "owner", 1);
    defer s.deinit();
    try t.expectEqual(.Rattach, (try s.respond(&.{ .kind = .Tattach, .fid = 1, .uname = "owner" }, 1)).kind);
    try t.expectEqual(.Rattach, (try s.respond(&.{ .kind = .Tattach, .fid = 2, .uname = "visitor" }, 1)).kind);
    var walk = Msg{ .kind = .Twalk, .fid = 2, .newfid = 3, .nwalk = 1 };
    walk.names[0] = "file";
    try t.expectEqual(.Rwalk, (try s.respond(&walk, 1)).kind);
    const open_remove = Msg{ .kind = .Topen, .fid = 3, .mode = 64 };
    try t.expectEqualStrings(denied, (try s.respond(&open_remove, 2)).ename);

    var buf: [128]u8 = undefined;
    var changes = p.Stat.nulldir();
    changes.mode = dir | 0o777;
    try t.expectEqual(.Rwstat, (try s.respond(&.{ .kind = .Twstat, .fid = 1, .stat = try changes.encode(&buf) }, 3)).kind);
    try t.expectEqual(.Ropen, (try s.respond(&open_remove, 3)).kind);
    walk.newfid = 4;
    try t.expectEqual(.Rwalk, (try s.respond(&walk, 3)).kind);
    changes.mode = dir | 0o755;
    try t.expectEqual(.Rwstat, (try s.respond(&.{ .kind = .Twstat, .fid = 1, .stat = try changes.encode(&buf) }, 4)).kind);
    try t.expectEqualStrings(denied, (try s.respond(&.{ .kind = .Tremove, .fid = 4 }, 5)).ename);
    try t.expectEqual(.Rstat, (try s.respond(&.{ .kind = .Tstat, .fid = 3 }, 5)).kind);
    try t.expectEqual(.Rclunk, (try s.respond(&.{ .kind = .Tclunk, .fid = 3 }, 6)).kind);
    try t.expectEqualStrings(missing, (try s.respond(&walk, 7)).ename);
    try t.expectEqual(4, s.nodes[0].?.stat.mtime);
    try t.expectEqual(.Rclunk, (try s.respond(&.{ .kind = .Tclunk, .fid = 100 }, 8)).kind);
    try t.expectEqualStrings(badfid, (try s.respond(&.{ .kind = .Tstat, .fid = 100 }, 8)).ename);
}

test "ramfs consumes the unused mountpoint and honors private and service flags" {
    const t = std.testing;
    const opts = try Options.parse(&.{ "-ippp", "-m", "-D", "-Sprivate" });
    try t.expect(opts.stdio and opts.private and !opts.debug);
    try t.expectEqualStrings("private", opts.name);
    try t.expect(!(try Options.parse(&.{ "-i", "--", "-p" })).private);
    try t.expect(!(try Options.parse(&.{ "-i", "ignored", "-p" })).private);
    try t.expect((try Options.parse(&.{ "-i", "-m" })).stdio);
    try t.expectEqualStrings("name", (try Options.parse(&.{ "-im/path", "-S", "name" })).name);
    try t.expectError(error.Usage, Options.parse(&.{ "-i", "-S" }));
    try t.expectError(error.Usage, Options.parse(&.{"-x"}));
}

test "ramfs control can dial immediately and a failing console unposts the service" {
    const windows = @import("builtin").os.tag == .windows;
    const pipe = @import("win9pipe.zig");
    if (!windows and !Io.net.has_unix_sockets) return error.SkipZigTest;
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    const ns = try std.fs.path.join(t.allocator, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path });
    defer t.allocator.free(ns);
    try env.put("NAMESPACE", ns);
    const path = try std.fs.path.join(t.allocator, &.{ ns, "testfs" });
    defer t.allocator.free(path);
    const Console = struct {
        path: Str,
        fn run(raw: *anyopaque, _: ?Control.State) !void {
            const c: *@This() = @ptrCast(@alignCast(raw));
            const stream = if (windows) try pipe.connect(t.io, c.path) else try (try Io.net.UnixAddress.init(c.path)).connect(t.io);
            defer stream.close(t.io);
            var rb: [128]u8 = undefined;
            var wb: [128]u8 = undefined;
            var frame: [128]u8 = undefined;
            var input = if (windows) stream.readerStreaming(t.io, &rb) else stream.reader(t.io, &rb);
            var out = if (windows) stream.writerStreaming(t.io, &wb) else stream.writer(t.io, &wb);
            const attach = Msg{ .kind = .Tattach, .fid = 1, .uname = "u" };
            try lib9p.send(&out.interface, try attach.encode(&frame));
            try t.expectEqual(p.Kind.Rattach, (try lib9p.receive(&input.interface, &frame)).?.kind);
            return error.ConsoleStopped;
        }
    };
    var console = Console{ .path = path };
    const control = Control{ .context = &console, .run = Console.run };
    var owner = try Server.init(t.allocator, "u", 1);
    defer owner.deinit();
    var host = Host{ .owner = &owner, .io = t.io, .debug = false };
    try t.expectError(error.ConsoleStopped, control.serve(t.io, t.allocator, "u", &env, "testfs", &host, Host.session, null));
    if (windows) return t.expectError(error.FileNotFound, pipe.connect(t.io, path));
    try t.expectError(error.FileNotFound, @import("post9p.zig").socketInode(t.io, path));
}

test "ramfs only rejects open fids when walking to a new fid" {
    const t = std.testing;
    var s = try Server.init(t.allocator, "u", 1);
    defer s.deinit();
    try t.expectEqual(.Rattach, (try s.respond(&.{ .kind = .Tattach, .fid = 1, .uname = "u" }, 1)).kind);
    var walk = Msg{ .kind = .Twalk, .fid = 1, .newfid = 2, .nwalk = 1 };
    walk.names[0] = "file";
    try t.expectEqual(.Rwalk, (try s.respond(&walk, 1)).kind);
    try t.expectEqual(.Ropen, (try s.respond(&.{ .kind = .Topen, .fid = 2 }, 1)).kind);
    walk.fid = 2;
    walk.nwalk = 0;
    try t.expectEqual(.Rwalk, (try s.respond(&walk, 1)).kind);
    walk.nwalk = 1;
    walk.names[0] = ".";
    try t.expectEqualStrings("not a directory", (try s.respond(&walk, 1)).ename);
    walk.nwalk = 0;
    walk.newfid = 3;
    try t.expectEqualStrings(opened, (try s.respond(&walk, 1)).ename);
    try t.expect(s.lookup(3) == null);

    const create = try s.respond(&.{ .kind = .Tcreate, .fid = 1, .name = "tmp", .perm = dir | 0o755 }, 2);
    try t.expectEqual(.Rcreate, create.kind);
    walk = .{ .kind = .Twalk, .fid = 1, .newfid = 1, .nwalk = 1 };
    walk.names[0] = ".";
    try t.expectEqual(create.qid, (try s.respond(&walk, 2)).qids[0]);
    walk.names[0] = "..";
    const parent = try s.respond(&walk, 2);
    try t.expectEqual(.Rwalk, parent.kind);
    try t.expectEqual(s.nodes[0].?.stat.qid, parent.qids[0]);
    try t.expectEqualStrings(opened, (try s.respond(&.{ .kind = .Topen, .fid = 1 }, 2)).ename);
    try t.expectEqual(.Rclunk, (try s.respond(&.{ .kind = .Tclunk, .fid = 1 }, 2)).kind);
    try t.expectEqual(0, s.nodes[0].?.opens);
    try t.expectEqual(0, s.nodes[2].?.opens);
}

test "ramfs skips a malformed walk and preserves binary data after a C filename" {
    const t = std.testing;
    var requests: [256]u8 = undefined;
    var input = Io.Writer.fixed(&requests);
    var buf: [128]u8 = undefined;
    const version = Msg{ .kind = .Tversion, .msize = 8192, .version = "9P2000" };
    try input.writeAll(try version.encode(&buf));
    try input.writeAll("\x07\x00\x00\x00\x6e\x01\x00");
    var walk = Msg{ .kind = .Twalk, .fid = 1, .newfid = 2, .nwalk = 1 };
    walk.names[0] = "file\x00tail";
    for ([_]Msg{
        .{ .kind = .Tattach, .fid = 1, .uname = "u" },
        walk,
        .{ .kind = .Twrite, .fid = 2, .data = "x\x00y" },
        .{ .kind = .Tread, .fid = 2, .count = 3 },
    }) |msg| try input.writeAll(try msg.encode(&buf));

    var in = Io.Reader.fixed(input.buffered());
    var replies: [256]u8 = undefined;
    var out = Io.Writer.fixed(&replies);
    try serve(t.io, t.allocator, "u", &in, &out, false);
    var reader = Io.Reader.fixed(out.buffered());
    for ([_]p.Kind{ .Rversion, .Rattach, .Rwalk, .Rwrite, .Rread }) |kind| {
        const reply = (try lib9p.receive(&reader, &buf)).?;
        try t.expectEqual(kind, reply.kind);
        if (kind == .Rread) try t.expectEqualStrings("x\x00y", reply.data);
    }
    try t.expect(try lib9p.receive(&reader, &buf) == null);
}

test "ramfs rwstat accepts one complete Dir with C names despite an inaccurate size" {
    const t = std.testing;
    var s = try Server.init(t.allocator, "u", 1);
    defer s.deinit();
    try t.expectEqual(.Rattach, (try s.respond(&.{ .kind = .Tattach, .fid = 1, .uname = "u" }, 1)).kind);
    var walk = Msg{ .kind = .Twalk, .fid = 1, .newfid = 2, .nwalk = 1 };
    walk.names[0] = "file";
    try t.expectEqual(.Rwalk, (try s.respond(&walk, 1)).kind);
    var changes = p.Stat.nulldir();
    changes.mode = 0o666;
    changes.name = "renamed\x00ignored";
    changes.gid = "group\x00ignored";
    var buf: [128]u8 = undefined;
    const n = (try changes.encode(&buf)).len;
    std.mem.writeInt(u16, buf[0..2], 2, .little);
    @memcpy(buf[n..][0..4], "junk");
    var request = Msg{ .kind = .Twstat, .fid = 2, .stat = buf[0 .. n - 1] };
    try t.expectEqualStrings("bad stat", (try s.respond(&request, 2)).ename);
    request.stat = buf[0 .. n + 4];
    try t.expectEqual(.Rwstat, (try s.respond(&request, 2)).kind);
    const stat = try p.Stat.decode((try s.respond(&.{ .kind = .Tstat, .fid = 2 }, 3)).stat);
    try t.expectEqualStrings("renamed", stat.name);
    try t.expectEqualStrings("group", stat.gid);
    walk.names[0] = "renamed";
    walk.newfid = 3;
    try t.expectEqual(.Rwalk, (try s.respond(&walk, 3)).kind);
}
