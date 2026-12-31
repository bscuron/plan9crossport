// Fossil disk format. Block addresses in the header are absolute. Other
// local addresses start at the first data block. Packed values are big endian.
const std = @import("std");
const Io = std.Io;
const Alloc = std.mem.Allocator;
const Str = []const u8;
const mem = std.mem;
const vt = @import("venti.zig");
const vac = @import("vac.zig");
const Disk = @import("diskfs.zig").Disk;
pub const nil = std.math.maxInt(u32);
pub const snapshot_bit = 1 << 20;
pub const offset = 128 * 1024;
pub const config_offset = offset - 1024;
pub const config_magic = "fossil config\n";

fn get(comptime T: type, p: Str) T {
    return mem.readInt(T, p[0..@sizeOf(T)], .big);
}
fn put(comptime T: type, p: []u8, v: T) void {
    mem.writeInt(T, p[0..@sizeOf(T)], v, .big);
}

pub const Header = struct {
    pub const magic = 0x3776ae89;
    block_size: u16,
    super: u32,
    label: u32,
    data: u32,
    end: u32,

    pub fn layout(size: u64, bs: u16) !Header {
        if (bs == 0 or bs % 512 != 0) return error.InvalidBlockSize;
        const blocks = std.math.cast(u32, size / bs) orelse return error.DiskTooLarge;
        if (blocks < @as(u32, offset) * 10 / bs) return error.DiskTooSmall;
        const per: u64 = bs / Label.size;
        const super: u32 = @as(u32, offset) / bs + 2;
        const label = super + 1;
        const data_blocks = per * (blocks - label) / (per + 1);
        const data: u32 = @intCast(label + (data_blocks + per - 1) / per);
        return .{ .block_size = bs, .super = super, .label = label, .data = data, .end = data + @as(u32, @intCast(data_blocks)) };
    }
    pub fn pack(h: Header) [512]u8 {
        var b: [512]u8 = @splat(0);
        put(u32, &b, magic);
        put(u16, b[4..], 1);
        put(u16, b[6..], h.block_size);
        for ([_]u32{ h.super, h.label, h.data, h.end }, 0..) |v, i| put(u32, b[8 + i * 4 ..], v);
        return b;
    }
    pub fn unpack(b: Str) !Header {
        if (b.len < 24 or get(u32, b) != magic or get(u16, b[4..]) != 1) return error.BadFossilHeader;
        const h = Header{ .block_size = get(u16, b[6..]), .super = get(u32, b[8..]), .label = get(u32, b[12..]), .data = get(u32, b[16..]), .end = get(u32, b[20..]) };
        if (h.block_size == 0 or h.block_size % 512 != 0 or h.blockOffset(h.super) < offset + 512 or h.super >= h.label or h.label >= h.data or h.data >= h.end) return error.BadFossilHeader;
        if (@as(u64, h.data - h.label) * (h.block_size / Label.size) < h.count()) return error.BadFossilHeader;
        return h;
    }
    pub fn blockOffset(h: Header, i: u32) u64 {
        return @as(u64, i) * h.block_size;
    }
    pub fn count(h: Header) u32 {
        return h.end - h.data;
    }
    pub fn labelOffset(h: Header, index: u32) !u64 {
        if (index >= h.count()) return error.BadBlock;
        const per = h.block_size / Label.size;
        return h.blockOffset(h.label + index / per) + index % per * Label.size;
    }
};

pub const Super = struct {
    pub const magic = 0x2340a3b1;
    low: u32 = 1,
    high: u32 = 1,
    qid: u64,
    active: u32,
    next: u32 = nil,
    current: u32 = nil,
    last: vt.Score = vt.empty,
    name: [128]u8 = @splat(0),

    pub fn pack(s: Super) [512]u8 {
        var b: [512]u8 = @splat(0);
        put(u32, &b, magic);
        put(u16, b[4..], 1);
        put(u32, b[6..], s.low);
        put(u32, b[10..], s.high);
        put(u64, b[14..], s.qid);
        put(u32, b[22..], s.active);
        put(u32, b[26..], s.next);
        put(u32, b[30..], s.current);
        @memcpy(b[34..54], &s.last);
        @memcpy(b[54..182], &s.name);
        return b;
    }
    pub fn unpack(b: Str) !Super {
        if (b.len < 182 or get(u32, b) != magic or get(u16, b[4..]) != 1) return error.BadSuperblock;
        var s = Super{ .low = get(u32, b[6..]), .high = get(u32, b[10..]), .qid = get(u64, b[14..]), .active = get(u32, b[22..]), .next = get(u32, b[26..]), .current = get(u32, b[30..]), .last = b[34..54].*, .name = b[54..182].* };
        if (s.low == 0 or s.low > s.high or s.qid == 0) return error.BadSuperblock;
        s.name[127] = 0;
        return s;
    }
};

pub const Label = struct {
    pub const size = 14;
    pub const allocated = 1;
    pub const copied = 2;
    pub const archived = 4;
    pub const closed = 8;
    pub const bad = 255;

    kind: u8,
    state: u8 = allocated,
    epoch: u32 = 1,
    close: u32 = nil,
    tag: u32,
    pub fn pack(l: Label) [size]u8 {
        var b: [size]u8 = undefined;
        b[0] = l.state;
        b[1] = l.kind;
        put(u32, b[2..], l.epoch);
        put(u32, b[6..], l.close);
        put(u32, b[10..], l.tag);
        return b;
    }
    pub fn unpack(b: Str) !Label {
        if (b.len < size) return error.BadLabel;
        const l = Label{ .state = b[0], .kind = b[1], .epoch = get(u32, b[2..]), .close = get(u32, b[6..]), .tag = get(u32, b[10..]) };
        if (l.kind > 16) return error.BadLabel;
        if (l.state != 0 and l.state != bad) {
            if (l.state & allocated == 0 or l.state > 15 or (l.state & closed == 0) != (l.close == nil)) return error.BadLabel;
        }
        return l;
    }
};

pub fn local(link: vt.Score) ?u32 {
    if (!mem.allEqual(u8, link[0..16], 0)) return null;
    const addr = get(u32, link[16..]);
    return if (addr == nil) null else addr;
}
pub fn reference(addr: u32) vt.Score {
    var link: vt.Score = @splat(0);
    put(u32, link[16..], addr);
    return link;
}

pub const Entry = struct {
    file: vt.Entry,
    archive: u8 = 0,
    snap: u32 = 0,
    tag: u32 = 0,

    pub fn pack(e: Entry) ![40]u8 {
        var buf = try e.file.pack();
        if (e.file.flags & vt.Entry.local != 0) {
            if (local(e.file.link) == null) return error.BadLocalAddress;
            buf[27] = e.archive;
            put(u32, buf[28..], e.snap);
            put(u32, buf[32..], e.tag);
        }
        return buf;
    }
    pub fn unpack(buf: Str) !Entry {
        var e = Entry{ .file = try vt.Entry.unpack(buf) };
        // Some VAC writers leave the local bit set after writing a global
        // score. A Fossil-local record always has seven leading zero bytes.
        if (!mem.allEqual(u8, buf[20..27], 0)) e.file.flags &= ~@as(u8, vt.Entry.local);
        if (e.file.flags & vt.Entry.local != 0) {
            e.archive = buf[27];
            e.snap = get(u32, buf[28..]);
            e.tag = get(u32, buf[32..]);
            e.file.link = reference(get(u32, buf[36..]));
        }
        return e;
    }
};

pub const Image = struct {
    disk: Disk,
    header: Header,
    super: Super,

    pub fn open(disk: Disk) !Image {
        var buf: [512]u8 = undefined;
        try disk.read(offset, &buf);
        const h = try Header.unpack(&buf);
        if (h.blockOffset(h.end) > disk.size) return error.TruncatedImage;
        try disk.read(h.blockOffset(h.super), &buf);
        const super = try Super.unpack(&buf);
        if (super.active >= h.count()) return error.BadRoot;
        return .{ .disk = disk, .header = h, .super = super };
    }
    pub fn label(im: *const Image, addr: u32) !Label {
        var b: [Label.size]u8 = undefined;
        try im.disk.read(try im.header.labelOffset(addr), &b);
        return Label.unpack(&b);
    }
    pub fn read(im: *const Image, addr: u32, buf: []u8) !void {
        if (addr >= im.header.count() or buf.len > im.header.block_size) return error.BadBlock;
        try im.disk.read(im.header.blockOffset(im.header.data + addr), buf);
    }
};

test "Fossil layout, local scores, entries and epochs" {
    const t = std.testing;
    const h = try Header.layout(8 * 1024 * 1024, 8192);
    try t.expectEqual(1003, h.count());
    try t.expectEqual(h, try Header.unpack(&h.pack()));
    const s = Super{ .qid = 5, .active = 2 };
    try t.expectEqual(s, try Super.unpack(&s.pack()));
    const l = Label{ .kind = 8, .tag = 1 };
    try t.expectEqual(l, try Label.unpack(&l.pack()));
    var closed = l;
    closed.state |= Label.closed;
    try t.expectError(error.BadLabel, Label.unpack(&closed.pack()));
    const e = Entry{ .file = .{ .psize = 8180, .dsize = 8192, .kind = 8, .flags = 33, .size = 120, .link = reference(1) }, .archive = 1, .snap = 100, .tag = 34 };
    try t.expectEqual(e, try Entry.unpack(&try e.pack()));
    try t.expectEqual(1, local(e.file.link).?);
    try t.expect(local(vt.empty) == null);
}

fn meta(buf: []u8, names: []const Str, first: u64, stamp: u32) !void {
    const cap: u16 = @intCast(buf.len / 100);
    var pos: usize = 12 + 4 * cap;
    put(u32, buf, 0x5656fc7a);
    put(u16, buf[8..], cap);
    put(u16, buf[10..], @intCast(names.len));
    for (names, 0..) |name, i| {
        const index: u32 = @intCast(i * 2);
        const d = vac.Dir{ .name = name, .index = index, .mindex = index + 1, .qid = first + i, .uid = "adm", .gid = "adm", .mid = "adm", .mtime = stamp, .ctime = stamp, .atime = stamp, .mcount = if (first == 1) 3 else 0, .mode = vac.directory | 0o555 };
        var out = Io.Writer.fixed(buf[pos..]);
        try d.pack(&out, 9);
        put(u16, buf[12 + i * 4 ..], @intCast(pos));
        put(u16, buf[14 + i * 4 ..], @intCast(out.end));
        pos += out.end;
    }
    put(u16, buf[4..], @intCast(pos));
}

fn localEntry(bs: u16, l: Label, addr: u32, n: u48) ![40]u8 {
    const e = Entry{ .tag = l.tag, .file = .{ .kind = l.kind, .flags = vt.Entry.active | vt.Entry.local, .dsize = bs, .psize = bs - bs % 40, .size = n, .link = reference(addr) } };
    return e.pack();
}

pub const Archive = struct {
    entries: [120]u8,
    qid: u64,

    /// Fossil archives may wrap the three root entries in another source.
    pub fn load(a: Alloc, c: *vt.Client, score: vt.Score, bs: u16) !Archive {
        var root_buf: [vt.Root.size]u8 = undefined;
        const root = try vt.Root.unpack(try c.read(score, vt.root_type, &root_buf));
        if (!mem.eql(u8, root.kind, "vac") or root.blocksize > bs) return error.BadRoot;
        var ar = Archive{ .entries = @splat(0), .qid = 0 };
        var raw = try c.read(root.link, vt.dir_type, &ar.entries);
        if (raw.len <= 80) {
            vt.extend(vt.dir_type, &ar.entries, raw.len);
            const outer = try vt.Entry.unpack(ar.entries[0..40]);
            if (outer.kind != vt.dir_type or outer.flags & vt.Entry.active == 0) return error.BadRoot;
            raw = try c.read(outer.link, vt.dir_type, &ar.entries);
        }
        if (raw.len <= 80) return error.BadRoot;
        vt.extend(vt.dir_type, &ar.entries, raw.len);
        for (0..3) |i| {
            const block = ar.entries[i * 40 ..][0..40];
            const e = try vt.Entry.unpack(block);
            if (e.flags & vt.Entry.active == 0 or e.dsize > bs or e.psize > bs or (e.kind >= vt.dir_type) != (i == 0) or local(e.link) != null) return error.BadRoot;
            block[8] &= ~@as(u8, vt.Entry.local);
            if (i == 2) {
                var file = try vt.File.open(a, c, e, bs);
                defer file.close(a);
                const buf = try a.alloc(u8, e.dsize);
                defer a.free(buf);
                const n = try file.readAt(0, buf);
                const m = try vac.Meta.init(buf[0..n]);
                const d = try m.get(0);
                ar.qid = d.qidmax orelse return error.MissingQidRange;
                if (ar.qid == 0) return error.MissingQidRange;
            }
        }
        return ar;
    }
};

/// Format a pre-sized regular file. The config sector and all space before
/// the filesystem header are left intact.
pub fn format(io: Io, a: Alloc, file: Io.File, bs: u16, name: Str, force: bool) !void {
    return formatArchive(io, a, file, bs, name, force, null);
}

pub fn formatArchive(io: Io, a: Alloc, file: Io.File, bs: u16, name: Str, force: bool, archive: ?Archive) !void {
    const stat = try file.stat(io);
    if (stat.kind != .file) return error.RegularFileRequired;
    const h = try Header.layout(stat.size, bs);
    const buf = try a.alloc(u8, bs);
    defer a.free(buf);
    if (try file.readPositionalAll(io, buf, offset) != bs) return error.ShortRead;
    if (!force and get(u32, buf) == Header.magic) return error.AlreadyFormatted;
    const now: u32 = @intCast(Io.Timestamp.now(io, .real).toSeconds());
    var super = Super{ .qid = 5, .active = 2 };
    const n = @min(name.len, 127);
    @memcpy(super.name[0..n], name[0..n]);
    var labels: [5]Label = undefined;
    for (&labels, [_]u8{ 0, 8, 8, 8, 0 }, 0..) |*l, kind, i| {
        var rnd: [4]u8 = undefined;
        io.random(&rnd);
        l.* = .{ .kind = kind, .tag = if (i == 2) 1 else @max(get(u32, &rnd) & 0x7fffffff, 32) };
    }
    const allocated: usize = if (archive != null) 2 else labels.len;
    if (archive) |ar| {
        super.qid = ar.qid;
        super.active = 1;
        labels[0].kind = vt.dir_type;
        labels[1] = labels[2];
    }
    // Populate the allocated blocks before publishing the new header.
    for (0..allocated) |i| {
        @memset(buf, 0);
        if (archive) |ar| {
            if (i == 0) @memcpy(buf[0..120], &ar.entries) else @memcpy(buf[0..40], &try localEntry(bs, labels[0], 0, 120));
        } else switch (i) {
            0 => try meta(buf, &.{"root"}, 1, now),
            1 => {
                @memcpy(buf[0..40], &try localEntry(bs, labels[3], 3, 240));
                @memcpy(buf[40..80], &try localEntry(bs, labels[4], 4, bs));
                @memcpy(buf[80..120], &try localEntry(bs, labels[0], 0, bs));
            },
            2 => @memcpy(buf[0..40], &try localEntry(bs, labels[1], 1, 120)),
            3 => for (0..6) |j| {
                const e = vt.Entry{ .psize = bs - bs % 20, .dsize = bs, .kind = if (j % 2 == 0) vt.dir_type else vt.data_type };
                @memcpy(buf[j * 40 ..][0..40], &try e.pack());
            },
            4 => try meta(buf, &.{ "active", "archive", "snapshot" }, 2, now),
            else => unreachable,
        }
        try file.writePositionalAll(io, buf, h.blockOffset(h.data + @as(u32, @intCast(i))));
    }
    @memset(buf, 0);
    for (h.label..h.data) |i| {
        if (i == h.label) for (labels[0..allocated], 0..) |l, j| {
            @memcpy(buf[j * Label.size ..][0..Label.size], &l.pack());
        };
        try file.writePositionalAll(io, buf, h.blockOffset(@intCast(i)));
        if (i == h.label) @memset(buf, 0);
    }
    @memcpy(buf[0..512], &super.pack());
    try file.writePositionalAll(io, buf, h.blockOffset(h.super));
    try file.sync(io);
    @memcpy(buf[0..512], &h.pack());
    try file.writePositionalAll(io, buf, offset);
    try file.sync(io);
}

test "Fossil fresh filesystem contains three directories and preserves configuration" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const f = try tmp.dir.createFile(t.io, "fs", .{ .read = true });
    defer f.close(t.io);
    try f.setLength(t.io, 8 * 1024 * 1024);
    try f.writePositionalAll(t.io, config_magic, config_offset);
    for ([_]u16{ 512, 4096, 8192 }) |size| {
        try format(t.io, t.allocator, f, size, "testing", true);
        try t.expectError(error.AlreadyFormatted, format(t.io, t.allocator, f, size, "testing", false));
        const disk = try Disk.open(t.io, tmp.dir, "fs");
        defer disk.close();
        const image = try Image.open(disk);
        try t.expectEqual(1, (try image.label(image.super.active)).tag);
        var b: [8192]u8 = undefined;
        try image.read(4, b[0..size]);
        const m = try vac.Meta.init(b[0..size]);
        for ([_]Str{ "active", "archive", "snapshot" }, 0..) |name, i| try t.expectEqualStrings(name, (try m.get(i)).name);
        const reader = Reader{ .image = image };
        var it = try Iterator.init(t.allocator, &reader, try reader.root(b[0..size]));
        defer it.deinit();
        for ([_]Str{ "snapshot", "archive", "active" }) |name| {
            const item = (try it.next()).?;
            try t.expectEqualStrings(name, item.dir.name);
            try t.expect(item.children != null);
        }
        try t.expect(try it.next() == null);
        try disk.read(config_offset, b[0..config_magic.len]);
        try t.expectEqualStrings(config_magic, b[0..config_magic.len]);
    }
}

/// Traverses local copy-on-write trees and Venti links. A caller may supply
/// a shared disk cache, but must serialize overlapping use of a Venti client.
pub const Reader = struct {
    image: Image,
    client: ?*vt.Client = null,

    pub fn block(r: *const Reader, link: vt.Score, kind: u8, tag: u32, buf: []u8) !void {
        if (buf.len > r.image.header.block_size) return error.InvalidBlockSize;
        if (local(link)) |addr| {
            const l = try r.image.label(addr);
            if (l.state == 0 or l.state == Label.bad or l.kind != kind or l.tag != tag) return error.BadLabel;
            try r.image.read(addr, buf);
        } else if (mem.eql(u8, &link, &vt.empty)) vt.extend(kind, buf, 0) else {
            const c = r.client orelse return error.NoVentiAddress;
            const raw = try c.read(link, kind, buf);
            vt.extend(kind, buf, raw.len);
        }
    }

    pub fn leafScore(r: *const Reader, e: Entry, index: u64, scratch: []u8) !vt.Score {
        const f = e.file;
        if (f.dsize > scratch.len or f.psize > scratch.len or f.dsize < 256 or f.psize < 256) return error.InvalidBlockSize;
        const per = f.psize / 20;
        var path: [7]usize = undefined;
        const depth = f.kind & 7;
        var remaining = index;
        for (path[0..depth]) |*i| {
            i.* = @intCast(remaining % per);
            remaining /= per;
        }
        if (remaining != 0) return error.BadIndex;
        var link = f.link;
        var level = depth;
        while (level != 0) : (level -= 1) {
            try r.block(link, (f.kind & 8) + level, e.tag, scratch[0..f.psize]);
            link = scratch[path[level - 1] * 20 ..][0..20].*;
        }
        return link;
    }

    pub fn leaf(r: *const Reader, e: Entry, index: u64, scratch: []u8) !Str {
        const link = try r.leafScore(e, index, scratch);
        const f = e.file;
        const dest = scratch[0..f.dsize];
        try r.block(link, f.kind & 8, e.tag, dest);
        return dest;
    }

    pub fn readAt(r: *const Reader, e: Entry, pos: u64, buf: []u8, scratch: []u8) !usize {
        if (e.file.dsize == 0) return error.InvalidBlockSize;
        const len: usize = @intCast(@min(buf.len, e.file.size -| pos));
        var n: usize = 0;
        while (n < len) {
            const at = pos + n;
            const b = try r.leaf(e, at / e.file.dsize, scratch);
            const start: usize = @intCast(at % e.file.dsize);
            const take = @min(b.len - start, len - n);
            @memcpy(buf[n..][0..take], b[start..][0..take]);
            n += take;
        }
        return n;
    }

    pub fn root(r: *const Reader, scratch: []u8) !Pair {
        const addr = r.image.super.active;
        try r.block(reference(addr), vt.dir_type, 1, scratch);
        const e = try Entry.unpack(scratch[0..40]);
        if (e.file.kind < vt.dir_type or e.file.size < 120) return error.BadRoot;
        const b = try r.leaf(e, 0, scratch);
        const pair = Pair{ .data = try Entry.unpack(b[0..40]), .metadata = try Entry.unpack(b[40..80]) };
        if (pair.data.file.kind < vt.dir_type or pair.metadata.file.kind >= vt.dir_type) return error.BadRoot;
        return pair;
    }
};

pub const Pair = struct { data: Entry, metadata: Entry };

pub const Iterator = struct {
    r: *const Reader,
    pair: Pair,
    a: Alloc,
    scratch: []u8,
    bytes: []u8,
    pos: u64 = 0,
    cur: ?vac.Meta = null,
    index: usize = 0,

    pub fn init(a: Alloc, r: *const Reader, pair: Pair) !Iterator {
        const bs = r.image.header.block_size;
        if (pair.metadata.file.dsize > bs or pair.data.file.dsize > bs or pair.data.file.dsize < 256 or pair.metadata.file.dsize < 256) return error.InvalidBlockSize;
        const bytes = try a.alloc(u8, pair.metadata.file.dsize);
        errdefer a.free(bytes);
        return .{ .r = r, .pair = pair, .a = a, .scratch = try a.alloc(u8, bs), .bytes = bytes };
    }
    pub fn deinit(it: *Iterator) void {
        it.a.free(it.bytes);
        it.a.free(it.scratch);
    }
    fn entry(it: *Iterator, index: u32, gen: u32, isdir: bool) !Entry {
        const bs = it.pair.data.file.dsize;
        const per = bs / 40;
        const pos = @as(u64, index / per) * bs + index % per * 40;
        var raw: [40]u8 = undefined;
        if (try it.r.readAt(it.pair.data, pos, &raw, it.scratch) != 40) return error.BadIndex;
        const e = try Entry.unpack(&raw);
        if (e.file.flags & vt.Entry.active == 0 or e.file.gen != gen or (e.file.kind >= 8) != isdir) return error.BadIndex;
        return e;
    }
    pub const Item = struct { dir: vac.Dir, data: Entry, children: ?Pair };
    /// Names in the returned item borrow the iterator's metadata buffer.
    pub fn next(it: *Iterator) !?Item {
        while (it.index == 0) {
            const n = try it.r.readAt(it.pair.metadata, it.pos, it.bytes, it.scratch);
            if (n == 0) return null;
            it.pos += n;
            it.cur = try vac.Meta.init(it.bytes[0..n]);
            it.index = it.cur.?.count;
        }
        it.index -= 1;
        const d = try it.cur.?.get(it.index);
        if (!vac.validName(d.name)) return error.BadName;
        const e = try it.entry(d.index, d.gen, d.isDir());
        const pair: ?Pair = if (d.isDir()) .{ .data = e, .metadata = try it.entry(d.mindex, d.mgen, false) } else null;
        return .{ .dir = d, .data = e, .children = pair };
    }
};

// Build a standalone VAC archive from a directory without modifying
// Fossil's epoch, current root or labels. Reuse Venti data scores where
// possible and stream local data into a bounded pointer tree.
const Export = struct {
    r: *const Reader,
    scratch: []u8,

    fn copyFile(x: Export, b: *vac.Builder, e: Entry) !vt.Entry {
        if (local(e.file.link) == null) return e.file;
        var tree = try vt.FileBuilder.init(b.a, b.client, vt.data_type, e.file.psize, e.file.dsize);
        defer tree.deinit(b.a);
        var remaining = e.file.size;
        var i: u64 = 0;
        while (remaining != 0) : (i += 1) {
            const block = try x.r.leaf(e, i, x.scratch);
            const n = @min(remaining, block.len);
            try tree.append(try b.client.write(vt.data_type, vt.truncate(vt.data_type, block[0..n])), n);
            remaining -= @intCast(n);
        }
        var result = try tree.finish();
        result.gen = e.file.gen;
        result.flags &= ~@as(u8, vt.Entry.local);
        return result;
    }
    fn add(x: Export, b: *vac.Builder, item: Iterator.Item, depth: u16) anyerror!void {
        if (item.data.file.flags & vt.Entry.noarchive != 0 or (item.data.snap != 0 and item.data.archive == 0)) return;
        if (item.children) |children| {
            var child = vac.Builder{ .a = b.a, .client = b.client, .blocksize = b.blocksize };
            defer child.deinit();
            try x.dir(&child, children, depth + 1);
            const pair = try child.finish();
            try b.add(item.dir, pair.data, pair.meta);
        } else try b.add(item.dir, try x.copyFile(b, item.data), null);
    }
    fn dir(x: Export, b: *vac.Builder, pair: Pair, depth: u16) !void {
        if (depth > 256) return error.DirectoryTooDeep;
        var it = try Iterator.init(b.a, x.r, pair);
        defer it.deinit();
        while (try it.next()) |item| try x.add(b, item, depth);
    }
};

pub fn exportVac(a: Alloc, r: *const Reader, path: Str) !vt.Score {
    const bs = r.image.header.block_size;
    const scratch = try a.alloc(u8, bs);
    defer a.free(scratch);
    const x = Export{ .r = r, .scratch = scratch };
    var b = vac.Builder{ .a = a, .client = r.client orelse return error.NoVentiAddress, .blocksize = bs };
    defer b.deinit();
    var pair = try r.root(scratch);
    var parts = mem.tokenizeScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (mem.eql(u8, part, ".")) continue;
        if (!vac.validName(part)) return error.BadName;
        var it = try Iterator.init(a, r, pair);
        defer it.deinit();
        while (try it.next()) |item| {
            if (!mem.eql(u8, item.dir.name, part)) continue;
            if (item.children) |children| {
                pair = children;
                break;
            }
            if (parts.next() != null) return error.NotDirectory;
            try x.add(&b, item, 0);
            return b.publish(r.image.super.qid, r.image.super.last);
        } else return error.FileNotFound;
    }
    try x.dir(&b, pair, 0);
    return b.publish(r.image.super.qid, r.image.super.last);
}
