// Venti index section, bucket, entry and Bloom filter records.
// The first 256 KiB of a section is reserved. Bloom files start at byte 0.
const std = @import("std");
const vp = @import("ventipart.zig");
const Io = std.Io;
const Alloc = std.mem.Allocator;
const Str = []const u8;
const mem = std.mem;
const vt = @import("venti.zig");
const va = @import("ventiarena.zig");
pub const Name = va.Name;
pub const table_size = 512 * 1024;
pub const base = 1024 * 1024;

pub fn name(text: Str) !Name {
    if (text.len == 0 or text.len >= 64) return error.BadName;
    for (text) |c| if (c <= 32 or c >= 127) return error.BadName;
    var b: Name = @splat(0);
    @memcpy(b[0..text.len], text);
    return b;
}

pub const Section = struct {
    pub const magic = 0xd15c5ec7;
    version: u32,
    section: Name,
    index: Name = @splat(0),
    block_size: u32,
    block_base: u32,
    blocks: u32,
    start: u32 = 0,
    stop: u32 = 0,
    bucket_magic: u32,

    pub fn table(s: Section) u32 {
        return mem.alignForward(u32, va.blank + 512, s.block_size);
    }
    pub fn capacity(s: Section) u32 {
        return (s.block_size - 6) / Entry.size;
    }
    pub fn init(io: Io, version: u32, bs: u32, length: u64, label: Str) !Section {
        if (!validSize(bs) or (version != 1 and version != 2)) return error.BadSection;
        var s = Section{ .version = version, .section = try name(label), .block_size = bs, .block_base = 0, .blocks = 0, .bucket_magic = 0 };
        s.block_base = s.table() + table_size;
        if (length < @as(u64, s.block_base) + bs) return error.FileTooSmall;
        s.blocks = std.math.cast(u32, (length - s.block_base) / bs) orelse return error.FileTooLarge;
        if (version == 2) while (s.bucket_magic == 0) {
            io.random(mem.asBytes(&s.bucket_magic));
        };
        return s;
    }
    fn validSize(n: u32) bool {
        return n >= 512 and n <= 65536 and std.math.isPowerOfTwo(n);
    }
    pub fn pack(s: Section) [512]u8 {
        var b: [512]u8 = @splat(0);
        mem.writeInt(u32, b[0..4], magic, .big);
        mem.writeInt(u32, b[4..8], s.version, .big);
        @memcpy(b[8..72], &s.section);
        @memcpy(b[72..136], &s.index);
        for ([_]u32{ s.block_size, s.block_base, s.blocks, s.start, s.stop, s.bucket_magic }, 0..) |v, i| mem.writeInt(u32, b[136 + i * 4 ..][0..4], v, .big);
        return b;
    }
    pub fn unpack(b: Str, length: u64) !Section {
        if (b.len < 160 or mem.readInt(u32, b[0..4], .big) != magic) return error.BadSection;
        const version = mem.readInt(u32, b[4..8], .big);
        if (version != 1 and version != 2) return error.BadVersion;
        const s = Section{
            .version = version,
            .section = b[8..72].*,
            .index = b[72..136].*,
            .block_size = mem.readInt(u32, b[136..140], .big),
            .block_base = mem.readInt(u32, b[140..144], .big),
            .blocks = mem.readInt(u32, b[144..148], .big),
            .start = mem.readInt(u32, b[148..152], .big),
            .stop = mem.readInt(u32, b[152..156], .big),
            .bucket_magic = if (version == 2) mem.readInt(u32, b[156..160], .big) else 0,
        };
        if (!validSize(s.block_size) or s.block_base <= s.table() or s.block_base % s.block_size != 0 or s.blocks == 0 or s.start > s.stop or s.stop - s.start > s.blocks) return error.BadSection;
        if (@as(u64, s.block_base) + @as(u64, s.blocks) * s.block_size > length) return error.TruncatedSection;
        _ = try name(mem.sliceTo(&s.section, 0));
        return s;
    }
    pub fn bucket(s: Section, index: u32) !u64 {
        if (index < s.start or index >= s.stop) return error.BadBucket;
        return @as(u64, s.block_base) + @as(u64, index - s.start) * s.block_size;
    }
};

pub const Entry = struct {
    pub const size = 38;
    score: vt.Score,
    address: u64,
    length: u16,
    kind: u8,
    blocks: u8,

    pub fn pack(e: Entry) [size]u8 {
        var b: [size]u8 = @splat(0);
        @memcpy(b[0..20], &e.score);
        mem.writeInt(u64, b[26..34], e.address, .big);
        mem.writeInt(u16, b[34..36], e.length, .big);
        b[36] = vt.toDisk(e.kind);
        b[37] = e.blocks;
        return b;
    }
    pub fn unpack(b: Str) !Entry {
        if (b.len < size) return error.ShortEntry;
        return .{ .score = b[0..20].*, .address = mem.readInt(u64, b[26..34], .big), .length = mem.readInt(u16, b[34..36], .big), .kind = vt.fromDisk(b[36]), .blocks = b[37] };
    }
};

pub const Bucket = struct {
    bytes: []u8,
    count: u16,
    magic: u32,
    pub fn open(buf: []u8, magic: u32) !Bucket {
        if (buf.len < 6) return error.BadBucket;
        const n = if (magic != 0 and mem.readInt(u32, buf[2..6], .big) != magic) 0 else mem.readInt(u16, buf[0..2], .big);
        if (n > (buf.len - 6) / Entry.size) return error.BadBucket;
        return .{ .bytes = buf, .count = n, .magic = magic };
    }
    pub fn get(b: Bucket, i: usize) !Entry {
        if (i >= b.count) return error.BadIndex;
        return Entry.unpack(b.bytes[6 + i * Entry.size ..]);
    }
    pub fn insert(b: *Bucket, e: Entry) !void {
        const encoded = e.pack();
        var i: usize = 0;
        while (i < b.count) : (i += 1) {
            const current = b.bytes[6 + i * Entry.size ..][0..Entry.size];
            const order = mem.order(u8, encoded[0..20], current[0..20]);
            if (order == .lt or (order == .eq and encoded[36] < current[36])) break;
            if (order == .eq and encoded[36] == current[36]) {
                @memcpy(current, &encoded);
                return;
            }
        }
        const end = 6 + @as(usize, b.count) * Entry.size;
        if (end + Entry.size > b.bytes.len or b.count == 65535) return error.BucketFull;
        const start = 6 + i * Entry.size;
        mem.copyBackwards(u8, b.bytes[start + Entry.size .. end + Entry.size], b.bytes[start..end]);
        @memcpy(b.bytes[start..][0..Entry.size], &encoded);
        b.count += 1;
        mem.writeInt(u16, b.bytes[0..2], b.count, .big);
        mem.writeInt(u32, b.bytes[2..6], b.magic, .big);
    }
};

pub const Bloom = struct {
    pub const magic = 0xb1004ead;
    pub const max_size = 512 * 1024 * 1024;
    size: u32,
    hashes: u32,
    pub fn init(length: u64, blocks: u64, hashes: u32) !Bloom {
        if (hashes > 32 or (hashes != 0 and blocks != 0)) return error.BadCount;
        if (length < 1024 * 1024) return error.FileTooSmall;
        var n = std.math.floorPowerOfTwo(u32, @intCast(@min(max_size, length)));
        var k = hashes;
        if (blocks != 0) {
            while (n / 8 >= blocks) n /= 2;
            const bits = @as(u64, n) * 8 / blocks;
            k = @intCast(@min(32, bits * 7 / 10));
        }
        if (n < 512) return error.BadSize;
        return .{ .size = n, .hashes = if (k == 0) 32 else k };
    }
    pub fn pack(b: Bloom) [16]u8 {
        var data: [16]u8 = undefined;
        for ([_]u32{ magic, 1, b.hashes, b.size }, 0..) |v, i| mem.writeInt(u32, data[i * 4 ..][0..4], v, .big);
        return data;
    }
    pub fn unpack(buf: Str) !Bloom {
        if (buf.len < 16 or mem.readInt(u32, buf[0..4], .big) != magic or mem.readInt(u32, buf[4..8], .big) != 1) return error.BadBloom;
        const b = Bloom{ .hashes = mem.readInt(u32, buf[8..12], .big), .size = mem.readInt(u32, buf[12..16], .big) };
        if (b.hashes == 0 or b.hashes > 32 or b.size < 512 or b.size > max_size or !std.math.isPowerOfTwo(b.size)) return error.BadBloom;
        return b;
    }
};

pub fn clear(a: Alloc, disk: @import("diskfs.zig").Disk, start: u64, end: u64) !void {
    if (start > end or end > disk.size) return error.PastEnd;
    const buf = try a.alloc(u8, 256 * 1024);
    defer a.free(buf);
    @memset(buf, 0);
    var p = start;
    while (p < end) {
        const n = @min(buf.len, end - p);
        try vp.write(disk, buf[0..n], p);
        p += n;
    }
}

test "index section layout, bucket ordering and magic, Bloom header" {
    const t = std.testing;
    const length = 4 * 1024 * 1024;
    for ([_]u32{ 1, 2 }) |version| {
        const s = try Section.init(t.io, version, 8192, length, "abc");
        try t.expectEqual(415, s.blocks);
        try t.expectEqual(215, s.capacity());
        try t.expectEqual(s, try Section.unpack(&s.pack(), length));
    }
    var block: [512]u8 = @splat(0xff);
    var b = try Bucket.open(&block, 123);
    try t.expectEqual(0, b.count);
    var e = Entry{ .score = @splat(2), .kind = 0, .length = 512, .address = 123456, .blocks = 1 };
    try b.insert(e);
    e.score = @splat(1);
    try b.insert(e);
    e.address = 654321;
    try b.insert(e);
    try t.expectEqual(2, b.count);
    try t.expectEqual(e, try b.get(0));
    try t.expectEqual(2, (try Bucket.open(&block, 123)).count);
    const bloom = try Bloom.init(length, 0, 8);
    try t.expectEqual(bloom, try Bloom.unpack(&bloom.pack()));
}
