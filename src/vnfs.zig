// Snapshot namespace for read-only NFS. Synthetic directories contain
// lazily opened Venti snapshots and local images. Handles are opaque,
// per-process references and never contain host paths.
const std = @import("std");
const Io = std.Io;
const Alloc = std.mem.Allocator;
const Str = []const u8;
const disk = @import("diskfs.zig");
const vt = @import("venti.zig");
const server = @import("disknfs.zig");
const ip = @import("ip.zig");
const Args = []const [:0]const u8;

fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}

fn timestamp(io: Io, zone: ?Str, s: Str) !i64 {
    if (std.fmt.parseInt(u32, s, 10)) |v| return @max(v, 1) else |_| {}
    if (s.len != 14 or s[4] != '/' or s[9] != '/') return error.InvalidTime;
    const y = try std.fmt.parseInt(u16, s[0..4], 10);
    const m = try std.fmt.parseInt(u8, s[5..7], 10);
    const d = try std.fmt.parseInt(u8, s[7..9], 10);
    const h = try std.fmt.parseInt(u8, s[10..12], 10);
    const minute = try std.fmt.parseInt(u8, s[12..], 10);
    const epoch = std.time.epoch;
    if (y < 1970 or y > 2100 or m < 1 or m > 12 or d == 0 or d > epoch.getDaysInMonth(y, @fromBackingInt(@intCast(m))) or h >= 24 or minute >= 60) return error.InvalidTime;
    var days: i64 = d - 1;
    for (1970..y) |year| days += epoch.getDaysInYear(@intCast(year));
    for (1..m) |month| days += epoch.getDaysInMonth(y, @fromBackingInt(@intCast(month)));
    const local = days * 86400 + @as(i64, h) * 3600 + @as(i64, minute) * 60;
    return local - @import("calendar.zig").Zone.local(io, zone, local).offset;
}

const Rule = struct {
    permit: bool,
    address: ip.Address,
    mask: ip.Address,
    fn parse(permit: bool, s: Str) !Rule {
        const pair = std.mem.cutScalar(u8, s, '/');
        const address = try ip.parseipStrict(if (pair) |p| p[0] else s);
        var mask: ip.Address = @splat(255);
        if (pair) |p| {
            if (std.fmt.parseInt(u8, p[1], 10)) |bits| {
                const prefix: u8 = if (ip.isv4(address)) 96 else 0;
                if (bits > 128 - prefix) return error.InvalidMask;
                mask = ip.mask(prefix + bits);
            } else |_| mask = try ip.parseipmaskStrict(p[1]);
        }
        return .{ .permit = permit, .address = ip.maskip(address, mask), .mask = mask };
    }
};

const Mount = struct {
    source: disk.Disk,
    remote: ?disk.VentiDisk = null,
    cache: disk.Cache,
    fs: disk.FileSystem,

    fn open(m: *Mount, t: *Tree, path: Str) !void {
        m.remote = null;
        if (std.fs.path.isAbsolute(path)) {
            if (eq(path, "/dev/null")) return error.PermissionDenied;
            m.source = try disk.Disk.open(t.io, .cwd(), path);
        } else {
            m.remote = try disk.VentiDisk.open(t.a, try t.client(), try vt.parse(path));
            m.source = m.remote.?.disk(t.io);
        }
        errdefer m.closeDisk();
        try m.initCache(t);
    }
    fn initCache(m: *Mount, t: *Tree) !void {
        m.cache = try disk.Cache.init(t.a, m.source, t.block_size, t.cache_count);
        errdefer m.cache.deinit();
        m.fs = try disk.FileSystem.open(t.a, m.cache.disk());
    }
    fn closeDisk(m: *Mount) void {
        if (m.remote) |*v| v.close() else m.source.close();
    }
    fn deinit(m: *Mount) void {
        m.fs.deinit();
        m.cache.deinit();
        m.closeDisk();
    }
};

const Node = struct {
    name: Str,
    parent: ?*Node = null,
    control: enum { none, log, config, disk } = .none,
    stamp: i64 = 1,
    source: ?Str = null,
    mounted: ?*Mount = null,
    children: std.StringArrayHashMapUnmanaged(*Node) = .empty,

    fn owner(n: *Node) ?*Node {
        var cur = n;
        while (cur.source == null) cur = cur.parent orelse return null;
        return cur;
    }

    const Directory = struct { fs: *disk.FileSystem, id: disk.FileId };

    // A configured path between two mounts is also a directory in the
    // enclosing snapshot, when it exists. Resolve it with the caller's
    // credentials, never a cached privileged lookup.
    fn directory(n: *Node, t: *Tree, user: disk.User) !?Directory {
        if (n.control != .none) return null;
        const base = n.owner() orelse return null;
        const fs = try base.volume(t);
        var id = fs.root();
        if (base != n) {
            var parts: std.ArrayList(Str) = .empty;
            defer parts.deinit(t.a);
            var cur = n;
            while (cur != base) : (cur = cur.parent.?) try parts.append(t.a, cur.name);
            while (parts.pop()) |name| {
                id = fs.lookup(user, id, name) catch |err| switch (err) {
                    error.FileNotFound, error.NotDirectory => return null,
                    else => return err,
                };
            }
            if ((try fs.getattr(id)).mode & 0xf000 != 0x4000) return null;
        }
        return .{ .fs = fs, .id = id };
    }

    fn volume(n: *Node, t: *Tree) !*disk.FileSystem {
        if (n.mounted == null) {
            const path = n.source orelse return error.FileNotFound;
            const m = try t.a.create(Mount);
            errdefer t.a.destroy(m);
            try m.open(t, path);
            n.mounted = m;
        }
        return &n.mounted.?.fs;
    }
};
const Fid = struct { node: *Node, inner: ?disk.FileId = null };
const Token = [16]u8;
const Handle = struct {
    bytes: Token,
    length: u8 = 16,
    number: u64,
    fid: Fid,
};
const Entry = struct {
    id: Handle,
    length: usize,
    buf: [1024]u8 = undefined,

    fn init(h: Handle, s: Str) !Entry {
        if (s.len > 1024) return error.NameTooLong;
        var e = Entry{ .id = h, .length = s.len };
        @memcpy(e.buf[0..s.len], s);
        return e;
    }
    pub fn name(e: *const Entry) Str {
        return e.buf[0..e.length];
    }
};

const Tree = struct {
    a: Alloc,
    io: Io,
    zone: ?Str = null,
    config_path: ?Str = null,
    config_data: ?[]u8 = null,
    last_id: u64 = 0,
    host: ?Str = null,
    debug: bool = false,
    session: ?*vt.Session = null,
    block_size: usize = 8192,
    cache_count: usize = 64,
    nodes: std.ArrayList(*Node) = .empty,
    handles: std.AutoHashMapUnmanaged(Fid, Handle) = .empty,
    tokens: std.AutoHashMapUnmanaged(Token, Fid) = .empty,
    rules: std.ArrayList(Rule) = .empty,

    fn deinit(t: *Tree) void {
        for (t.nodes.items) |node| {
            if (node.mounted) |m| {
                m.deinit();
                t.a.destroy(m);
            }
            node.children.deinit(t.a);
            t.a.destroy(node);
        }
        t.nodes.deinit(t.a);
        if (t.config_data) |data| t.a.free(data);
        t.handles.deinit(t.a);
        t.tokens.deinit(t.a);
        t.rules.deinit(t.a);
        if (t.session) |s| {
            s.close(t.io);
            t.a.destroy(s);
        }
    }

    fn client(t: *Tree) !*vt.Client {
        if (t.session == null) {
            const s = try t.a.create(vt.Session);
            errdefer t.a.destroy(s);
            try s.connect(t.io, t.host orelse return error.NoVentiAddress);
            s.client.debug = t.debug;
            t.session = s;
        }
        return &t.session.?.client;
    }

    fn new(t: *Tree, parent: ?*Node, name: Str) !*Node {
        const n = try t.a.create(Node);
        errdefer t.a.destroy(n);
        n.* = .{ .name = name, .parent = parent };
        try t.nodes.append(t.a, n);
        return n;
    }

    fn config(t: *Tree, data: Str) !void {
        const base = try t.new(null, "");
        if (t.last_id == 0) _ = try t.identify(.{ .node = base });
        inline for (.{ "+log", "+refreshconfig", "+refreshdisk" }, .{ .log, .config, .disk }) |name, tag| {
            const n = try t.new(base, name);
            n.control = tag;
            n.stamp = Io.Timestamp.now(t.io, .real).toSeconds();
            try base.children.put(t.a, name, n);
        }
        var lines = std.mem.tokenizeScalar(u8, data, '\n');
        while (lines.next()) |line| {
            var fields = std.mem.tokenizeAny(u8, std.mem.sliceTo(line, '#'), " \t\r");
            const op = fields.next() orelse continue;
            const path = fields.next() orelse return error.BadConfig;
            if (eq(op, "mount")) {
                const source = fields.next() orelse return error.BadConfig;
                const stamp = try timestamp(t.io, t.zone, fields.next() orelse return error.BadConfig);
                if (path[0] != '/') return error.BadConfig;
                if (!std.fs.path.isAbsolute(source)) _ = try vt.parse(source);
                var parts = std.mem.tokenizeScalar(u8, path, '/');
                var node = base;
                while (parts.next()) |part| {
                    if (eq(part, ".") or eq(part, "..") or part.len > 1024) return error.BadConfig;
                    const entry = try node.children.getOrPut(t.a, part);
                    if (!entry.found_existing) entry.value_ptr.* = try t.new(node, part);
                    node = entry.value_ptr.*;
                    if (node.control != .none) return error.BadConfig;
                    if (node.source == null) node.stamp = @max(node.stamp, stamp);
                }
                node.source = source;
                node.stamp = stamp;
            } else if (eq(op, "allow") or eq(op, "deny")) {
                try t.rules.append(t.a, try Rule.parse(eq(op, "allow"), path));
            } else return error.BadConfig;
            if (fields.next() != null) return error.BadConfig;
        }
    }

    fn load(t: *Tree) !void {
        t.config_data = try Io.Dir.cwd().readFileAlloc(t.io, t.config_path orelse return error.BadConfig, t.a, .limited(16 * 1024 * 1024));
        try t.config(t.config_data.?);
    }

    // Rebuild the namespace first. Transfer handles only when their path
    // and backing snapshot still agree. Never recycle a file number.
    fn reload(t: *Tree) !void {
        var next = Tree{
            .a = t.a,
            .io = t.io,
            .zone = t.zone,
            .host = t.host,
            .debug = t.debug,
            .block_size = t.block_size,
            .cache_count = t.cache_count,
            .config_path = t.config_path,
            .last_id = t.last_id,
        };
        errdefer next.deinit();
        try next.load();
        var paths: std.AutoHashMapUnmanaged(*Node, *Node) = .empty;
        defer paths.deinit(t.a);
        // Nodes are appended parent first.
        for (t.nodes.items) |old| {
            const n = if (old.parent) |p| (paths.get(p) orelse continue).children.get(old.name) orelse continue else next.nodes.items[0];
            try paths.put(t.a, old, n);
        }
        var iter = t.handles.valueIterator();
        while (iter.next()) |prior| {
            const old = prior.fid.node;
            const n = paths.get(old) orelse continue;
            if (old.parent != null and !eq(old.source orelse "", n.source orelse "")) continue;
            if (prior.fid.inner != null) {
                const prev = old.owner() orelse continue;
                const current = n.owner() orelse continue;
                if (paths.get(prev) != current or !eq(prev.source.?, current.source.?) or prev.stamp != current.stamp) continue;
            }
            var h = prior.*;
            h.fid.node = n;
            try next.handles.put(t.a, h.fid, h);
            try next.tokens.put(t.a, h.bytes, h.fid);
        }
        t.deinit();
        t.* = next;
    }

    fn refresh(t: *Tree, n: *Node) !void {
        switch (n.control) {
            .config => try t.reload(),
            .disk => for (t.nodes.items) |node| {
                if (node.mounted) |m| try m.fs.sync();
            },
            else => unreachable,
        }
    }

    pub fn allow(t: *Tree, v6: bool) bool {
        const local = ip.parseip(if (v6) "::1" else "127.0.0.1") catch unreachable;
        for (t.rules.items) |rule| if (std.mem.eql(u8, &rule.address, &ip.maskip(local, rule.mask))) return rule.permit;
        return t.rules.items.len == 0;
    }
    fn identify(t: *Tree, f: Fid) !Handle {
        if (t.handles.get(f)) |h| return h;
        var key: Token = undefined;
        t.io.random(&key);
        while (t.tokens.contains(key)) t.io.random(&key);
        t.last_id = try std.math.add(u64, t.last_id, 1);
        const h = Handle{ .bytes = key, .number = t.last_id, .fid = f };
        try t.tokens.put(t.a, key, f);
        errdefer _ = t.tokens.remove(key);
        try t.handles.put(t.a, f, h);
        return h;
    }
    pub fn decodeHandle(t: *Tree, raw: Str) !Handle {
        if (raw.len != 16) return error.BadHandle;
        const f = t.tokens.get(raw[0..16].*) orelse return error.BadHandle;
        return t.handles.get(f).?;
    }
    pub fn root(t: *Tree) Handle {
        return t.handles.get(.{ .node = t.nodes.items[0] }).?;
    }
    pub fn blockSize(_: *Tree) u32 {
        return 1;
    }
    pub fn getattr(t: *Tree, prior: Handle) !disk.Attributes {
        // READ may just have replaced the tree through +refreshconfig.
        const h = try t.decodeHandle(&prior.bytes);
        const n = h.fid.node;
        if (h.fid.inner) |id| {
            const fs = try (n.owner() orelse return error.BadHandle).volume(t);
            var attr = try fs.getattr(id);
            attr.blocks *|= fs.blockSize();
            return attr;
        }
        if (n.control != .none) return .{ .mode = 0o100444, .uid = 0, .gid = 0, .size = 512, .links = 1, .blocks = 0, .atime = n.stamp, .mtime = n.stamp, .ctime = n.stamp };
        return .{ .mode = 0o40555, .uid = 0, .gid = 0, .size = 1024, .links = 10, .blocks = 0, .atime = n.stamp, .mtime = n.stamp, .ctime = n.stamp };
    }

    fn child(t: *Tree, n: *Node, base: disk.FileId, id: disk.FileId) !Handle {
        if (std.meta.eql(id, base)) return t.identify(.{ .node = n });
        return t.identify(.{ .node = n, .inner = id });
    }
    pub fn lookup(t: *Tree, user: disk.User, h: Handle, name: Str) !Handle {
        const n = h.fid.node;
        if (h.fid.inner == null) {
            if (eq(name, ".")) return h;
            if (eq(name, "..")) return t.identify(.{ .node = n.parent orelse n });
            if (n.children.get(name)) |kid| return t.identify(.{ .node = kid });
        }
        const dir = try n.directory(t, user) orelse return error.FileNotFound;
        const id = try dir.fs.lookup(user, h.fid.inner orelse dir.id, name);
        return t.child(n, dir.id, id);
    }
    pub fn readDir(t: *Tree, user: disk.User, h: Handle, cookie: *u64) !?Entry {
        const n = h.fid.node;
        const count = if (h.fid.inner == null) n.children.count() else 0;
        if (cookie.* < count) {
            const i: usize = @intCast(cookie.*);
            cookie.* += 1;
            const kid = n.children.values()[i];
            return try Entry.init(try t.identify(.{ .node = kid }), kid.name);
        }
        const dir = try n.directory(t, user) orelse return null;
        var c = cookie.* - count;
        while (try dir.fs.readDir(user, h.fid.inner orelse dir.id, &c)) |entry| {
            cookie.* = try std.math.add(u64, c, count);
            if (h.fid.inner == null and n.children.contains(entry.name())) continue;
            const kid = if (h.fid.inner == null and eq(entry.name(), ".."))
                try t.identify(.{ .node = n.parent orelse n })
            else
                try t.child(n, dir.id, entry.id);
            return try Entry.init(kid, entry.name());
        }
        return null;
    }
    pub fn readFile(t: *Tree, user: disk.User, h: Handle, offset: u64, buf: []u8) !usize {
        const node = h.fid.node;
        if (node.control != .none) {
            if (offset != 0 or buf.len == 0 or node.control == .log) return 0;
            var msg: [128]u8 = undefined;
            const op: Str = if (node.control == .config) "readconfig" else "refreshdisk";
            const result: Str = if (t.refresh(node)) |_| "ok\n" else |err| std.fmt.bufPrint(&msg, "{s}: {s}\n", .{ op, @errorName(err) }) catch "error\n";
            const len = @min(result.len, buf.len);
            @memcpy(buf[0..len], result[0..len]);
            return len;
        }
        const id = h.fid.inner orelse return error.NotFile;
        return (try (h.fid.node.owner() orelse return error.BadHandle).volume(t)).readFile(user, id, offset, buf);
    }
    pub fn readLink(t: *Tree, user: disk.User, h: Handle, buf: []u8) !Str {
        const id = h.fid.inner orelse return error.NotLink;
        return (try (h.fid.node.owner() orelse return error.BadHandle).volume(t)).readLink(user, id, buf);
    }
};

fn units(raw: Str) !usize {
    if (raw.len == 0) return error.Usage;
    const scale: usize = switch (raw[raw.len - 1]) {
        'k', 'K' => 1024,
        'm', 'M' => 1024 * 1024,
        else => 1,
    };
    const n = try std.fmt.parseInt(usize, raw[0 .. raw.len - @as(usize, @intFromBool(scale != 1))], 0);
    if (n == 0) return error.Usage;
    return std.math.mul(usize, n, scale);
}

pub fn run(io: Io, a: Alloc, env: *const std.process.Environ.Map, argv: Args, out: *Io.Writer) !u8 {
    var t = Tree{ .io = io, .a = a, .zone = env.get("timezone"), .host = env.get("venti") };
    defer t.deinit();
    var address: Str = "127.0.0.1";
    var options = server.Options{};
    var args = argv;
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        const arg = args[0];
        args = args[1..];
        if (eq(arg, "--")) break;
        for (arg[1..], 2..) |flag, end| switch (flag) {
            'L' => options.local +|= 1,
            'r' => options.reject = true,
            'R', 'T' => options.trace = true,
            'V' => t.debug = true,
            'a', 'b', 'c' => {
                const val = try @import("services.zig").value(arg[end..], &args);
                switch (flag) {
                    'a' => address = val,
                    'b' => t.block_size = try units(val),
                    else => t.cache_count = try units(val),
                }
                break;
            },
            else => return error.Usage,
        };
    }
    if (args.len != 1) return error.Usage;
    t.config_path = args[0];
    try t.load();
    try server.serve(io, &t, address, options, out);
    return 0;
}

test "vnfs virtual mount paths, directory cookies, permissions and handle stability" {
    const t = std.testing;
    var tree = Tree{ .io = t.io, .a = t.allocator, .zone = "/nonexistent" };
    defer tree.deinit();
    try tree.config("allow 127.0.0.0/8\ndeny ::1\nmount /host/2026/0102/image /dev/null 2026/0102/1234\nmount /host/2026/0103/data ext2:0123456789abcdef0123456789abcdef01234567 1\n");
    try t.expect(tree.allow(false));
    try t.expect(!tree.allow(true));
    const user = disk.User{ .uid = 42, .gid = 42 };
    const host = try tree.lookup(user, tree.root(), "host");
    const year = try tree.lookup(user, host, "2026");
    try t.expectEqual(host.number, (try tree.lookup(user, year, "..")).number);
    var cookie: u64 = 0;
    const first = (try tree.readDir(user, year, &cookie)).?;
    try t.expectEqualStrings("0102", first.name());
    const image = try tree.lookup(user, first.id, "image");
    const again = try tree.decodeHandle(&image.bytes);
    try t.expectEqual(image.number, again.number);
    try t.expectEqual(1767357240, (try tree.getattr(again)).mtime);
    try t.expectError(error.PermissionDenied, tree.lookup(user, again, "hidden"));
    try t.expectEqualStrings("0103", (try tree.readDir(user, year, &cookie)).?.name());
    try t.expect(try tree.readDir(user, year, &cookie) == null);
}

test "vnfs lazy disk mounts read indirect file contents and return stable handles" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const image = @import("ext2.zig").testImage();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "disk", .data = &image });
    const cwd = try std.process.currentPathAlloc(t.io, t.allocator);
    defer t.allocator.free(cwd);
    const path = try std.fs.path.join(t.allocator, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path, "disk" });
    defer t.allocator.free(path);
    var tree = Tree{ .io = t.io, .a = t.allocator };
    defer tree.deinit();
    try tree.config("mount /image /dev/null 1");
    const user = disk.User{ .uid = 42, .gid = 42, .groups = &.{12} };
    const image_dir = try tree.lookup(user, tree.root(), "image");
    image_dir.fid.node.source = path;
    try t.expect(image_dir.fid.node.mounted == null);
    const h = try tree.lookup(user, image_dir, "abc");
    var cookie: u64 = 0;
    const entry = (try tree.readDir(user, image_dir, &cookie)).?;
    try t.expectEqual(h.bytes, entry.id.bytes);
    var buf: [32]u8 = undefined;
    const n = try tree.readFile(user, h, 12288, &buf);
    try t.expectEqualStrings("end", buf[0..n]);
}

test "vnfs refresh preserves matching handles, drops removed snapshots and rejects incomplete configs" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var image = @import("ext2.zig").testImage();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "disk", .data = &image });
    const cwd = try std.process.currentPathAlloc(t.io, t.allocator);
    defer t.allocator.free(cwd);
    const path = try std.fs.path.join(t.allocator, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
    defer t.allocator.free(path);
    const config = try std.fs.path.join(t.allocator, &.{ path, "config" });
    defer t.allocator.free(config);
    const first = try std.fmt.allocPrint(t.allocator, "mount /image {s}/disk 1\nmount /old /dev/null 1\n", .{path});
    defer t.allocator.free(first);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "config", .data = first });
    var tree = Tree{ .io = t.io, .a = t.allocator, .config_path = config };
    defer tree.deinit();
    try tree.load();
    const user = disk.User{ .uid = 42, .gid = 42, .groups = &.{12} };
    const root = tree.root();
    const img = try tree.lookup(user, root, "image");
    const old = try tree.lookup(user, root, "old");
    const file = try tree.lookup(user, img, "abc");
    const disk_ctl = try tree.lookup(user, root, "+refreshdisk");
    const config_ctl = try tree.lookup(user, root, "+refreshconfig");
    var buf: [128]u8 = undefined;
    try t.expectEqualStrings("end", buf[0..try tree.readFile(user, file, 12288, &buf)]);
    @memcpy(image[8192..8195], "new");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "disk", .data = &image });
    try t.expectEqualStrings("ok\n", buf[0..try tree.readFile(user, disk_ctl, 0, &buf)]);
    try t.expectEqualStrings("new", buf[0..try tree.readFile(user, file, 12288, &buf)]);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "config", .data = "mount /broken" });
    try t.expect(std.mem.startsWith(u8, buf[0..try tree.readFile(user, config_ctl, 0, &buf)], "readconfig:"));
    try t.expectEqual(old.bytes, (try tree.decodeHandle(&old.bytes)).bytes);
    const second = try std.fmt.allocPrint(t.allocator, "mount /image {s}/disk 1\nmount /new /dev/null 1\n", .{path});
    defer t.allocator.free(second);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "config", .data = second });
    try t.expectEqualStrings("ok\n", buf[0..try tree.readFile(user, config_ctl, 0, &buf)]);
    try t.expectEqual(512, (try tree.getattr(config_ctl)).size);
    try t.expectEqual(root.bytes, tree.root().bytes);
    try t.expectError(error.BadHandle, tree.decodeHandle(&old.bytes));
    const live = try tree.decodeHandle(&file.bytes);
    try t.expectEqual(file.number, live.number);
    try t.expectEqualStrings("new", buf[0..try tree.readFile(user, live, 12288, &buf)]);
    _ = try tree.lookup(user, tree.root(), "new");
}

test "vnfs nested mounts retain neighboring files and invalidate inherited handles on parent change" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    // Make inode 5 point at the original directory containing abc and l.
    // Replace the root directory with one entry named sub.
    var image = @import("ext2.zig").testImage();
    image[3073] = 1; // mark block 9 allocated
    const root_inode = image[4096 + 128 ..][0..128];
    @memcpy(image[4096 + 4 * 128 ..][0..128], root_inode);
    std.mem.writeInt(u32, root_inode[40..44], 9, .little);
    const root = image[9 * 1024 ..];
    root[0] = 5;
    root[5] = 4;
    root[6] = 3;
    @memcpy(root[8..11], "sub");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "disk", .data = &image });
    const cwd = try std.process.currentPathAlloc(t.io, t.allocator);
    defer t.allocator.free(cwd);
    const path = try std.fs.path.join(t.allocator, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
    defer t.allocator.free(path);
    const config = try std.fs.path.join(t.allocator, &.{ path, "config" });
    defer t.allocator.free(config);
    const spec = try std.fmt.allocPrint(t.allocator, "mount /image {s}/disk 1\nmount /image/sub/l {s}/disk 5\nmount /image/sub/new/deep /dev/null 7\n", .{ path, path });
    defer t.allocator.free(spec);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "config", .data = spec });
    var tree = Tree{ .io = t.io, .a = t.allocator, .config_path = config };
    defer tree.deinit();
    try tree.load();
    const user = disk.User{ .uid = 42, .gid = 42, .groups = &.{12} };
    const m = try tree.lookup(user, tree.root(), "image");
    const sub = try tree.lookup(user, m, "sub");
    const nested = try tree.lookup(user, sub, "l");
    try t.expectEqual(sub.bytes, (try tree.lookup(user, nested, "..")).bytes);
    const nested_sub = try tree.lookup(user, nested, "sub");
    const outer = try tree.lookup(user, sub, "abc");
    const inner = try tree.lookup(user, nested_sub, "abc");
    try t.expect(outer.number != inner.number);
    var cookie: u64 = 0;
    for ([_]Str{ "l", "new", "abc" }) |name| try t.expectEqualStrings(name, (try tree.readDir(user, sub, &cookie)).?.name());
    try t.expect(try tree.readDir(user, sub, &cookie) == null);
    const absent = try tree.lookup(user, sub, "new");
    cookie = 0;
    try t.expectEqualStrings("deep", (try tree.readDir(user, absent, &cookie)).?.name());
    try t.expect(try tree.readDir(user, absent, &cookie) == null);
    var buf: [8]u8 = undefined;
    try t.expectEqualStrings("end", buf[0..try tree.readFile(user, outer, 12288, &buf)]);
    try t.expectEqual(12291, (try tree.getattr(outer)).size);
    try t.expectError(error.PermissionDenied, tree.readFile(.{ .uid = 42, .gid = 42 }, outer, 12288, &buf));
    spec[std.mem.indexOfScalar(u8, spec, '\n').? - 1] = '2';
    try tmp.dir.writeFile(t.io, .{ .sub_path = "config", .data = spec });
    try tree.reload();
    try t.expectError(error.BadHandle, tree.decodeHandle(&outer.bytes));
    const retained = try tree.decodeHandle(&inner.bytes);
    try t.expectEqualStrings("end", buf[0..try tree.readFile(user, retained, 12288, &buf)]);
}
