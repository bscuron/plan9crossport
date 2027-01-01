// Plan 9 length-limited Huffman trees, header runs and block costs.
const std = @import("std");

const Leaf = struct {
    weight: u32,
    symbol: usize,

    fn less(_: void, a: Leaf, b: Leaf) bool {
        if (a.weight != b.weight) return a.weight < b.weight;
        return a.symbol > b.symbol;
    }
};

// Length-limited package merge. At each level keep the leaf count of each
// prefix, enough to walk the selected packages back down without a tree.
// Plan 9 selects a leaf before an equal-weight package.
pub fn lengths(comptime n: usize, frequencies: *const [n]u32, comptime depth: usize) [n]u8 {
    var bits: [n]u8 = @splat(0);
    var leaves: [n]Leaf = undefined;
    var used: usize = 0;
    for (frequencies, 0..) |weight, symbol| {
        if (weight == 0) continue;
        leaves[used] = .{ .weight = weight, .symbol = symbol };
        used += 1;
    }
    if (used < 2) {
        if (used == 1) bits[leaves[0].symbol] = 1;
        return bits;
    }
    std.mem.sortUnstable(Leaf, leaves[0..used], {}, Leaf.less);
    var sums: [2][2 * n]u64 = undefined;
    var prefix: [depth][2 * n]u16 = undefined;
    for (leaves[0..used], 0..) |leaf, i| {
        sums[0][i] = leaf.weight;
        prefix[0][i + 1] = @intCast(i + 1);
    }
    const limit = used * 2 - 2;
    var size = used;
    for (1..depth) |level| {
        const prev = &sums[(level - 1) % 2];
        const next = &sums[level % 2];
        const pairs = size / 2;
        size = @min(limit, used + pairs);
        var leaf: usize = 0;
        var pair: usize = 0;
        for (0..size) |i| {
            const package = if (pair < pairs) prev[2 * pair] + prev[2 * pair + 1] else std.math.maxInt(u64);
            if (leaf < used and leaves[leaf].weight <= package) {
                next[i] = leaves[leaf].weight;
                leaf += 1;
            } else {
                next[i] = package;
                pair += 1;
            }
            prefix[level][i + 1] = @intCast(leaf);
        }
    }
    var k = limit;
    var level = depth;
    while (k != 0) {
        level -= 1;
        const leaf_count = prefix[level][k];
        for (leaves[0..leaf_count]) |leaf| bits[leaf.symbol] += 1;
        k = (k - leaf_count) * 2;
    }
    return bits;
}

fn cost(counts: []const u32, bits: []const u8) u64 {
    var sum: u64 = 0;
    for (counts, bits) |count, width| sum += @as(u64, count) * width;
    return sum;
}

pub const order = [_]u8{ 16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15 };

pub const Header = struct {
    symbols: [316]u8 = undefined,
    aux: [316]u8 = undefined,
    n: usize = 0,
    bits: [19]u8 = undefined,
    nc: usize = undefined,
    size: u64 = undefined,

    fn put(h: *Header, symbol: u8, value: usize) void {
        h.symbols[h.n] = symbol;
        h.aux[h.n] = @intCast(value);
        h.n += 1;
    }
};

pub fn header(widths: []const u8) Header {
    var h = Header{};
    var codes: [19]u32 = @splat(0);
    var extra: u32 = 0;
    var at: usize = 0;
    while (at < widths.len) {
        const width = widths[at];
        const start = at;
        while (at < widths.len and widths[at] == width) at += 1;
        var run = at - start;
        if (width == 0) {
            while (run >= 11) {
                h.put(18, @min(run, 138) - 11);
                run -= @min(run, 138);
                codes[18] += 1;
                extra += 7;
            }
            if (run >= 3) {
                h.put(17, run - 3);
                codes[17] += 1;
                extra += 3;
                run = 0;
            }
        }
        while (run != 0) {
            h.put(width, 0);
            codes[width] += 1;
            run -= 1;
            while (run >= 3) {
                h.put(16, @min(run, 6) - 3);
                run -= @min(run, 6);
                codes[16] += 1;
                // huffcodes in libflate budgets three bits here.
                extra += 3;
            }
        }
    }
    const bits = lengths(19, &codes, 7);
    var nc: usize = order.len;
    while (nc > 4 and bits[order[nc - 1]] == 0) nc -= 1;
    h.bits = bits;
    h.nc = nc;
    h.size = 14 + 3 * nc + extra + cost(&codes, &bits);
    return h;
}

pub fn estimate(lit: *const [286]u32, dist: *const [30]u32, extra: u32) u64 {
    const litbits = lengths(286, lit, 15);
    const distbits = lengths(30, dist, 15);
    var widths: [316]u8 = undefined;
    const nl = @max(257, std.mem.trimEnd(u8, &litbits, "\x00").len);
    const nd = @max(1, std.mem.trimEnd(u8, &distbits, "\x00").len);
    @memcpy(widths[0..nl], litbits[0..nl]);
    @memcpy(widths[nl..][0..nd], distbits[0..nd]);
    return header(widths[0 .. nl + nd]).size + cost(lit, &litbits) + cost(dist, &distbits) + extra;
}

test "libflate Huffman costs include trees, extra bits and end of block" {
    const t = std.testing;
    var lit: [286]u32 = @splat(0);
    var dist: [30]u32 = @splat(0);
    lit[256] = 1;
    try t.expectEqual(89, estimate(&lit, &dist, 0));
    lit['a'] = 1;
    try t.expectEqual(100, estimate(&lit, &dist, 0));
    lit['b'] = 1;
    lit['c'] = 1;
    try t.expectEqual(103, estimate(&lit, &dist, 0));
    for ("def") |c| lit[c] = 1;
    lit[267] = 1; // 15-byte match at distance six.
    dist[4] = 1;
    try t.expectEqual(147, estimate(&lit, &dist, 2));
}

test "package merge limits skewed code lengths and preserves a complete tree" {
    var counts: [20]u32 = @splat(1);
    for (2..counts.len) |i| counts[i] = counts[i - 2] + counts[i - 1];
    const bits = lengths(20, &counts, 7);
    var slots: usize = 0;
    for (bits) |width| {
        try std.testing.expect(width >= 1 and width <= 7);
        slots += @as(usize, 1) << @intCast(7 - width);
    }
    try std.testing.expectEqual(128, slots);
    try std.testing.expectEqual(7, bits[0]);
}
