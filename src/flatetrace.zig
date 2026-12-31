// Inspect raw DEFLATE blocks emitted by the standard library. This runs
// only with -D and never modifies the compressed bytes.
const std = @import("std");
const Trace = @This();
const model = @import("flatecost.zig");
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
    entries: u32 = 0,
    extra: u32 = 0,
    literals: u32 = 0,
    matches: u32 = 0,
    fixed_cost: u64 = 7, // End of block.
    run: u3 = 0,
    lit: [286]u32 = @splat(0),
    dist: [30]u32 = @splat(0),
    raw: [286]u32 = @splat(0),

    fn literal(s: *Report, byte: u8, show: bool, history: ?*History) void {
        if (show) std.debug.print("\tlit {x:0>2} {c}\n", .{ byte, byte });
        if (s.run == 0) s.entries += 1;
        s.run += 1;
        if (s.run == 7) s.run = 0;
        s.lit[byte] += 1;
        if (history) |h| h.add(byte, &s.raw);
        s.size += 1;
        s.literals += 1;
        s.fixed_cost += fixed(byte);
    }

    fn read(r: *Bits, show: bool, history: ?*History) Error!Report {
        var s = Report{ .final = try r.get(1) != 0, .kind = try r.get(2) };
        s.lit[256] = 1;
        s.raw[256] = 1;
        if (s.kind == 3) return error.BadCode;
        if (s.kind == 0) {
            r.pos = std.mem.alignForward(usize, r.pos, 8);
            const n = try r.get(16);
            if (try r.get(16) != n ^ 0xffff) return error.BadCode;
            for (0..n) |_| s.literal(@intCast(try r.get(8)), show, history);
            return s;
        }
        const tables = try Trees.read(r, s.kind == 2);
        const lengths = [_]u16{ 3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258 };
        while (true) {
            const code = try tables.lit.next(r);
            if (code == 256) return s;
            if (code < 256) {
                s.literal(@intCast(code), show, history);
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
            if (show) std.debug.print("\t<{d}, {d}>\n", .{ distance, length });
            s.size += length;
            // A three-byte match with no pending literal run uses one
            // parse word. Other matches can reuse the pending run word.
            s.entries += if (s.run == 0 and length != 3) @as(u32, 2) else 1;
            s.run = 0;
            s.lit[code] += 1;
            s.dist[d] += 1;
            if (history) |h| {
                const back: u15 = @truncate(distance);
                for (0..length) |_| h.add(h.bytes[h.pos -% back], &s.raw);
            }
            s.matches += 1;
            s.extra += lbits + dbits;
            s.fixed_cost += fixed(code) + 5 + lbits + dbits;
        }
    }
};

// The current encoder collects at most 32K tokens per block. Even with
// maximal Huffman widths and extra bits that fits in 256 KiB.
storage: [256 * 1024]u8 = undefined,
used: usize = 0,
skip: usize = 0,
detail: bool,
encoded: bool = false,
history: History = .{},
complete: bool = false,
failed: bool = false,

pub fn update(t: *Trace, data: []const u8) void {
    var bytes = data;
    while (bytes.len != 0 and !t.failed and !t.complete) {
        const n = @min(bytes.len, t.storage.len - t.used);
        @memcpy(t.storage[t.used..][0..n], bytes[0..n]);
        bytes = bytes[n..];
        t.used += n;
        if (t.used == t.storage.len) t.consume();
    }
}

fn consume(t: *Trace) void {
    var r = Bits{ .data = t.storage[0..t.used], .pos = t.skip };
    while (!t.complete and r.pos < r.data.len * 8) {
        var next = r;
        // A partial block will be retried after another input chunk.
        var history = t.history;
        const s = Report.read(&next, false, &history) catch |err| {
            if (err != error.Incomplete or (r.pos < 8 and t.used == t.storage.len)) t.failed = true;
            break;
        };
        t.history = history;
        const dynamic = model.estimate(&s.lit, &s.dist, s.extra);
        const literal_only = model.estimate(&s.raw, &@as([30]u32, @splat(0)), 0);
        std.debug.print("block: bytes={d} entries={d} extra bits={d}\n\tuncompressed={d} fixed={d} dynamic={d} huffman={d}\n\tnlit={d} matches={d} eof={d}\n", .{ s.size, s.entries, s.extra, (s.size + 4) * 8, s.fixed_cost, dynamic, literal_only, s.literals, s.matches, @intFromBool(s.final) });
        if (t.encoded) {
            const kind: []const u8 = switch (s.kind) {
                0 => "stored",
                1 => "fixed",
                else => "dynamic",
            };
            std.debug.print("\tencoded={d} type={s}\n", .{ next.pos - r.pos - 3, kind });
        }
        if (t.detail) _ = Report.read(&r, true, null) catch unreachable;
        r = next;
        t.complete = s.final;
    }
    const consumed = r.pos / 8;
    t.used -= consumed;
    t.skip = r.pos % 8;
    @memmove(t.storage[0..t.used], t.storage[consumed..][0..t.used]);
}

pub fn finish(t: *Trace) void {
    if (!t.failed) t.consume();
    if (t.failed or !t.complete) std.debug.print("deflate: incomplete block trace\n", .{});
}

test "trace reads stored, fixed and dynamic DEFLATE blocks across bit boundaries" {
    const t = std.testing;
    const stored = "\x01\x03\x00\xfc\xffabc";
    var raw = Bits{ .data = stored, .pos = 0 };
    const s = try Report.read(&raw, false, null);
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
            const report = try Report.read(&r, false, null);
            bytes += report.size;
            if (report.final) break;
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
    const first = try Report.read(&r, false, &history);
    try std.testing.expectEqual(8, first.size);
    const flush = try Report.read(&r, false, &history);
    try std.testing.expectEqual(0, flush.size);
    const last = try Report.read(&r, false, &history);
    try std.testing.expect(last.final);
    try std.testing.expectEqual(32, last.size);
    try std.testing.expectEqual(1, last.matches);
    for ("abcdefgh") |c| try std.testing.expectEqual(4, last.raw[c]);
    try std.testing.expectEqual(1, last.raw[256]);
}
