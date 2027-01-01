// libflate counts the original parse before choosing a block encoding.
const std = @import("std");
const model = @import("flatecost.zig");

// The reference counters accumulate across blocks and calls, including
// calls made without debugging. Keep simultaneous encoders race-free.
var nlits = std.atomic.Value(usize).init(0);
var nmatches = std.atomic.Value(usize).init(0);

const Block = struct {
    matches: usize,
    extra: u32,
    fixed: u64,
    dynamic: u64,
    huffman: u64,
    stored: bool,
    literal_only: bool,
    final: bool,
};

fn literal(b: u8) void {
    // Plan 9 fmt omits a lone non-ASCII byte in the %c field.
    if (b < 128) {
        std.debug.print("\tlit {x:0>2} {c}\n", .{ b, b });
    } else {
        std.debug.print("\tlit {x:0>2} \n", .{b});
    }
}

pub fn report(debug: usize, tokens: anytype, data: []const u8, block: Block) void {
    const literals = tokens.len - block.matches;
    const lit_total = nlits.fetchAdd(literals, .monotonic) +% literals;
    const match_total = nmatches.fetchAdd(block.matches, .monotonic) +% block.matches;
    if (debug == 0) return;
    var entries: usize = 0;
    var run: usize = 0;
    for (tokens) |t| {
        if (t.len == 1) {
            run += 1;
            if (run == 7) {
                entries += 1;
                run = 0;
            }
        } else {
            // Only a three-byte match without a preceding literal run
            // fits in one parse word.
            entries += if (run == 0 and t.len == 3) @as(usize, 1) else 2;
            run = 0;
        }
    }
    if (run != 0) entries += 1;
    std.debug.print("block: bytes={d} entries={d} extra bits={d}\n\tuncompressed={d} fixed={d} dynamic={d} huffman={d}\n\tnlit={d} matches={d} eof={d}\n", .{
        data.len,  entries,     block.extra,               (data.len + 4) * 8, block.fixed, block.dynamic, block.huffman,
        lit_total, match_total, @intFromBool(block.final),
    });
    if (debug < 3 or block.stored) return;
    if (block.literal_only) {
        for (data) |b| literal(b);
        return;
    }
    for (tokens) |t| {
        if (t.len == 1) {
            literal(@intCast(t.distance));
        } else {
            std.debug.print("\t<{d}, {d}>\n", .{ t.distance, t.len });
        }
    }
}

// Independently decode the bitstream to test block boundaries and matches.
const Error = error{ Incomplete, BadCode };

const Bits = struct {
    data: []const u8,
    pos: usize,

    fn get(r: *Bits, n: u5) Error!u32 {
        if (r.pos + n > r.data.len * 8) return error.Incomplete;
        var value: u32 = 0;
        for (0..n) |i| {
            const bit = (r.data[r.pos / 8] >> @intCast(r.pos % 8)) & 1;
            value |= @as(u32, bit) << @intCast(i);
            r.pos += 1;
        }
        return value;
    }
};

const Codes = struct {
    counts: [16]u16 = @splat(0),
    symbols: [288]u16 = undefined,

    fn init(lengths: []const u8) Codes {
        var t = Codes{};
        var i: usize = 0;
        for (1..16) |bits| {
            for (lengths, 0..) |n, sym| if (n == bits) {
                t.symbols[i] = @intCast(sym);
                t.counts[bits] += 1;
                i += 1;
            };
        }
        return t;
    }

    fn next(t: *const Codes, r: *Bits) Error!u16 {
        var code: u32 = 0;
        var first: u32 = 0;
        var start: usize = 0;
        for (t.counts[1..]) |n| {
            code = (code << 1) | try r.get(1);
            const index = code -% first;
            if (index < n) return t.symbols[start + index];
            first = (first + n) << 1;
            start += n;
        }
        return error.BadCode;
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
            return .{ .lit = .init(lengths[0..288]), .dist = .init(lengths[288..]) };
        }
        const nl = try r.get(5) + 257;
        const nd = try r.get(5) + 1;
        const nc = try r.get(4) + 4;
        const order = model.order;
        var lens: [19]u8 = @splat(0);
        for (order[0..nc]) |i| lens[i] = @intCast(try r.get(3));
        const table = Codes.init(&lens);
        var i: usize = 0;
        while (i < nl + nd) {
            const sym = try table.next(r);
            const n = switch (sym) {
                16 => try r.get(2) + 3,
                17 => try r.get(3) + 3,
                18 => try r.get(7) + 11,
                else => 1,
            };
            if (n > nl + nd - i or (sym == 16 and i == 0)) return error.BadCode;
            @memset(lengths[i..][0..n], if (sym < 16) @intCast(sym) else if (sym == 16) lengths[i - 1] else 0);
            i += n;
        }
        return .{ .lit = .init(lengths[0..nl]), .dist = .init(lengths[nl .. nl + nd]) };
    }
};

// Rebuild literal frequencies even when a match references a previous
// block. A wrapping 15-bit index covers the complete DEFLATE window.
const History = struct {
    bytes: [32768]u8 = @splat(0),
    pos: u15 = 0,

    fn add(h: *History, b: u8, frequencies: *[286]u32) void {
        h.bytes[h.pos] = b;
        h.pos +%= 1;
        frequencies[b] += 1;
    }
};

const Report = struct {
    final: bool,
    kind: u32,
    size: u64 = 0,
    matches: u32 = 0,
    raw: [286]u32 = @splat(0),

    fn addByte(s: *Report, byte: u8, history: ?*History) void {
        if (history) |h| h.add(byte, &s.raw);
        s.size += 1;
    }

    fn read(r: *Bits, history: ?*History) Error!Report {
        var s = Report{ .final = try r.get(1) != 0, .kind = try r.get(2) };
        s.raw[256] = 1; // End of block.n        if (s.kind == 3) return error.BadCode;
        if (s.kind == 0) {
            r.pos = std.mem.alignForward(usize, r.pos, 8);
            const n = try r.get(16);
            if (try r.get(16) != n ^ 0xffff) return error.BadCode;
            for (0..n) |_| s.addByte(@intCast(try r.get(8)), history);
            return s;
        }
        const tables = try Trees.read(r, s.kind == 2);
        const lengths = [_]u16{ 3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258 };
        while (true) {
            const code = try tables.lit.next(r);
            if (code == 256) return s;
            if (code < 256) {
                s.addByte(@intCast(code), history);
                continue;
            }
            if (code > 285) return error.BadCode;
            const i = code - 257;
            const lbits: u5 = if (i == 28) 0 else @intCast((i / 4) -| 1);
            const length = lengths[i] + try r.get(lbits);
            const d = try tables.dist.next(r);
            if (d > 29) return error.BadCode;
            const dbits: u5 = @intCast((d / 2) -| 1);
            const base: u32 = if (d < 4) d else @as(u32, 2 + d % 2) << dbits;
            const distance = 1 + base + try r.get(dbits);
            s.size += length;
            if (history) |h| {
                const back: u15 = @truncate(distance);
                for (0..length) |_| h.add(h.bytes[h.pos -% back], &s.raw);
            }
            s.matches += 1;
        }
    }
};

test "trace reads stored, fixed and dynamic DEFLATE blocks across bit boundaries" {
    const t = std.testing;
    const stored = "\x01\x03\x00\xfc\xffabc";
    var raw = Bits{ .data = stored, .pos = 0 };
    const s = try Report.read(&raw, null);
    try t.expectEqual(3, s.size);
    try t.expect(s.final);
    var data: [48000]u8 = undefined;
    for (&data, 0..) |*byte, i| byte.* = @intCast((i * 13 + i / 313) % 251);
    var compressed: [60000]u8 = undefined;
    for ([_]usize{ 7, data.len }) |len| {
        const n = try @import("flate.zig").deflateblock(t.allocator, &compressed, data[0..len], 6);
        var r = Bits{ .data = compressed[0..n], .pos = 0 };
        var bytes: u64 = 0;
        while (true) {
            const decoded = try Report.read(&r, null);
            bytes += decoded.size;
            if (decoded.final) break;
        }
        try t.expectEqual(len, bytes);
        try t.expectEqual(n, (r.pos + 7) / 8);
    }
}

test "literal-only model follows overlapping copies into a previous block" {
    // Raw zlib stream with a sync flush after the first eight bytes.
    const compressed = "JLJNIMK\xcf\x00\x00\x00\x00\xff\xffK$@\x03\x00";
    var r = Bits{ .data = compressed, .pos = 0 };
    var history: History = .{};
    const first = try Report.read(&r, &history);
    try std.testing.expectEqual(8, first.size);
    const flush = try Report.read(&r, &history);
    try std.testing.expectEqual(0, flush.size);
    const last = try Report.read(&r, &history);
    try std.testing.expect(last.final);
    try std.testing.expectEqual(32, last.size);
    try std.testing.expectEqual(1, last.matches);
    for ("abcdefgh") |c| try std.testing.expectEqual(4, last.raw[c]);
    try std.testing.expectEqual(1, last.raw[256]);
}
