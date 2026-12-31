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
        var root_buf: [vt.Root.size]u8 = undefined;
        const root = try vt.Root.unpack(try c.read(link, vt.root_type, &root_buf));
        if (!mem.eql(u8, root.kind, "vac")) return error.NotVac;
        var buf: [120]u8 = undefined;
        const b = try c.read(root.link, vt.dir_type, &buf);
        vt.extend(vt.dir_type, &buf, b.len);
        const p = Pair{ .data = try vt.Entry.unpack(buf[0..40]), .meta = try vt.Entry.unpack(buf[40..80]) };
        if (p.data.kind < vt.dir_type or p.meta.kind >= vt.dir_type) return error.BadDirectory;
        return p;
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
