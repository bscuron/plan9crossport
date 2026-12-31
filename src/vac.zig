// VAC directory records and metadata blocks stored in Venti files.
const std = @import("std");
const Io = std.Io;
const mem = std.mem;
const Str = []const u8;
const Alloc = mem.Allocator;
const vt = @import("venti.zig");
const dir_magic = 0x1c4d9072;
const meta_magic = 0x5656fc79;

pub const directory = 1 << 15;
pub const symlink = 1 << 14;
pub const special = symlink | (1 << 13) | (1 << 21) | (1 << 22);
pub const max_block = 16 * 1024 * 1024;

fn takeString(in: *Io.Reader) !Str {
    const n = try in.takeInt(u16, .big);
    return in.take(n);
}
fn putString(out: *Io.Writer, s: Str) !void {
    try out.writeInt(u16, std.math.cast(u16, s.len) orelse return error.NameTooLong, .big);
    try out.writeAll(s);
}

/// Decoded strings borrow the underlying metadata block.
pub const Dir = struct {
    name: Str,
    index: u32,
    gen: u32 = 0,
    mindex: u32 = 0,
    mgen: u32 = 0,
    qid: u64 = 0,
    uid: Str = "",
    gid: Str = "",
    mid: Str = "",
    mtime: u32 = 0,
    mcount: u32 = 0,
    ctime: u32 = 0,
    atime: u32 = 0,
    mode: u32,
    qidoffset: u64 = 0,
    qidmax: ?u64 = null,

    pub fn isDir(d: Dir) bool {
        return d.mode & directory != 0;
    }
    pub fn unpack(buf: Str) !Dir {
        var in = Io.Reader.fixed(buf);
        if (try in.takeInt(u32, .big) != dir_magic) return error.BadDirectory;
        const version = try in.takeInt(u16, .big);
        if (version < 7 or version > 9) return error.BadVersion;
        const name = try takeString(&in);
        const index = try in.takeInt(u32, .big);
        var d = Dir{ .name = name, .index = index, .mode = 0, .mindex = index +% 1 };
        if (version == 9) {
            d.gen = try in.takeInt(u32, .big);
            d.mindex = try in.takeInt(u32, .big);
            d.mgen = try in.takeInt(u32, .big);
        }
        d.qid = try in.takeInt(u64, .big);
        if (version == 7) try in.discardAll(20);
        d.uid = try takeString(&in);
        d.gid = try takeString(&in);
        d.mid = try takeString(&in);
        d.mtime = try in.takeInt(u32, .big);
        d.mcount = try in.takeInt(u32, .big);
        d.ctime = try in.takeInt(u32, .big);
        d.atime = try in.takeInt(u32, .big);
        d.mode = try in.takeInt(u32, .big);
        while (in.bufferedLen() > 0) {
            const field = try in.takeByte();
            const bytes = try takeString(&in);
            switch (field) {
                1 => if (version < 9) {
                    if (bytes.len != 12) return error.BadDirectory;
                    if (d.mcount == 0) d.mcount = mem.readInt(u32, bytes[8..12], .big);
                },
                3 => {
                    if (bytes.len != 16 or d.qidmax != null) return error.BadDirectory;
                    d.qidoffset = mem.readInt(u64, bytes[0..8], .big);
                    d.qidmax = mem.readInt(u64, bytes[8..16], .big);
                },
                4 => if (version < 9) {
                    if (bytes.len != 4) return error.BadDirectory;
                    d.gen = mem.readInt(u32, bytes[0..4], .big);
                },
                else => {},
            }
        }
        return d;
    }

    pub fn pack(d: Dir, out: *Io.Writer, version: u16) !void {
        if (version != 8 and version != 9) return error.BadVersion;
        try out.writeInt(u32, dir_magic, .big);
        try out.writeInt(u16, version, .big);
        try putString(out, d.name);
        try out.writeInt(u32, d.index, .big);
        if (version == 9) for ([_]u32{ d.gen, d.mindex, d.mgen }) |n| try out.writeInt(u32, n, .big);
        try out.writeInt(u64, d.qid, .big);
        try putString(out, d.uid);
        try putString(out, d.gid);
        try putString(out, d.mid);
        for ([_]u32{ d.mtime, d.mcount, d.ctime, d.atime, d.mode }) |n| try out.writeInt(u32, n, .big);
        if (d.qidmax) |max| {
            try out.writeAll("\x03\x00\x10");
            try out.writeInt(u64, d.qidoffset, .big);
            try out.writeInt(u64, max, .big);
        }
        if (version == 8 and d.gen != 0) {
            try out.writeAll("\x04\x00\x04");
            try out.writeInt(u32, d.gen, .big);
        }
    }
};

pub const Meta = struct {
    buf: Str,
    start: usize,
    count: usize,

    pub fn init(buf: Str) !Meta {
        if (buf.len < 12) return error.BadMetadata;
        const magic = mem.readInt(u32, buf[0..4], .big);
        if (magic != meta_magic and magic != meta_magic + 1) return error.BadMetadata;
        const size = mem.readInt(u16, buf[4..6], .big);
        const capacity: usize = mem.readInt(u16, buf[8..10], .big);
        const n = mem.readInt(u16, buf[10..12], .big);
        const start = 12 + capacity * 4;
        if (size > buf.len or start > size or n > capacity) return error.BadMetadata;
        return .{ .buf = buf[0..size], .start = start, .count = n };
    }
    pub fn get(m: Meta, i: usize) !Dir {
        if (i >= m.count) return error.BadIndex;
        const p = m.buf[12 + i * 4 ..];
        const pos: usize = mem.readInt(u16, p[0..2], .big);
        const n = mem.readInt(u16, p[2..4], .big);
        if (pos < m.start or pos + n > m.buf.len) return error.BadMetadata;
        return Dir.unpack(m.buf[pos..][0..n]);
    }
};

pub const Pair = struct {
    data: vt.Entry,
    meta: vt.Entry,

    pub fn open(c: *vt.Client, link: vt.Score) !Pair {
        return (try readRoot(c, link)).pair;
    }
};

const RootInfo = struct { pair: Pair, meta: [40]u8, blocksize: u32 };
/// Fossil stores the three root entries behind one more directory entry.
pub fn rootEntries(c: *vt.Client, link: vt.Score, buf: *[120]u8) !void {
    var raw = try c.read(link, vt.dir_type, buf);
    if (raw.len <= 80) {
        vt.extend(vt.dir_type, buf, raw.len);
        const outer = try vt.Entry.unpack(buf[0..40]);
        if (outer.kind != vt.dir_type or outer.flags & vt.Entry.active == 0) return error.BadRoot;
        raw = try c.read(outer.link, vt.dir_type, buf);
    }
    if (raw.len <= 80) return error.BadRoot;
    vt.extend(vt.dir_type, buf, raw.len);
}

fn readRoot(c: *vt.Client, link: vt.Score) !RootInfo {
    var root_buf: [vt.Root.size]u8 = undefined;
    const root = try vt.Root.unpack(try c.read(link, vt.root_type, &root_buf));
    if (!mem.eql(u8, root.kind, "vac")) return error.NotVac;
    var buf: [120]u8 = undefined;
    try rootEntries(c, root.link, &buf);
    const p = Pair{ .data = try vt.Entry.unpack(buf[0..40]), .meta = try vt.Entry.unpack(buf[40..80]) };
    if (p.data.kind < vt.dir_type or p.meta.kind >= vt.dir_type) return error.BadDirectory;
    return .{ .pair = p, .meta = buf[80..120].*, .blocksize = root.blocksize };
}

/// Root metadata bounds the qid space when composing archives.
pub const Archive = struct {
    pair: Pair,
    maxqid: u64,
    blocksize: u32,

    pub fn open(a: Alloc, c: *vt.Client, link: vt.Score) !Archive {
        const root = try readRoot(c, link);
        const meta = try vt.Entry.unpack(&root.meta);
        var file = try vt.File.open(a, c, meta, max_block);
        defer file.close(a);
        const buf = try a.alloc(u8, meta.dsize);
        defer a.free(buf);
        const n = try file.readAt(0, buf);
        const m = try Meta.init(buf[0..n]);
        const d = try m.get(0);
        if (!d.isDir()) return error.BadDirectory;
        return .{ .pair = root.pair, .maxqid = d.qidmax orelse d.qid, .blocksize = root.blocksize };
    }
};

/// Iterate the metadata and read each indexed Venti entry from its
/// directory file. Names in the returned record last until the next call.
pub const Iterator = struct {
    a: Alloc,
    data: vt.File,
    meta: vt.File,
    buf: []u8,
    pos: u64 = 0,
    block: ?Meta = null,
    index: usize = 0,

    pub fn init(a: Alloc, c: *vt.Client, dir: Pair) !Iterator {
        var data = try vt.File.open(a, c, dir.data, max_block);
        errdefer data.close(a);
        var meta = try vt.File.open(a, c, dir.meta, max_block);
        errdefer meta.close(a);
        return .{ .a = a, .data = data, .meta = meta, .buf = try a.alloc(u8, dir.meta.dsize) };
    }
    pub fn deinit(it: *Iterator) void {
        it.a.free(it.buf);
        it.data.close(it.a);
        it.meta.close(it.a);
    }
    fn entry(it: *Iterator, index: u32, gen: u32, dir: bool) !vt.Entry {
        const dsize = it.data.entry.dsize;
        const per = dsize / 40;
        const pos = @as(u64, index / per) * dsize + index % per * 40;
        var b: [40]u8 = undefined;
        if (try it.data.readAt(pos, &b) != 40) return error.BadIndex;
        const e = try vt.Entry.unpack(&b);
        if (e.flags & vt.Entry.active == 0 or e.gen != gen or (e.kind >= vt.dir_type) != dir) return error.BadIndex;
        return e;
    }
    pub const Item = struct { dir: Dir, data: vt.Entry, children: ?Pair };
    pub fn next(it: *Iterator) !?Item {
        while (it.block == null or it.index == it.block.?.count) {
            const n = try it.meta.readAt(it.pos, it.buf);
            if (n == 0) return null;
            it.pos += n;
            it.block = try Meta.init(it.buf[0..n]);
            it.index = 0;
        }
        const d = try it.block.?.get(it.index);
        it.index += 1;
        if (!validName(d.name)) return error.BadName;
        const e = try it.entry(d.index, d.gen, d.isDir());
        const children: ?Pair = if (d.isDir()) .{ .data = e, .meta = try it.entry(d.mindex, d.mgen, false) } else null;
        return .{ .dir = d, .data = e, .children = children };
    }
};

pub fn validName(name: Str) bool {
    return name.len > 0 and !mem.eql(u8, name, ".") and !mem.eql(u8, name, "..") and mem.indexOfAny(u8, name, "/\\\x00") == null;
}

test "VAC directory records, optional fields, invalid offsets and truncation" {
    const t = std.testing;
    const d = Dir{ .name = "example", .mode = directory | 0o755, .index = 7, .mindex = 8, .gen = 3, .qid = 9, .uid = "usr", .gid = "grp", .qidmax = 12 };
    var block: [256]u8 = @splat(0);
    for ([_]u16{ 8, 9 }) |version| {
        var out = Io.Writer.fixed(block[16..]);
        try d.pack(&out, version);
        const encoded = out.buffered();
        try t.expectEqualDeep(d, try Dir.unpack(encoded));
        for (0..encoded.len - 19 - 7) |i| {
            if (Dir.unpack(encoded[0..i])) |_| return error.ExpectedTruncation else |_| {}
        }
        mem.writeInt(u32, block[0..4], meta_magic, .big);
        mem.writeInt(u16, block[4..6], @intCast(encoded.len + 16), .big);
        mem.writeInt(u16, block[8..10], 1, .big);
        mem.writeInt(u16, block[10..12], 1, .big);
        mem.writeInt(u16, block[12..14], 16, .big);
        mem.writeInt(u16, block[14..16], @intCast(encoded.len), .big);
        const m = try Meta.init(&block);
        try t.expectEqualDeep(d, try m.get(0));
        block[13] = 0;
        try t.expectError(error.BadMetadata, m.get(0));
    }
}

/// Build a directory entry stream and its metadata index. The legacy
/// MetaMagic comparison sorts the longer of two equal prefixes first.
pub const Builder = struct {
    a: Alloc,
    client: *vt.Client,
    blocksize: u32,
    data: std.ArrayList(u8) = .empty,
    meta: std.ArrayList(u8) = .empty,
    count: u32 = 0,
    names: std.StringHashMapUnmanaged(void) = .empty,

    pub fn deinit(b: *Builder) void {
        var names = b.names.keyIterator();
        while (names.next()) |name| b.a.free(name.*);
        b.names.deinit(b.a);
        b.data.deinit(b.a);
        b.meta.deinit(b.a);
    }

    fn newBlock(b: *Builder) !void {
        if (b.blocksize < 512 or b.blocksize > 65535) return error.InvalidBlockSize;
        const start = b.meta.items.len;
        try b.meta.resize(b.a, start + b.blocksize);
        const p = b.meta.items[start..];
        @memset(p, 0);
        const n: u16 = @intCast(b.blocksize / 100);
        mem.writeInt(u32, p[0..4], meta_magic, .big);
        mem.writeInt(u16, p[4..6], 12 + n * 4, .big);
        mem.writeInt(u16, p[8..10], n, .big);
    }

    fn insert(b: *Builder, d: Dir, encoded: Str) !void {
        if (b.meta.items.len == 0) try b.newBlock();
        while (true) {
            const p = b.meta.items[b.meta.items.len - b.blocksize ..];
            const m = try Meta.init(p);
            const end = m.buf.len + encoded.len;
            if (end > p.len or 12 + m.count * 4 == m.start) {
                if (m.count == 0) return error.EntryTooLarge;
                try b.newBlock();
                continue;
            }
            var i: usize = 0;
            while (i < m.count) : (i += 1) {
                const name = (try m.get(i)).name;
                const n = @min(name.len, d.name.len);
                const order = mem.order(u8, d.name[0..n], name[0..n]);
                if (order == .eq and name.len == d.name.len) return error.DuplicateName;
                if (order == .lt or (order == .eq and d.name.len > name.len)) break;
            }
            const pos = 12 + i * 4;
            const last = 12 + m.count * 4;
            mem.copyBackwards(u8, p[pos + 4 .. last + 4], p[pos..last]);
            mem.writeInt(u16, p[pos..][0..2], @intCast(m.buf.len), .big);
            mem.writeInt(u16, p[pos + 2 ..][0..2], @intCast(encoded.len), .big);
            mem.writeInt(u16, p[10..12], @intCast(m.count + 1), .big);
            mem.writeInt(u16, p[4..6], @intCast(end), .big);
            @memcpy(p[m.buf.len..end], encoded);
            return;
        }
    }

    fn append(b: *Builder, e: vt.Entry) !void {
        const epb = b.blocksize / 40;
        const offset = @as(usize, b.count / epb) * b.blocksize + b.count % epb * 40;
        const old = b.data.items.len;
        try b.data.resize(b.a, offset + 40);
        @memset(b.data.items[old..offset], 0);
        @memcpy(b.data.items[offset..][0..40], &try e.pack());
        b.count = try std.math.add(u32, b.count, 1);
    }

    pub fn add(b: *Builder, dir: Dir, entry: vt.Entry, meta: ?vt.Entry) !void {
        if (!validName(dir.name) or dir.isDir() != (meta != null)) return error.BadDirectory;
        if (b.names.contains(dir.name)) return error.DuplicateName;
        try b.names.ensureUnusedCapacity(b.a, 1);
        b.names.putAssumeCapacity(try b.a.dupe(u8, dir.name), {});
        var d = dir;
        d.index = b.count;
        d.gen = entry.gen;
        try b.append(entry);
        if (meta) |m| {
            d.mindex = b.count;
            d.mgen = m.gen;
            try b.append(m);
        }
        var encoded: Io.Writer.Allocating = .init(b.a);
        defer encoded.deinit();
        try d.pack(&encoded.writer, if (d.mgen != 0) 9 else 8);
        try b.insert(d, encoded.written());
    }

    pub fn store(b: *Builder, base: u8, in: *Io.Reader) !vt.Entry {
        const psize = @min(b.blocksize / 20 * 20, 60000);
        var stored = try vt.writeFile(b.a, b.client, in, base, psize, b.blocksize);
        // Fossil interprets the local flag as an on-disk block address.
        // VAC entries always refer to Venti scores.
        stored.flags &= ~@as(u8, vt.Entry.local);
        return stored;
    }

    pub fn finish(b: *Builder) !Pair {
        var entries = Io.Reader.fixed(b.data.items);
        var metadata = Io.Reader.fixed(b.meta.items);
        return .{ .data = try b.store(vt.dir_type, &entries), .meta = try b.store(vt.data_type, &metadata) };
    }

    pub fn publish(b: *Builder, maxqid: u64, prev: vt.Score) !vt.Score {
        return b.publishRoot(maxqid, prev, false);
    }
    pub fn publishRoot(b: *Builder, maxqid: u64, prev: vt.Score, fossil: bool) !vt.Score {
        const pair = try b.finish();
        var parent = Builder{ .a = b.a, .client = b.client, .blocksize = b.blocksize };
        defer parent.deinit();
        const d = Dir{ .name = "/", .index = 0, .mindex = 1, .uid = "vac", .gid = "vac", .mode = directory | 0o777, .qidmax = maxqid };
        var buf: [256]u8 = undefined;
        var out = Io.Writer.fixed(&buf);
        try d.pack(&out, 8);
        try parent.insert(d, out.buffered());
        var metadata = Io.Reader.fixed(parent.meta.items);
        const meta = try b.store(vt.data_type, &metadata);
        var block: [120]u8 = undefined;
        @memcpy(block[0..40], &try pair.data.pack());
        @memcpy(block[40..80], &try pair.meta.pack());
        @memcpy(block[80..120], &try meta.pack());
        var link = try b.client.write(vt.dir_type, vt.truncate(vt.dir_type, &block));
        if (fossil) {
            const outer = vt.Entry{ .kind = vt.dir_type, .dsize = b.blocksize, .psize = b.blocksize - b.blocksize % 40, .size = 120, .link = link };
            link = try b.client.write(vt.dir_type, vt.truncate(vt.dir_type, &try outer.pack()));
        }
        const root = vt.Root{ .name = if (fossil) "fossil" else "", .kind = "vac", .link = link, .blocksize = b.blocksize, .prev = prev };
        const result = try b.client.write(vt.root_type, &try root.pack());
        try b.client.sync();
        return result;
    }
};

test "VAC metadata orders prefixes, pages indexes and pads directory blocks" {
    const t = std.testing;
    var reader = Io.Reader.fixed("");
    var writer = Io.Writer.fixed(&.{});
    var c = vt.Client{ .in = &reader, .out = &writer };
    var b = Builder{ .a = t.allocator, .client = &c, .blocksize = 512 };
    defer b.deinit();
    const e = vt.Entry{ .psize = 500, .dsize = 512, .kind = 0 };
    for ([_]Str{ "a", "aa", "b", "cd", "e", "f", "g", "h", "i", "j", "k", "l", "m" }) |name| try b.add(.{ .name = name, .index = 0, .mode = 0o644 }, e, null);
    try t.expectError(error.DuplicateName, b.add(.{ .name = "a", .index = 0, .mode = 0o644 }, e, null));
    const m = try Meta.init(b.meta.items[0..512]);
    try t.expectEqualStrings("aa", (try m.get(0)).name);
    try t.expectEqualStrings("a", (try m.get(1)).name);
    try t.expectEqual(3 * 512, b.meta.items.len);
    try t.expectEqualDeep(e, try vt.Entry.unpack(b.data.items[512..552]));
}
