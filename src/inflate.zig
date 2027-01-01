// Plan 9 raw DEFLATE decoder. Fetch only bytes needed by the current
// symbol so the caller can continue at a trailer or the next member.
const std = @import("std");
const model = @import("flatecost.zig");
const flate = @import("flate.zig");
const Reader = std.Io.Reader;
const Writer = std.Io.Writer;
const Error = Reader.Error || error{ OversubscribedHuffmanTree, InvalidCode };

const Bits = struct {
    in: *Reader,
    value: u32 = 0,
    used: u5 = 0,

    fn get(r: *Bits, n: u5) Reader.Error!u32 {
        while (r.used < n) {
            r.value |= @as(u32, try r.in.takeByte()) << r.used;
            r.used += 8;
        }
        const value = r.value & ((@as(u32, 1) << n) - 1);
        r.value >>= n;
        r.used -= n;
        return value;
    }
};

const Codes = struct {
    counts: [16]u16 = @splat(0),
    symbols: [288]u16 = undefined,
    max: usize = 0,

    fn init(lengths: []const u8) Error!Codes {
        var t = Codes{};
        var i: usize = 0;
        var slots: usize = 1;
        for (1..16) |bits| {
            for (lengths, 0..) |n, sym| if (n == bits) {
                t.symbols[i] = @intCast(sym);
                t.counts[bits] += 1;
                i += 1;
            };
            slots *= 2;
            if (t.counts[bits] > slots) return error.OversubscribedHuffmanTree;
            slots -= t.counts[bits];
            if (t.counts[bits] > 0) t.max = bits;
        }
        return t;
    }

    fn next(t: *const Codes, r: *Bits) Error!u16 {
        var code: u32 = 0;
        var first: u32 = 0;
        var start: usize = 0;
        for (t.counts[1..][0..t.max]) |n| {
            code = (code << 1) | try r.get(1);
            const index = code -% first;
            if (index < n) return t.symbols[start + index];
            first = (first + n) << 1;
            start += n;
        }
        return error.InvalidCode;
    }
};

fn fixed(symbol: usize) u8 {
    return if (symbol < 144) 8 else if (symbol < 256) 9 else if (symbol < 280) 7 else 8;
}

const Trees = struct {
    lit: Codes,
    dist: Codes,

    fn read(r: *Bits, dynamic: bool) Error!Trees {
        var lengths: [320]u8 = undefined;
        if (!dynamic) {
            for (0..288) |i| lengths[i] = fixed(i);
            @memset(lengths[288..], 5);
            return .{ .lit = try .init(lengths[0..288]), .dist = try .init(lengths[288..]) };
        }
        const nl = try r.get(5) + 257;
        const nd = try r.get(5) + 1;
        const nc = try r.get(4) + 4;
        const order = model.order;
        var lens: [19]u8 = @splat(0);
        for (order[0..nc]) |i| lens[i] = @intCast(try r.get(3));
        const table = try Codes.init(&lens);
        var i: usize = 0;
        while (i < nl + nd) {
            const sym = try table.next(r);
            const n = switch (sym) {
                16 => try r.get(2) + 3,
                17 => try r.get(3) + 3,
                18 => try r.get(7) + 11,
                else => 1,
            };
            if (n > nl + nd - i or (sym == 16 and i == 0)) return error.InvalidCode;
            @memset(lengths[i..][0..n], if (sym < 16) @intCast(sym) else if (sym == 16) lengths[i - 1] else 0);
            i += n;
        }
        return .{ .lit = try .init(lengths[0..nl]), .dist = try .init(lengths[nl .. nl + nd]) };
    }
};

// A full window is immediately written. Keep the partial window until a
// final block succeeds, including across block boundaries.
const History = struct {
    bytes: [32768]u8 = undefined,
    pos: usize = 0,
    size: u64 = 0,
    crc: std.hash.Crc32 = .init(),
    adler: ?u32,
    out: ?*Writer,

    fn flush(h: *History) !void {
        if (h.pos == 0) return;
        const bytes = h.bytes[0..h.pos];
        if (h.out) |out| try out.writeAll(bytes);
        h.crc.update(bytes);
        if (h.adler) |*v| v.* = flate.adler32(v.*, bytes);
        h.size += bytes.len;
        h.pos = 0;
    }

    fn add(h: *History, byte: u8) !void {
        h.bytes[h.pos] = byte;
        h.pos += 1;
        if (h.pos == h.bytes.len) try h.flush();
    }

    fn copy(h: *History, distance: u32, length: u32) !void {
        if (distance > h.size + h.pos) return error.InvalidMatch;
        var from: u15 = @truncate(h.pos + h.bytes.len - distance);
        for (0..length) |_| {
            try h.add(h.bytes[from]);
            from +%= 1;
        }
    }
};

fn stored(in: *Reader, h: *History) !void {
    var header: [4]u8 = undefined;
    if (try in.readSliceShort(&header) != header.len) return error.WrongStoredBlockNlen;
    const n = std.mem.readInt(u16, header[0..2], .little);
    if (n != ~std.mem.readInt(u16, header[2..4], .little)) return error.WrongStoredBlockNlen;
    var remaining: usize = n;
    while (remaining != 0) {
        const chunk = @min(h.bytes.len - h.pos, remaining);
        // uncblock returns without setting an input error on a short
        // payload, which libflate reports as FlateInternal.
        if (try in.readSliceShort(h.bytes[h.pos..][0..chunk]) != chunk) return error.FlateInternal;
        h.pos += chunk;
        if (h.pos == h.bytes.len) try h.flush();
        remaining -= chunk;
    }
}

fn block(r: *Bits, h: *History) !bool {
    const final = try r.get(1) != 0;
    const kind = try r.get(2);
    if (kind == 3) return error.InvalidBlockType;
    if (kind == 0) {
        r.used = 0;
        r.value = 0;
        try stored(r.in, h);
        return final;
    }
    const tables = try Trees.read(r, kind == 2);
    const lengths = [_]u16{ 3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258 };
    while (true) {
        const code = try tables.lit.next(r);
        if (code == 256) return final;
        if (code < 256) {
            try h.add(@intCast(code));
            continue;
        }
        if (code > 285) return error.InvalidCode;
        const i = code - 257;
        const lbits: u5 = if (i == 28) 0 else @intCast((i / 4) -| 1);
        const length = lengths[i] + try r.get(lbits);
        const d = try tables.dist.next(r);
        if (d > 29) return error.InvalidCode;
        const dbits: u5 = @intCast((d / 2) -| 1);
        const base: u32 = if (d < 4) d else @as(u32, 2 + d % 2) << dbits;
        const distance = 1 + base + try r.get(dbits);
        try h.copy(distance, length);
    }
}

pub fn run(alloc: std.mem.Allocator, in: *Reader, out: ?*Writer, zlib: bool) !flate.Stats {
    const history = try alloc.create(History);
    defer alloc.destroy(history);
    history.* = .{ .adler = if (zlib) 1 else null, .out = out };
    var bits = Bits{ .in = in };
    while (!try block(&bits, history)) {}
    try history.flush();
    if (history.adler) |adler| {
        var trailer: [4]u8 = undefined;
        try in.readSliceAll(&trailer);
        if (std.mem.readInt(u32, &trailer, .big) != adler) return error.BadChecksum;
    }
    return .{ .size = history.size, .crc = history.crc.final() };
}

test "inflate preserves history across sync flush and overlapping matches" {
    const compressed = "JLJNIMK\xcf\x00\x00\x00\x00\xff\xffK$@\x03\x00";
    var in = Reader.fixed(compressed);
    var bits = Bits{ .in = &in };
    var h = History{ .adler = null, .out = null };
    try std.testing.expect(!try block(&bits, &h));
    try std.testing.expectEqual(8, h.pos);
    try std.testing.expect(!try block(&bits, &h));
    try std.testing.expectEqual(8, h.pos);
    try std.testing.expect(try block(&bits, &h));
    try std.testing.expectEqualStrings("abcdefghabcdefghabcdefghabcdefghabcdefgh", h.bytes[0..h.pos]);
    try std.testing.expectEqual(compressed.len, in.seek);
}

test "inflate consumption on reserved blocks, truncated input and invalid matches" {
    const t = std.testing;
    // Status and number of calls returning a byte from libflate's get.
    const cases = [_]struct { []const u8, usize, anyerror }{
        .{ "", 0, error.EndOfStream },
        .{ "\x07tail", 1, error.InvalidBlockType },
        .{ "\x03", 1, error.EndOfStream },
        .{ "\x03\x02\x00tail", 2, error.InvalidMatch },
        .{ "\x01\x03\x00\xfc\xffab", 7, error.FlateInternal },
        .{ "\x01\x03\x00\xff\xffabc", 5, error.WrongStoredBlockNlen },
        .{ "\x01\x03\x00\xfc", 4, error.WrongStoredBlockNlen },
    };
    for (cases) |case| {
        var in = Reader.fixed(case[0]);
        var bytes: [8]u8 = undefined;
        var out = Writer.fixed(&bytes);
        try t.expectError(case[2], flate.inflate(t.allocator, &in, &out));
        try t.expectEqual(case[1], in.seek);
        try t.expectEqual(0, out.end);
    }
}

test "inflate commits only complete history windows before a failure" {
    const t = std.testing;
    var src: [32778]u8 = undefined;
    @memcpy(src[0..5], "\x00\x00\x80\xff\x7f");
    @memset(src[5..32773], 'Y');
    @memcpy(src[32773..], "\x07tail");
    var bytes: [32768]u8 = undefined;
    var in = Reader.fixed(&src);
    var out = Writer.fixed(&bytes);
    try t.expectError(error.InvalidBlockType, flate.inflate(t.allocator, &in, &out));
    try t.expectEqualStrings("tail", in.buffered());
    try t.expectEqualSlices(u8, src[5..32773], out.buffered());
    in = Reader.fixed(&src);
    out = Writer.fixed(bytes[0..3]);
    try t.expectError(error.WriteFailed, flate.inflate(t.allocator, &in, &out));
    try t.expectEqual(32773, in.seek);
    try t.expectEqualStrings("YYY", out.buffered());
}

test "zlib stream consumes a short trailer while block decoder reserves it" {
    const t = std.testing;
    const member = "\x78\x01\x33\x34\x32\x36\x31\x35\x33\xb7\xb0\x04\x00\x09\x1e\x01\xde";
    var bytes: [9]u8 = undefined;
    var out = Writer.fixed(&bytes);
    var in = Reader.fixed(member[0 .. member.len - 1]);
    try t.expectError(error.EndOfStream, flate.inflatezlib(t.allocator, &in, &out));
    try t.expectEqual(0, in.bufferedLen());
    try t.expectEqualStrings("123456789", out.buffered());
    @memset(&bytes, 0);
    try t.expectError(error.EndOfStream, flate.inflatezlibblock(t.allocator, &bytes, member[0 .. member.len - 1]));
    try t.expectEqual(@as([9]u8, @splat(0)), bytes);
    try t.expectEqual(9, try flate.inflatezlibblock(t.allocator, &bytes, member ++ "tail"));
    try t.expectEqualStrings("123456789", &bytes);
}

test "stored, fixed and dynamic members leave trailing bytes unread" {
    const t = std.testing;
    var data: [48000]u8 = undefined;
    for (&data, 0..) |*b, i| b.* = @truncate(i * 13 + i / 313);
    var packed_bytes: [60000]u8 = undefined;
    var dst: [48000]u8 = undefined;
    for ([_]usize{ 7, 256, data.len }, 0..) |len, i| {
        const n = try flate.deflateblock(t.allocator, &packed_bytes, data[0..len], 6);
        try t.expectEqual(([_]u8{ 1, 0, 2 })[i], (packed_bytes[0] >> 1) & 3);
        @memcpy(packed_bytes[n..][0..4], "tail");
        var in = Reader.fixed(packed_bytes[0 .. n + 4]);
        var out = Writer.fixed(&dst);
        const stats = try flate.inflate(t.allocator, &in, &out);
        try t.expectEqual(len, stats.size);
        try t.expectEqualSlices(u8, data[0..len], out.buffered());
        try t.expectEqualStrings("tail", in.buffered());
    }
}
