// Local single-epoch Fossil transactions. Build replacement blocks in free
// space and sync their labels before switching the active root source.
const std = @import("std");
const Io = std.Io;
const Alloc = std.mem.Allocator;
const Str = []const u8;
const fs = @import("fossil.zig");
const vac = @import("vac.zig");
const vt = @import("venti.zig");
const ram = @import("ramfs.zig");
const Node = ram.Node;
const dir: u32 = 0x80000000;
const append: u32 = 0x40000000;
const exclusive: u32 = 0x20000000;
const max_file = 512 * 1024 * 1024;

fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}

const Block = struct { addr: u32, label: fs.Label };
const Tx = struct {
    a: Alloc,
    im: fs.Image,
    nodes: []const ?Node,
    owned: []const u8,
    pending: []u8,
    before: []const ?fs.Entry,
    after: []?fs.Entry,
    next: u32 = 0,
    blocks: std.ArrayList(Block) = .empty,
    buf: []u8,

    fn write(t: *Tx, bytes: Str, kind: u8, tag: u32) !vt.Score {
        const h = t.im.header;
        while (t.next < t.owned.len and t.owned[t.next] != 0) t.next += 1;
        if (t.next == t.owned.len) return error.NoSpaceLeft;
        const addr = t.next;
        t.pending[addr] = 1;
        t.next += 1;
        const label = fs.Label{ .kind = kind, .tag = tag, .epoch = t.im.super.high };
        try t.blocks.append(t.a, .{ .addr = addr, .label = label });
        @memcpy(t.buf[0..bytes.len], bytes);
        vt.extend(kind, t.buf, bytes.len);
        const d = t.im.disk;
        try d.source.file.writePositionalAll(d.io, t.buf, h.blockOffset(h.data + addr));
        return fs.reference(addr);
    }

    fn source(t: *Tx, base: u8, data: Str) !fs.Entry {
        return t.build(base, data, null);
    }
    fn build(t: *Tx, base: u8, data: Str, previous: ?fs.Entry) !fs.Entry {
        const bs = t.im.header.block_size;
        const ps = bs - bs % 40;
        var e = fs.Entry{ .file = .{ .kind = base, .dsize = bs, .psize = ps, .size = std.math.cast(u48, data.len) orelse return error.FileTooBig } };
        if (data.len == 0) return e;
        var random: [4]u8 = undefined;
        t.im.disk.io.random(&random);
        e.tag = @max(32, std.mem.readInt(u32, &random, .big) & 0x7fffffff);
        var old = previous;
        if (old) |prev| {
            if (prev.file.dsize == bs and prev.tag >= 32) e.tag = prev.tag else old = null;
        }
        e.file.flags |= vt.Entry.local;
        const links = try t.a.alloc(vt.Score, (data.len - 1) / bs + 1);
        defer t.a.free(links);
        for (links, 0..) |*link, i| {
            const raw = data[i * bs ..];
            const bytes = raw[0..@min(bs, raw.len)];
            if (old) |prev| if (i * bs < prev.file.size) {
                const reader = fs.Reader{ .image = t.im };
                const score = try reader.leafScore(prev, i, t.buf);
                if (fs.local(score)) |addr| {
                    try reader.block(score, base, e.tag, t.buf);
                    if (eq(t.buf[0..bytes.len], bytes) and std.mem.allEqual(u8, t.buf[bytes.len..], 0)) {
                        if (t.owned[addr] == 0 or t.pending[addr] != 0) return error.BadLabel;
                        t.pending[addr] = 1;
                        link.* = score;
                        continue;
                    }
                }
            };
            link.* = try t.write(bytes, base, e.tag);
        }
        var n = links.len;
        while (n > 1) {
            if (e.file.kind & 7 == 7) return error.FileTooBig;
            e.file.kind += 1;
            var start: usize = 0;
            var count: usize = 0;
            while (start < n) {
                const end = @min(n, start + ps / 20);
                links[count] = try t.write(std.mem.sliceAsBytes(links[start..end]), e.file.kind, e.tag);
                count += 1;
                start = end;
            }
            n = count;
        }
        e.file.link = links[0];
        return e;
    }

    fn entry(t: *Tx, data: *std.ArrayList(u8), index: *u32, e: fs.Entry) !void {
        const bs = t.im.header.block_size;
        const per = bs / 40;
        const at = @as(usize, index.* / per) * bs + index.* % per * 40;
        try data.appendNTimes(t.a, 0, at - data.items.len);
        try data.appendSlice(t.a, &try e.pack());
        index.* += 1;
    }
    fn less(nodes: []const ?Node, left: usize, right: usize) bool {
        return std.mem.lessThan(u8, nodes[left].?.stat.name, nodes[right].?.stat.name);
    }

    fn folder(t: *Tx, parent: usize, depth: u16) anyerror!fs.Pair {
        if (depth > 256) return error.TooDeep;
        var children: std.ArrayList(usize) = .empty;
        defer children.deinit(t.a);
        for (t.nodes[1..], 1..) |slot, i| if (slot) |n| {
            if (n.parent == parent) try children.append(t.a, i);
        };
        std.mem.sort(usize, children.items, t.nodes, less);
        var data: std.ArrayList(u8) = .empty;
        defer data.deinit(t.a);
        var metadata = Metadata{ .a = t.a, .size = t.im.header.block_size };
        defer metadata.bytes.deinit(t.a);
        var index: u32 = 0;
        for (children.items, 0..) |i, j| {
            const node = &t.nodes[i].?;
            if (!vac.validName(node.stat.name)) return error.BadName;
            if (j != 0 and eq(node.stat.name, t.nodes[children.items[j - 1]].?.stat.name)) return error.DuplicateName;
            try metadata.add(node.*, index);
            if (node.isDir()) {
                const pair = try t.folder(i, depth + 1);
                try t.entry(&data, &index, pair.data);
                try t.entry(&data, &index, pair.metadata);
            } else {
                const stored = try t.build(0, node.data.items, t.before[i]);
                t.after[i] = stored;
                try t.entry(&data, &index, stored);
            }
        }
        return .{ .data = try t.source(8, data.items), .metadata = try t.source(0, metadata.bytes.items) };
    }

    fn root(t: *Tx) !fs.Entry {
        const pair = try t.folder(0, 0);
        var metadata = Metadata{ .a = t.a, .size = t.im.header.block_size };
        defer metadata.bytes.deinit(t.a);
        try metadata.add(t.nodes[0].?, 0);
        const meta = try t.source(0, metadata.bytes.items);
        var entries: [120]u8 = undefined;
        @memcpy(entries[0..40], &try pair.data.pack());
        @memcpy(entries[40..80], &try pair.metadata.pack());
        @memcpy(entries[80..120], &try meta.pack());
        return t.source(8, &entries);
    }

    fn commit(t: *Tx, active: fs.Entry, qid: u64) !void {
        const im = t.im;
        const h = im.header;
        const io = im.disk.io;
        const file = im.disk.source.file;
        const raw = try active.pack();
        for (t.blocks.items) |b| try file.writePositionalAll(io, &b.label.pack(), try h.labelOffset(b.addr));
        if (qid > im.super.qid) {
            var value: [8]u8 = undefined;
            std.mem.writeInt(u64, &value, qid, .big);
            try file.writePositionalAll(io, &value, h.blockOffset(h.super) + 14);
        }
        try file.sync(io);
        try file.writePositionalAll(io, &raw, h.blockOffset(h.data + im.super.active));
        try file.sync(io);
        const clear: [fs.Label.size]u8 = @splat(0);
        for (t.owned, 0..) |mark, i| {
            if (mark == 0 or t.pending[i] != 0) continue;
            try file.writePositionalAll(io, &clear, try h.labelOffset(@intCast(i)));
        }
        try file.sync(io);
    }
};

const Metadata = struct {
    a: Alloc,
    size: u16,
    bytes: std.ArrayList(u8) = .empty,
    count: u16 = 0,
    end: u16 = 0,

    fn add(m: *Metadata, node: Node, index: u32) !void {
        const s = node.stat;
        if (s.mode & ~@as(u32, dir | append | exclusive | 0o777) != 0) return error.UnsupportedMode;
        const mode = (s.mode & 0o777) | ((s.mode & dir) >> 16) | ((s.mode & append) >> 18) | ((s.mode & exclusive) >> 16);
        const d = vac.Dir{ .name = s.name, .uid = s.uid, .gid = s.gid, .mid = s.muid, .atime = s.atime, .mtime = s.mtime, .ctime = node.ctime orelse s.mtime, .mcount = s.qid.version, .mode = mode, .qid = s.qid.path, .index = index, .mindex = if (s.mode & dir != 0) index + 1 else fs.nil };
        var encoded = Io.Writer.Allocating.init(m.a);
        defer encoded.deinit();
        try d.pack(&encoded.writer, 9);
        const bytes = encoded.written();
        const cap = m.size / 100;
        const start = 12 + 4 * cap;
        if (bytes.len > m.size - start) return error.EntryTooLarge;
        if (m.end == 0 or m.count == cap or bytes.len > m.size - m.end) {
            try m.bytes.appendNTimes(m.a, 0, m.size);
            m.end = start;
            m.count = 0;
        }
        const block = m.bytes.items[m.bytes.items.len - m.size ..];
        std.mem.writeInt(u32, block[0..4], 0x5656fc7a, .big);
        std.mem.writeInt(u16, block[8..10], cap, .big);
        const slot = block[12 + m.count * 4 ..][0..4];
        std.mem.writeInt(u16, slot[0..2], m.end, .big);
        std.mem.writeInt(u16, slot[2..4], @intCast(bytes.len), .big);
        @memcpy(block[m.end..][0..bytes.len], bytes);
        m.count += 1;
        m.end += @intCast(bytes.len);
        std.mem.writeInt(u16, block[4..6], m.end, .big);
        std.mem.writeInt(u16, block[10..12], m.count, .big);
    }
};

fn save(a: Alloc, im: fs.Image, nodes: []const ?Node, qid: u64) !void {
    const owned = try @import("fossilcheck.zig").owned(a, .{ .image = im });
    defer a.free(owned);
    const prior = try a.alloc(?fs.Entry, nodes.len);
    defer a.free(prior);
    @memset(prior, null);
    try saveTree(a, im, nodes, qid, owned, prior);
}

// Keep maps for both versions until the commit succeeds. Only identical
// file leaves are shared. Source pointers and directories are rebuilt.
fn saveTree(a: Alloc, im: fs.Image, nodes: []const ?Node, qid: u64, owned: []u8, prior: []?fs.Entry) !void {
    const pending = try a.alloc(u8, owned.len);
    defer a.free(pending);
    @memset(pending, 0);
    pending[im.super.active] = 1;
    const after = try a.alloc(?fs.Entry, nodes.len);
    defer a.free(after);
    @memset(after, null);
    const buf = try a.alloc(u8, im.header.block_size);
    defer a.free(buf);
    var t = Tx{ .a = a, .im = im, .nodes = nodes, .owned = owned, .buf = buf, .before = prior, .after = after, .pending = pending };
    defer t.blocks.deinit(a);
    const root = try t.root();
    try t.commit(root, qid);
    @memcpy(owned, pending);
    @memcpy(prior, after);
}

test "local Fossil transaction reopens nested data and retains the old root on insufficient space" {
    const t = std.testing;
    const io = t.io;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "fs", .{ .read = true });
    defer file.close(io);
    try file.setLength(io, 2 * 1024 * 1024);
    try fs.format(io, a, file, 512, "test", false);
    const disk = @import("diskfs.zig").Disk{ .io = io, .source = .{ .file = file }, .size = 2 * 1024 * 1024 };
    var nodes: [3]?Node = @splat(null);
    defer for (&nodes) |*slot| {
        if (slot.*) |*n| n.deinit(a);
    };
    for ([_]Str{ "root", "active", "payload" }, 0..) |name, i| {
        nodes[i] = try Node.init(a, i -| 1, .{ .name = name, .uid = "adm", .gid = "adm", .mode = if (i < 2) dir | 0o755 else 0o644, .qid = .{ .path = i + 1 } });
    }
    const payload = &nodes[2].?;
    try payload.resize(a, 33 * 512 + 11);
    @memcpy(payload.data.items[33 * 512 ..], "hello world");
    try save(a, try fs.Image.open(disk), &nodes, 6);
    const im = try fs.Image.open(disk);
    try t.expectEqual(6, im.super.qid);
    try payload.resize(a, disk.size);
    try t.expectError(error.NoSpaceLeft, save(a, im, &nodes, 7));
    const r = fs.Reader{ .image = try fs.Image.open(disk) };
    var scratch: [512]u8 = undefined;
    var root = try fs.Iterator.init(a, &r, try r.root(&scratch));
    defer root.deinit();
    const active = (try root.next()).?;
    var it = try fs.Iterator.init(a, &r, active.children.?);
    defer it.deinit();
    const e = (try it.next()).?.data;
    var buf: [11]u8 = undefined;
    try t.expectEqual(11, try r.readAt(e, 33 * 512, &buf, &scratch));
    try t.expectEqualStrings("hello world", &buf);
}

pub const Action = struct { op: Str, args: Str };

fn parseMode(raw: Str) !u32 {
    var m: u32 = 0;
    for (raw, 0..) |c, i| switch (c) {
        'd' => m |= dir,
        'a' => m |= append,
        'l' => m |= exclusive,
        '0'...'7' => {
            const perm = try std.fmt.parseInt(u32, raw[i..], 8);
            if (perm > 0o777) return error.InvalidMode;
            return m | perm;
        },
        else => return error.InvalidMode,
    };
    return error.InvalidMode;
}

/// Writable single-epoch local images keep one shared in-memory tree. Reject
/// archives and metadata this representation cannot preserve on a fresh save.
pub const Editor = struct {
    a: Alloc,
    im: fs.Image,
    nodes: std.ArrayList(?Node) = .empty,
    qid: u64,
    total: u64 = 0,
    owned: []u8,
    prior: std.ArrayList(?fs.Entry) = .empty,

    pub fn open(a: Alloc, im: fs.Image) !Editor {
        const reader = fs.Reader{ .image = im };
        var e = Editor{ .a = a, .im = im, .qid = im.super.qid, .owned = try @import("fossilcheck.zig").owned(a, reader) };
        errdefer e.deinit();
        const buf = try a.alloc(u8, im.header.block_size);
        defer a.free(buf);
        try reader.block(fs.reference(im.super.active), vt.dir_type, 1, buf);
        const source = try fs.Entry.unpack(buf[0..40]);
        if (source.file.size != 120 or source.snap != 0) return error.BadRoot;
        const raw = try reader.leaf(source, 0, buf);
        const metadata = try fs.Entry.unpack(raw[80..120]);
        const root = try vac.Meta.init(try reader.leaf(metadata, 0, buf));
        if (root.count != 1) return error.BadRoot;
        _ = try e.insert(0, try root.get(0));
        try e.visit(reader, 0, try reader.root(buf), 0);
        const n = e.nodes.items.len;
        try e.nodes.resize(a, n + 2048);
        @memset(e.nodes.items[n..], null);
        try e.prior.resize(a, e.nodes.items.len);
        @memset(e.prior.items[n..], null);
        return e;
    }

    pub fn deinit(e: *Editor) void {
        for (e.nodes.items) |*slot| if (slot.*) |*n| n.deinit(e.a);
        e.nodes.deinit(e.a);
        e.prior.deinit(e.a);
        e.a.free(e.owned);
    }
    fn insert(e: *Editor, parent: usize, d: vac.Dir) !usize {
        if (d.mode & ~@as(u32, vac.directory | (1 << 12) | (1 << 13) | 0o777) != 0 or d.qidmax != null or d.qidoffset != 0) return error.UnsupportedMode;
        e.qid = @max(e.qid, try std.math.add(u64, d.qid, 1));
        const m = (d.mode & 0o777) | ((d.mode & vac.directory) << 16) | ((d.mode & (1 << 12)) << 18) | ((d.mode & (1 << 13)) << 16);
        const i = e.nodes.items.len;
        try e.nodes.ensureUnusedCapacity(e.a, 1);
        try e.prior.append(e.a, null);
        var n = try Node.init(e.a, parent, .{ .mode = m, .qid = .{ .path = d.qid, .version = d.mcount, .kind = @intCast(m >> 24) }, .name = d.name, .uid = d.uid, .gid = d.gid, .muid = d.mid, .mtime = d.mtime, .atime = d.atime });
        n.ctime = d.ctime;
        e.nodes.appendAssumeCapacity(n);
        return i;
    }
    fn visit(e: *Editor, r: fs.Reader, parent: usize, pair: fs.Pair, depth: u16) anyerror!void {
        if (depth > 256) return error.TooDeep;
        var it = try fs.Iterator.init(e.a, &r, pair);
        defer it.deinit();
        while (try it.next()) |item| {
            if (item.data.snap != 0 or item.data.archive != 0 or item.data.file.flags & vt.Entry.noarchive != 0) return error.UnsupportedSource;
            const i = try e.insert(parent, item.dir);
            if (item.children) |children| try e.visit(r, i, children, depth + 1) else {
                const n = &e.nodes.items[i].?;
                e.prior.items[i] = item.data;
                e.total += item.data.file.size;
                if (e.total >= max_file) return error.FileTooBig;
                try n.resize(e.a, @intCast(item.data.file.size));
                if (try r.readAt(item.data, 0, n.data.items, it.scratch) != item.data.file.size) return error.ShortRead;
            }
        }
    }

    fn find(e: *Editor, parent: usize, name: Str) ?usize {
        for (e.nodes.items[1..], 1..) |slot, i| if (slot) |n| {
            if (n.parent == parent and eq(n.stat.name, name)) return i;
        };
        return null;
    }
    fn edit(e: *Editor, op: Str, path: Str, fields: []const Str) !void {
        var parts = std.mem.tokenizeScalar(u8, path, '/');
        var name = parts.next() orelse return error.InvalidPath;
        var parent: usize = 0;
        while (parts.next()) |next| {
            parent = e.find(parent, name) orelse return error.FileNotFound;
            if (!e.nodes.items[parent].?.isDir()) return error.NotDir;
            name = next;
        }
        if (!vac.validName(name)) return error.BadName;
        const old = e.find(parent, name);
        const now: u32 = @intCast(Io.Timestamp.now(e.im.disk.io, .real).toSeconds());
        if (eq(op, "create")) {
            if (old != null) return error.PathAlreadyExists;
            const i = for (e.nodes.items, 0..) |slot, i| {
                if (slot == null) break i;
            } else return error.TooManyFiles;
            const uid = fields[0];
            const gid = fields[1];
            if (!vac.validName(uid) or !vac.validName(gid) or eq(uid, "noworld")) return error.BadUser;
            const m = try parseMode(fields[2]);
            const qid = e.qid;
            e.qid = try std.math.add(u64, qid, 1);
            e.nodes.items[i] = try Node.init(e.a, parent, .{ .name = name, .uid = uid, .gid = gid, .muid = uid, .mode = m, .qid = .{ .kind = @intCast(m >> 24), .path = qid }, .mtime = now, .atime = now });
        } else {
            const i = old orelse return error.FileNotFound;
            const n = &e.nodes.items[i].?;
            if (eq(op, "remove")) {
                for (e.nodes.items) |child| if (child) |c| {
                    if (c.parent == i) return error.DirNotEmpty;
                };
                e.total -= n.data.items.len;
                n.deinit(e.a);
                e.nodes.items[i] = null;
            } else {
                if (!eq(fields[0], "-") and !eq(fields[0], name) and e.find(parent, fields[0]) != null) return error.PathAlreadyExists;
                for (fields[0..3], [_]*Str{ &n.stat.name, &n.stat.uid, &n.stat.gid }) |value, field| {
                    if (eq(value, "-")) continue;
                    if (!vac.validName(value)) return error.BadName;
                    const copy = try e.a.dupe(u8, value);
                    e.a.free(field.*);
                    field.* = copy;
                }
                if (!eq(fields[3], "-")) {
                    const m = try parseMode(fields[3]);
                    if ((m & dir) != (n.stat.mode & dir)) return error.InvalidMode;
                    n.stat.mode = m;
                    n.stat.qid.kind = @intCast(m >> 24);
                }
                if (!eq(fields[4], "-")) {
                    if (n.isDir()) return error.IsDir;
                    const len = try std.fmt.parseInt(u48, fields[4], 0);
                    e.total = e.total - n.data.items.len + len;
                    if (e.total >= max_file) return error.FileTooBig;
                    try n.resize(e.a, @intCast(len));
                    n.stat.mtime = now;
                }
                n.stat.qid.version +%= 1;
                n.ctime = now;
            }
        }
        const pdir = &e.nodes.items[parent].?.stat;
        pdir.mtime = now;
        pdir.qid.version +%= 1;
    }
    pub fn apply(e: *Editor, actions: []const Action) !void {
        for (actions) |action| {
            var words = std.mem.tokenizeAny(u8, action.args, " \t\r");
            const path = words.next() orelse return error.MissingPath;
            if (eq(action.op, "remove")) {
                try e.edit("remove", path, &.{});
                while (words.next()) |next| try e.edit("remove", next, &.{});
                continue;
            }
            var fields: [5]Str = undefined;
            const args = fields[0..if (eq(action.op, "create")) @as(usize, 3) else 5];
            for (args) |*arg| arg.* = words.next() orelse return error.BadConfig;
            if (words.next() != null) return error.BadConfig;
            try e.edit(action.op, path, args);
        }
        if (actions.len != 0) try e.flush();
    }
    pub fn flush(e: *Editor) !void {
        try saveTree(e.a, e.im, e.nodes.items, e.qid, e.owned, e.prior.items);
        e.im.super.qid = e.qid;
    }
};

test "local Fossil reuses unchanged leaves on a mostly full disk" {
    const t = std.testing;
    const io = t.io;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "fs", .{ .read = true });
    defer file.close(io);
    try file.setLength(io, 2 * 1024 * 1024);
    try fs.format(io, a, file, 4096, "test", false);
    const disk = @import("diskfs.zig").Disk{ .io = io, .source = .{ .file = file }, .size = 2 * 1024 * 1024 };
    var editor = try Editor.open(a, try fs.Image.open(disk));
    defer editor.deinit();
    try editor.apply(&.{ .{ .op = "create", .args = "/active/file adm adm 644" }, .{ .op = "wstat", .args = "/active/file - - - - 1500000" } });
    const index = editor.find(editor.find(0, "active").?, "file").?;
    const r = fs.Reader{ .image = editor.im };
    var buf: [4096]u8 = undefined;
    const before = try r.leafScore(editor.prior.items[index].?, 1, &buf);
    editor.nodes.items[index].?.data.items[4] = 7;
    try editor.flush();
    try t.expectEqual(before, try r.leafScore(editor.prior.items[index].?, 1, &buf));
    var check = try Editor.open(a, try fs.Image.open(disk));
    defer check.deinit();
    const i = check.find(check.find(0, "active").?, "file").?;
    try t.expectEqual(7, check.nodes.items[i].?.data.items[4]);
}
