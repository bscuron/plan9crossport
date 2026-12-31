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

/// Format a pre-sized regular file. The config sector and all space before
/// the filesystem header are left intact.
pub fn format(io: Io, a: Alloc, file: Io.File, bs: u16, name: Str, force: bool) !void {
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
    // Populate the five allocated blocks before publishing the new header.
    for (0..labels.len) |i| {
        @memset(buf, 0);
        switch (i) {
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
        if (i == h.label) for (labels, 0..) |l, j| {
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
        try disk.read(config_offset, b[0..config_magic.len]);
        try t.expectEqualStrings(config_magic, b[0..config_magic.len]);
    }
}
