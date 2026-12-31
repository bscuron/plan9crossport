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
const p = @import("ninep.zig");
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
    next: u32 = 0,
    blocks: std.ArrayList(Block) = .empty,
    buf: []u8,

    fn write(t: *Tx, bytes: Str, kind: u8, tag: u32) !vt.Score {
        const h = t.im.header;
        while (t.next < t.owned.len and t.owned[t.next] != 0) t.next += 1;
        if (t.next == t.owned.len) return error.NoSpaceLeft;
        const addr = t.next;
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
        const bs = t.im.header.block_size;
        const ps = bs - bs % 40;
        var e = fs.Entry{ .file = .{ .kind = base, .dsize = bs, .psize = ps, .size = std.math.cast(u48, data.len) orelse return error.FileTooBig } };
        if (data.len == 0) return e;
        var random: [4]u8 = undefined;
        t.im.disk.io.random(&random);
        e.tag = @max(32, std.mem.readInt(u32, &random, .big) & 0x7fffffff);
        e.file.flags |= vt.Entry.local;
        const links = try t.a.alloc(vt.Score, (data.len - 1) / bs + 1);
        defer t.a.free(links);
        for (links, 0..) |*link, i| {
            const raw = data[i * bs ..];
            link.* = try t.write(raw[0..@min(bs, raw.len)], base, e.tag);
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
            try metadata.add(node.stat, index);
            if (node.isDir()) {
                const pair = try t.folder(i, depth + 1);
                try t.entry(&data, &index, pair.data);
                try t.entry(&data, &index, pair.metadata);
            } else try t.entry(&data, &index, try t.source(0, node.data.items));
        }
        return .{ .data = try t.source(8, data.items), .metadata = try t.source(0, metadata.bytes.items) };
    }

    fn root(t: *Tx) !fs.Entry {
        const pair = try t.folder(0, 0);
        var metadata = Metadata{ .a = t.a, .size = t.im.header.block_size };
        defer metadata.bytes.deinit(t.a);
        try metadata.add(t.nodes[0].?.stat, 0);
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
            if (mark == 0 or i == im.super.active) continue;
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

    fn add(m: *Metadata, s: p.Stat, index: u32) !void {
        if (s.mode & ~@as(u32, dir | append | exclusive | 0o777) != 0) return error.UnsupportedMode;
        const mode = (s.mode & 0o777) | ((s.mode & dir) >> 16) | ((s.mode & append) >> 18) | ((s.mode & exclusive) >> 16);
        const d = vac.Dir{ .name = s.name, .uid = s.uid, .gid = s.gid, .mid = s.muid, .atime = s.atime, .mtime = s.mtime, .ctime = s.mtime, .mcount = s.qid.version, .mode = mode, .qid = s.qid.path, .index = index, .mindex = if (s.mode & dir != 0) index + 1 else fs.nil };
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

pub fn save(a: Alloc, im: fs.Image, nodes: []const ?Node, qid: u64) !void {
    const owned = try @import("fossilcheck.zig").owned(a, .{ .image = im });
    defer a.free(owned);
    const buf = try a.alloc(u8, im.header.block_size);
    defer a.free(buf);
    var t = Tx{ .a = a, .im = im, .nodes = nodes, .owned = owned, .buf = buf };
    defer t.blocks.deinit(a);
    const root = try t.root();
    try t.commit(root, qid);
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
