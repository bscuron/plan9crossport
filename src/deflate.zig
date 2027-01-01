// Plan 9 libflate block parser and bitstream writer.
const std = @import("std");
const model = @import("flatecost.zig");
const Writer = std.Io.Writer;
const Encoder = @This();
const history = 32768;
const quantum = 7 * 8192;
const lookahead = 258;
// Length two represents no match. A length-one token stores its
// literal byte in distance, leaving lengths 3..258 for matches.
const Match = struct { len: u16 = 2, distance: u16 = 0 };

// Retain the preceding window, one input block and unconsumed lookahead.
data: [history + quantum + lookahead]u8 = undefined,
heads: [8192]u16 = @splat(0),
links: [history]u16 = @splat(0),
now: u16 = history + 1,
pending: Match = .{},
checks: usize,
tokens: [quantum + lookahead]Match = undefined,
count: usize = 0,
lit: [286]u32 = @splat(0),
dist: [30]u32 = @splat(0),
extra: u32 = 0,
bits: Bits,
debug: usize,

const Bits = struct {
    out: *Writer,
    value: u32 = 0,
    used: u5 = 0,

    fn put(b: *Bits, value: usize, n: u5) !void {
        b.value |= @as(u32, @intCast(value)) << b.used;
        b.used += n;
        while (b.used >= 8) {
            try b.out.writeByte(@truncate(b.value));
            b.value >>= 8;
            b.used -= 8;
        }
    }

    fn flushBits(b: *Bits) !void {
        if (b.used != 0) try b.put(0, 8 - b.used);
    }
};

const Code = struct {
    value: u16,
    n: u5,
    fn write(c: Code, b: *Bits) !void {
        try b.put(c.value, c.n);
    }
};

fn codes(widths: []const u8, dst: []Code) void {
    var next: u16 = 0;
    for (1..16) |n| {
        next <<= 1;
        for (widths, 0..) |w, i| {
            if (w != n) continue;
            dst[i] = .{ .n = @intCast(w), .value = @bitReverse(next) >> @intCast(16 - w) };
            next += 1;
        }
    }
}

const lengths = [_]u16{ 3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258 };

fn lengthCode(n: u16) usize {
    var i: usize = 0;
    while (i + 1 < lengths.len and n >= lengths[i + 1]) i += 1;
    return i;
}
fn distanceCode(distance: u16) usize {
    const d = distance - 1;
    if (d < 4) return d;
    const log = std.math.log2_int(u16, d);
    return 2 * @as(usize, log) + ((d >> (log - 1)) & 1);
}
fn lengthBits(i: usize) u5 {
    return if (i == 28) 0 else @intCast((i / 4) -| 1);
}
fn distanceBits(i: usize) u5 {
    return @intCast((i / 2) -| 1);
}
fn hash(s: *const [3]u8) usize {
    const word: u32 = std.mem.readInt(u24, s, .big);
    return (word *% 0x6b43a9b5) >> 19;
}
// Chain links are 16-bit positions. Older entries stop being valid
// once the modular distance stops increasing or exceeds the window.
fn match(e: *Encoder, p: usize, end: usize) Match {
    var best = e.pending;
    const max = @min(end - p, lookahead);
    if (best.len >= max) return best;
    var then = e.heads[hash(e.data[p..][0..3])];
    var last: u16 = 0;
    const limit = if (best.len >= 8) e.checks / 4 else e.checks;
    for (0..limit) |_| {
        const off = e.now -% then;
        if (off <= last or off > history) break;
        var n: u16 = 0;
        while (n < max and e.data[p + n] == e.data[p - off + n]) n += 1;
        if (n > best.len) {
            best = .{ .len = n, .distance = off };
            if (n == max or n > e.checks) break;
        }
        last = off;
        then = e.links[then % history];
    }
    if (best.len == 3 and best.distance > 4096) return .{};
    return best;
}
fn emit(e: *Encoder, token: Match) void {
    e.tokens[e.count] = token;
    e.count += 1;
    if (token.len == 1) {
        e.lit[token.distance] += 1;
    } else {
        const l = lengthCode(token.len);
        const d = distanceCode(token.distance);
        e.lit[257 + l] += 1;
        e.dist[d] += 1;
        e.extra += lengthBits(l) + distanceBits(d);
    }
}
// Short matches may be deferred for one position. When the next
// candidate needs more input, carry the pending match into the next
// block and exclude its first byte from this block's consumed count.
fn parse(e: *Encoder, end: usize, final: bool) usize {
    e.count = 0;
    @memset(&e.lit, 0);
    @memset(&e.dist, 0);
    e.extra = 0;
    e.lit[256] = 1;
    var p: usize = history + @as(usize, @intFromBool(e.pending.len > 2));
    while (p < end and (final or p + lookahead <= end)) {
        const best = e.match(p, end);
        var n: usize = 1;
        if (e.pending.len > 2 and best.len <= e.pending.len) {
            e.emit(e.pending);
            n = e.pending.len - 1;
            e.pending = .{};
        } else if (best.len == 2) {
            e.emit(.{ .len = 1, .distance = e.data[p] });
        } else {
            if (e.pending.len > 2) e.emit(.{ .len = 1, .distance = e.data[p - 1] });
            if (best.len < e.checks / 4) {
                e.pending = best;
            } else {
                e.emit(best);
                n = best.len;
                e.pending = .{};
            }
        }
        for (0..n) |_| {
            if (p + 3 <= end) {
                const h = hash(e.data[p..][0..3]);
                e.links[e.now % history] = e.heads[h];
                e.heads[h] = e.now;
            }
            p += 1;
            e.now +%= 1;
        }
    }
    return p - history - @as(usize, @intFromBool(e.pending.len > 2));
}

fn dynamic(e: *Encoder, lit: *const [286]u32, dist: *const [30]u32, lc: *[288]Code, dc: *[32]Code) !void {
    const l = model.lengths(286, lit, 15);
    const d = model.lengths(30, dist, 15);
    const nl = @max(257, std.mem.trimEnd(u8, &l, "\x00").len);
    const nd = @max(1, std.mem.trimEnd(u8, &d, "\x00").len);
    var widths: [316]u8 = undefined;
    @memcpy(widths[0..nl], l[0..nl]);
    @memcpy(widths[nl..][0..nd], d[0..nd]);
    const h = model.header(widths[0 .. nl + nd]);
    try e.bits.put(nl - 257, 5);
    try e.bits.put(nd - 1, 5);
    try e.bits.put(h.nc - 4, 4);
    for (model.order[0..h.nc]) |i| try e.bits.put(h.bits[i], 3);
    var table: [19]Code = undefined;
    codes(&h.bits, &table);
    for (h.symbols[0..h.n], 0..) |sym, i| {
        try table[sym].write(&e.bits);
        try e.bits.put(h.aux[i], switch (sym) {
            16 => 2,
            17 => 3,
            18 => 7,
            else => 0,
        });
    }
    codes(&l, lc);
    codes(&d, dc);
}

fn block(e: *Encoder, n: usize, final: bool) !void {
    const data = e.data[history..][0..n];
    var raw: [286]u32 = @splat(0);
    for (data) |b| raw[b] += 1;
    raw[256] = 1;
    const empty: [30]u32 = @splat(0);
    const dyn = model.estimate(&e.lit, &e.dist, e.extra);
    const huff = model.estimate(&raw, &empty, 0);
    var fixed: [288]u8 = undefined;
    var cost: u64 = e.extra;
    for (&fixed, 0..) |*width, i| {
        width.* = if (i < 144) 8 else if (i < 256) 9 else if (i < 280) 7 else 8;
        if (i < 286) cost += width.* * e.lit[i];
    }
    var matches: usize = 0;
    for (e.dist) |count| matches += count;
    cost += 5 * matches;
    try e.bits.put(@intFromBool(final), 1);
    const stored = (n + 4) * 8 < @min(dyn, huff, cost);
    const literals = huff <= dyn and huff < cost;
    @import("flatetrace.zig").report(e.debug, e.tokens[0..e.count], data, .{
        .matches = matches,
        .extra = e.extra,
        .fixed = cost,
        .dynamic = dyn,
        .huffman = huff,
        .stored = stored,
        .literal_only = literals,
        .final = final,
    });
    if (stored) {
        try e.bits.put(0, 2);
        try e.bits.flushBits();
        try e.bits.out.writeInt(u16, @intCast(n), .little);
        try e.bits.out.writeInt(u16, ~@as(u16, @intCast(n)), .little);
        try e.bits.out.writeAll(data);
        return;
    }
    var lc: [288]Code = undefined;
    var dc: [32]Code = undefined;
    if (@min(dyn, huff) < cost) {
        try e.bits.put(2, 2);
        if (literals) try e.dynamic(&raw, &empty, &lc, &dc) else try e.dynamic(&e.lit, &e.dist, &lc, &dc);
    } else {
        try e.bits.put(1, 2);
        codes(&fixed, &lc);
        codes(&@as([32]u8, @splat(5)), &dc);
    }
    if (literals) {
        for (data) |b| try lc[b].write(&e.bits);
    } else for (e.tokens[0..e.count]) |token| {
        if (token.len == 1) {
            try lc[token.distance].write(&e.bits);
            continue;
        }
        const l = lengthCode(token.len);
        const d = distanceCode(token.distance);
        try lc[257 + l].write(&e.bits);
        try e.bits.put(token.len - lengths[l], lengthBits(l));
        try dc[d].write(&e.bits);
        const db = distanceBits(d);
        try e.bits.put((token.distance - 1) & ((@as(usize, 1) << db) - 1), db);
    }
    try lc[256].write(&e.bits);
}
pub fn run(e: *Encoder, in: *std.Io.Reader, out: *Writer, level: usize, debug: usize) !@import("flate.zig").Stats {
    const limit = @as(usize, 1) << @intCast(level);
    e.* = .{ .debug = debug, .checks = limit - limit / 4, .bits = .{ .out = out } };
    var crc: std.hash.Crc32 = .init();
    var size: u64 = 0;
    var left: usize = 0;
    while (true) {
        // libflate fills seven 8 KiB input quanta before ending a block.
        // The last match determines how much lookahead remains buffered.
        const buf = e.data[history + left ..][0..quantum];
        const got = try in.readSliceShort(buf);
        crc.update(buf[0..got]);
        size += got;
        const final = got < quantum;
        const n = e.parse(history + left + got, final);
        try e.block(n, final);
        if (final) break;
        left = left + got - n;
        @memmove(e.data[0 .. history + left], e.data[n..][0 .. history + left]);
    }
    try e.bits.flushBits();
    return .{ .size = size, .crc = crc.final() };
}
