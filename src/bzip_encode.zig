// bzip2 block encoder. Cyclic suffixes are sorted by doubling prefix
// lengths. Adaptive Huffman tables encode groups of 50 symbols.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Crc = std.hash.crc.@"CRC-32/BZIP2";

const Bits = struct {
    out: *Io.Writer,
    data: u64 = 0,
    len: u6 = 0,
    fn put(b: *Bits, n: u6, value: u64) !void {
        b.data = (b.data << n) | value;
        b.len += n;
        while (b.len >= 8) {
            b.len -= 8;
            try b.out.writeByte(@truncate(b.data >> b.len));
        }
    }
};

fn rotations(alloc: Allocator, block: []const u8) ![]u32 {
    const n = block.len;
    const sorted = try alloc.alloc(u32, n);
    errdefer alloc.free(sorted);
    var classes = try alloc.alloc(u32, n);
    var next = try alloc.alloc(u32, n);
    defer alloc.free(classes);
    defer alloc.free(next);
    const counts = try alloc.alloc(u32, @max(256, n));
    defer alloc.free(counts);
    @memset(counts[0..256], 0);
    for (block) |c| counts[c] += 1;
    var sum: u32 = 0;
    for (counts[0..256]) |*p| {
        const x = p.*;
        p.* = sum;
        sum += x;
    }
    for (block, 0..) |c, i| {
        sorted[counts[c]] = @intCast(i);
        counts[c] += 1;
    }
    var groups: u32 = 1;
    classes[sorted[0]] = 0;
    for (sorted[1..], 0..) |pos, i| {
        if (block[pos] != block[sorted[i]]) groups += 1;
        classes[pos] = groups - 1;
    }
    var width: usize = 1;
    while (groups < n and width < n) : (width *= 2) {
        @memset(counts[0..groups], 0);
        for (sorted, 0..) |pos, i| {
            const offset = (pos + n - width) % n;
            next[i] = @intCast(offset);
            counts[classes[offset]] += 1;
        }
        sum = 0;
        for (counts[0..groups]) |*p| {
            const x = p.*;
            p.* = sum;
            sum += x;
        }
        for (next) |offset| {
            const group = classes[offset];
            sorted[counts[group]] = offset;
            counts[group] += 1;
        }
        groups = 1;
        next[sorted[0]] = 0;
        for (sorted[1..], 0..) |pos, i| {
            const prev = sorted[i];
            if (classes[pos] != classes[prev] or classes[(pos + width) % n] != classes[(prev + width) % n]) groups += 1;
            next[pos] = groups - 1;
        }
        std.mem.swap([]u32, &classes, &next);
    }
    if (groups < n) {
        if (n >= 10000) {
            const starts = try alloc.alloc(u32, 65537);
            defer alloc.free(starts);
            var main = MainSort{ .block = block, .quadrant = classes, .budget = n * 9 };
            if (main.run(sorted, starts)) return sorted;
        }
        orderTies(block, sorted, classes, next, counts);
    }
    return sorted;
}

// Adapted for Zig from Julian Seward's libbzip2 1.0 fallback block sort
// (see LICENSE.bzip2). Only equal cyclic rotations need its particular
// tie ordering. They have identical preceding bytes, but their order sets
// the original-row index stored in the block header.
fn orderTies(block: []const u8, sorted: []u32, ranks: []u32, keys: []u32, work: []u32) void {
    // The first byte buckets in fallbackSort fill from right to left.
    @memset(work[0..256], 0);
    for (block) |c| work[c] += 1;
    for (1..256) |c| work[c] += work[c - 1];
    for (block, 0..) |c, i| {
        work[c] -= 1;
        sorted[work[c]] = @intCast(i);
        ranks[i] = c;
    }
    var width: usize = 1;
    while (width < block.len) : (width *= 2) {
        for (0..block.len) |i| keys[i] = ranks[(i + width) % block.len];
        var start: usize = 0;
        while (start < sorted.len) {
            var end = start + 1;
            while (end < sorted.len and ranks[sorted[end]] == ranks[sorted[start]]) end += 1;
            var seed: u32 = 0;
            sortBucket(sorted[start..end], keys, &seed);
            var rank: u32 = @intCast(start);
            for (start..end) |i| {
                if (i > start and keys[sorted[i - 1]] != keys[sorted[i]]) rank = @intCast(i);
                work[sorted[i]] = rank;
            }
            start = end;
        }
        @memcpy(ranks, work[0..block.len]);
    }
}

const RankKey = struct {
    ranks: []const u32,
    fn at(k: RankKey, pos: usize) u32 {
        return k.ranks[pos];
    }
};

fn partition(rows: []u32, keys: anytype, pivot: u32) struct { usize, usize } {
    var lo: usize = 0;
    var hi = rows.len;
    var front: usize = 0;
    var back = rows.len;
    // Collect rows equal to the pivot at either end.
    while (lo < hi) {
        while (lo < hi and keys.at(rows[lo]) <= pivot) : (lo += 1) {
            if (keys.at(rows[lo]) == pivot) {
                std.mem.swap(u32, &rows[lo], &rows[front]);
                front += 1;
            }
        }
        while (lo < hi and keys.at(rows[hi - 1]) >= pivot) : (hi -= 1) {
            if (keys.at(rows[hi - 1]) == pivot) {
                back -= 1;
                std.mem.swap(u32, &rows[hi - 1], &rows[back]);
            }
        }
        if (lo < hi) {
            hi -= 1;
            std.mem.swap(u32, &rows[lo], &rows[hi]);
            lo += 1;
        }
    }
    const left = lo - front;
    const right = back - hi;
    const a = @min(front, left);
    const b = @min(rows.len - back, right);
    for (0..a) |i| std.mem.swap(u32, &rows[i], &rows[lo - a + i]);
    for (0..b) |i| std.mem.swap(u32, &rows[lo + i], &rows[rows.len - b + i]);
    return .{ left, right };
}

fn sortBucket(bucket: []u32, keys: []const u32, seed: *u32) void {
    var rows = bucket;
    while (rows.len > 10) {
        // Reproduce the pivot sequence and process the smaller side first.
        seed.* = (seed.* * 7621 + 1) % 32768;
        const pivot = keys[
            rows[
                switch (seed.* % 3) {
                    0 => 0,
                    1 => (rows.len - 1) / 2,
                    else => rows.len - 1,
                }
            ]
        ];
        const left, const right = partition(rows, RankKey{ .ranks = keys }, pivot);
        if (left <= right) {
            sortBucket(rows[0..left], keys, seed);
            rows = rows[rows.len - right ..];
        } else {
            sortBucket(rows[rows.len - right ..], keys, seed);
            rows = rows[0..left];
        }
    }

    // Small partitions use backwards insertion with gaps of four and one.
    for ([_]usize{ 4, 1 }) |gap| {
        var i = rows.len -| gap;
        while (i > 0) {
            i -= 1;
            const row = rows[i];
            var j = i;
            while (j + gap < rows.len and keys[row] > keys[rows[j + gap]]) : (j += gap) rows[j] = rows[j + gap];
            rows[j] = row;
        }
    }
}

// libbzip2 1.0 mainSort, adapted for Zig. Large periodic blocks may be
// resolved by the main sort before its comparison budget runs out. This
// decides which of several identical rows is recorded as the original.
const MainSort = struct {
    block: []const u8,
    quadrant: []u32,
    budget: usize,

    fn pair(s: MainSort, i: usize) usize {
        return (@as(usize, s.block[i]) << 8) | s.block[(i + 1) % s.block.len];
    }

    fn greater(s: *MainSort, a: usize, b: usize) error{Budget}!bool {
        const n = s.block.len;
        var i = a % n;
        var j = b % n;
        // mainGtU first tests twelve bytes, then spends a unit of work
        // after each group of eight equal byte and quadrant pairs.
        for (0..12) |_| {
            if (s.block[i] != s.block[j]) return s.block[i] > s.block[j];
            i = (i + 1) % n;
            j = (j + 1) % n;
        }
        for (0..n / 8 + 2) |_| {
            for (0..8) |_| {
                if (s.block[i] != s.block[j]) return s.block[i] > s.block[j];
                if (s.quadrant[i] != s.quadrant[j]) return s.quadrant[i] > s.quadrant[j];
                i = (i + 1) % n;
                j = (j + 1) % n;
            }
            if (s.budget == 0) return error.Budget;
            s.budget -= 1;
        }
        return false;
    }

    const Key = struct {
        block: []const u8,
        depth: usize,
        fn at(k: Key, pos: usize) u32 {
            return k.block[(pos + k.depth) % k.block.len];
        }
    };

    fn sort(s: *MainSort, bucket: []u32, depth: usize) error{Budget}!void {
        var rows = bucket;
        const key = Key{ .block = s.block, .depth = depth };
        while (rows.len > 20 and depth <= 14) {
            const a = key.at(rows[0]);
            const b = key.at(rows[rows.len - 1]);
            const c = key.at(rows[(rows.len - 1) / 2]);
            const pivot = std.math.clamp(c, @min(a, b), @max(a, b));
            const left, const right = partition(rows, key, pivot);
            try s.sort(rows[left .. rows.len - right], depth + 1);
            if (left <= right) {
                try s.sort(rows[0..left], depth);
                rows = rows[rows.len - right ..];
            } else {
                try s.sort(rows[rows.len - right ..], depth);
                rows = rows[0..left];
            }
        }
        if (rows.len < 2) return;
        var step: usize = 1;
        while (step < rows.len) step = step * 3 + 1;
        step /= 3;
        while (step != 0) : (step /= 3) {
            for (step..rows.len) |i| {
                const row = rows[i];
                var j = i;
                while (j >= step and try s.greater(rows[j - step] + depth, row + depth)) : (j -= step) rows[j] = rows[j - step];
                rows[j] = row;
            }
        }
    }

    fn run(s: *MainSort, rows: []u32, starts: []u32) bool {
        @memset(s.quadrant, 0);
        @memset(starts, 0);
        // Initial two-byte buckets contain positions in ascending order.
        for (0..rows.len) |i| starts[s.pair(i)] += 1;
        for (1..starts.len) |i| starts[i] += starts[i - 1];
        var i = rows.len;
        while (i != 0) {
            i -= 1;
            const index = s.pair(i);
            starts[index] -= 1;
            rows[starts[index]] = @intCast(i);
        }
        var order: [256]usize = undefined;
        var sizes: [256]u32 = undefined;
        for (0..256) |byte| {
            order[byte] = byte;
            sizes[byte] = starts[(byte + 1) * 256] - starts[byte * 256];
        }
        // The Shell-sort gaps also determine the order of tied buckets.
        for ([_]usize{ 121, 40, 13, 4, 1 }) |gap| {
            for (gap..256) |pos| {
                const byte = order[pos];
                var j = pos;
                while (j >= gap and sizes[order[j - gap]] > sizes[byte]) : (j -= gap) order[j] = order[j - gap];
                order[j] = byte;
            }
        }
        var done: [256]bool = @splat(false);
        for (order) |byte| {
            if (sizes[byte] == 0) continue;
            const start = starts[byte * 256];
            const end = starts[(byte + 1) * 256];
            var lo: [256]usize = undefined;
            var hi: [256]usize = undefined;
            for (0..256) |other| {
                const idx = byte * 256 + other;
                if (other != byte and !done[other]) s.sort(rows[starts[idx]..starts[idx + 1]], 2) catch return false;
                lo[other] = starts[other * 256 + byte];
                hi[other] = starts[other * 256 + byte + 1];
            }

            // Shift the sorted rotations backwards by one byte. Scanning
            // inward from both ends also populates the [byte,byte] bucket.
            var front: usize = start;
            while (front < lo[byte]) : (front += 1) {
                const prev = if (rows[front] == 0) rows.len - 1 else rows[front] - 1;
                const c = s.block[prev];
                if (!done[c]) {
                    rows[lo[c]] = @intCast(prev);
                    lo[c] += 1;
                }
            }
            var back: usize = end;
            while (back > hi[byte]) {
                back -= 1;
                const prev = if (rows[back] == 0) rows.len - 1 else rows[back] - 1;
                const c = s.block[prev];
                if (!done[c]) {
                    hi[c] -= 1;
                    rows[hi[c]] = @intCast(prev);
                }
            }
            done[byte] = true;
            var shift: u5 = 0;
            while (sizes[byte] >> shift > 65534) shift += 1;
            for (rows[start..end], 0..) |pos, index| s.quadrant[pos] = @as(u32, @intCast(index)) >> shift;
        }
        return true;
    }
};

fn zeroes(symbols: []u16, len: *usize, count: usize) void {
    var n = count + 1;
    while (n > 1) : (n >>= 1) {
        symbols[len.*] = @intCast(n & 1);
        len.* += 1;
    }
}

// Match libbzip2's Huffman construction. At equal frequency, shallower
// subtrees have priority. Exact ties follow binary-heap insertion and
// removal order, which affects the selectors as well as the final codes.
const Weight = struct {
    frequency: u32,
    depth: u8 = 0,

    fn order(weights: []const Weight, a: usize, b: usize) std.math.Order {
        const x = weights[a];
        const y = weights[b];
        if (x.frequency != y.frequency) return std.math.order(x.frequency, y.frequency);
        return std.math.order(x.depth, y.depth);
    }
};

fn lengthsFor(counts: []const u32, lengths: []u8) void {
    var parent: [515]usize = undefined;
    var weights: [515]Weight = undefined;
    for (counts, 0..) |n, i| weights[i] = .{ .frequency = @max(n, 1) };
    const root = 2 * lengths.len - 2;
    while (true) {
        var storage: [258]usize = undefined;
        var queue: std.PriorityQueue(usize, []const Weight, Weight.order) = .{ .items = storage[0..0], .cap = storage.len, .context = &weights };
        for (0..lengths.len) |i| queue.push(Allocator.failing, i) catch unreachable;
        for (lengths.len..root + 1) |i| {
            const left = queue.pop().?;
            const right = queue.pop().?;
            weights[i] = .{
                .frequency = weights[left].frequency + weights[right].frequency,
                .depth = 1 + @max(weights[left].depth, weights[right].depth),
            };
            parent[left] = i;
            parent[right] = i;
            queue.push(Allocator.failing, i) catch unreachable;
        }
        var max: u8 = 0;
        for (lengths, 0..) |*len, i| {
            len.* = 0;
            var p = i;
            while (p != root) : (p = parent[p]) len.* += 1;
            max = @max(max, len.*);
        }
        if (max <= 20) return;
        // The reference leaves the end-of-block symbol unchanged.
        for (weights[0 .. lengths.len - 1]) |*w| w.frequency = 1 + w.frequency / 2;
    }
}

const Model = struct {
    lengths: [258]u8 = @splat(15),
    codes: [258]u32 = undefined,
    frequency: [258]u32 = @splat(0),

    fn emit(m: *Model, b: *Bits, alphabet: usize) !void {
        const lengths = m.lengths[0..alphabet];
        var width = lengths[0];
        try b.put(5, width);
        for (lengths) |w| {
            while (width < w) : (width += 1) try b.put(2, 2);
            while (width > w) : (width -= 1) try b.put(2, 3);
            try b.put(1, 0);
        }
        var code: u32 = 0;
        for (1..21) |bits| {
            code <<= 1;
            for (lengths, 0..) |w, i| if (w == bits) {
                m.codes[i] = code;
                code += 1;
            };
        }
    }
};

fn modelCount(n: usize) usize {
    return switch (n) {
        0...199 => 2,
        200...599 => 3,
        600...1199 => 4,
        1200...2399 => 5,
        else => 6,
    };
}

// Split the initial alphabet into ranges of roughly equal weight. Each
// refinement assigns a group of 50 symbols to its cheapest Huffman table,
// then rebuilds the tables from the symbols they have been assigned.
fn train(models: []Model, selectors: []u8, symbols: []const u16, alphabet: usize) void {
    var counts: [258]usize = @splat(0);
    for (symbols) |symbol| counts[symbol] += 1;
    var first: usize = 0;
    var remaining = symbols.len;
    for (0..models.len) |i| {
        const left = models.len - i;
        const target = remaining / left;
        var end = first;
        var weight: usize = 0;
        while (end < alphabet and weight < target) : (end += 1) weight += counts[end];
        if (end > first + 1 and left > 1 and i % 2 == 1) {
            end -= 1;
            weight -= counts[end];
        }
        @memset(models[left - 1].lengths[first..end], 0);
        remaining -= weight;
        first = end;
    }
    for (0..4) |_| {
        for (models) |*m| @memset(m.frequency[0..alphabet], 0);
        for (selectors, 0..) |*selector, i| {
            const chunk = symbols[i * 50 .. @min(symbols.len, i * 50 + 50)];
            var best: usize = 0;
            var cost: usize = std.math.maxInt(usize);
            for (models, 0..) |*m, j| {
                var total: usize = 0;
                for (chunk) |symbol| total += m.lengths[symbol];
                if (total < cost) {
                    cost = total;
                    best = j;
                }
            }
            selector.* = @intCast(best);
            for (chunk) |symbol| models[best].frequency[symbol] += 1;
        }
        for (models) |*m| lengthsFor(m.frequency[0..alphabet], m.lengths[0..alphabet]);
    }
}

fn encodeSymbols(alloc: Allocator, b: *Bits, symbols: []const u16, alphabet: usize) !void {
    var storage: [6]Model = @splat(.{});
    const models = storage[0..modelCount(symbols.len)];
    const selectors = try alloc.alloc(u8, (symbols.len + 49) / 50);
    defer alloc.free(selectors);
    train(models, selectors, symbols, alphabet);
    try b.put(3, models.len);
    try b.put(15, selectors.len);
    var order = [_]u8{ 0, 1, 2, 3, 4, 5 };
    for (selectors) |sel| {
        const index = std.mem.findScalar(u8, &order, sel).?;
        for (0..index) |_| try b.put(1, 1);
        try b.put(1, 0);
        @memmove(order[1 .. index + 1], order[0..index]);
        order[0] = sel;
    }
    for (models) |*m| try m.emit(b, alphabet);
    for (symbols, 0..) |sym, i| {
        const m = &models[selectors[i / 50]];
        try b.put(@intCast(m.lengths[sym]), m.codes[sym]);
    }
}

fn writeBlock(alloc: Allocator, b: *Bits, block: []const u8, crc: u32) !void {
    try b.put(48, 0x314159265359);
    try b.put(32, crc);
    try b.put(1, 0);
    const sorted = try rotations(alloc, block);
    defer alloc.free(sorted);
    try b.put(24, std.mem.findScalar(u32, sorted, 0).?);
    var map: [16]u16 = @splat(0);
    for (block) |c| map[c / 16] |= @as(u16, 0x8000) >> @intCast(c % 16);
    for (map) |mask| try b.put(1, @intFromBool(mask != 0));
    var alphabet: [256]u8 = undefined;
    var n: usize = 0;
    for (map, 0..) |mask, i| {
        if (mask == 0) continue;
        try b.put(16, mask);
        for (0..16) |j| if (mask & (@as(u16, 0x8000) >> @intCast(j)) != 0) {
            alphabet[n] = @intCast(i * 16 + j);
            n += 1;
        };
    }
    const symbols = try alloc.alloc(u16, block.len + 1);
    defer alloc.free(symbols);
    var len: usize = 0;
    var pending: usize = 0;
    for (sorted) |pos| {
        const c = block[if (pos == 0) block.len - 1 else pos - 1];
        if (c == alphabet[0]) {
            pending += 1;
            continue;
        }
        zeroes(symbols, &len, pending);
        pending = 0;
        const index = std.mem.findScalar(u8, alphabet[0..n], c).?;
        symbols[len] = @intCast(index + 1);
        len += 1;
        @memmove(alphabet[1 .. index + 1], alphabet[0..index]);
        alphabet[0] = c;
    }
    zeroes(symbols, &len, pending);
    symbols[len] = @intCast(n + 1);
    len += 1;
    try encodeSymbols(alloc, b, symbols[0..len], n + 2);
}

pub fn encode(alloc: Allocator, in: *Io.Reader, out: *Io.Writer, level: u8) !void {
    try out.writeAll("BZh");
    try out.writeByte('0' + level);
    var b: Bits = .{ .out = out };
    const block = try alloc.alloc(u8, @as(usize, level) * 100000);
    defer alloc.free(block);
    var combined: u32 = 0;
    while (true) {
        var size: usize = 0;
        var check: Crc = .init();
        // bzcompress.c reserves nineteen bytes before starting another run.
        while (size < block.len - 19) {
            const c = in.takeByte() catch |err| if (err == error.EndOfStream) break else return err;
            var count: usize = 1;
            while (count < 255) {
                const peek = in.peekByte() catch |err| if (err == error.EndOfStream) break else return err;
                if (peek != c) break;
                in.toss(1);
                count += 1;
            }
            var repeat: [255]u8 = undefined;
            @memset(repeat[0..count], c);
            check.update(repeat[0..count]);
            const n = @min(count, 4);
            @memset(block[size .. size + n], c);
            size += n;
            if (count >= 4) {
                block[size] = @intCast(count - 4);
                size += 1;
            }
        }
        if (size == 0) break;
        const crc = check.final();
        try writeBlock(alloc, &b, block[0..size], crc);
        combined = std.math.rotl(u32, combined, 1) ^ crc;
    }
    try b.put(48, 0x177245385090);
    try b.put(32, combined);
    if (b.len != 0) try b.put(8 - b.len, 0);
}

test "bzip2 chooses different tables as symbol distributions change" {
    var symbols: [400]u16 = undefined;
    for (&symbols, 0..) |*symbol, i| symbol.* = @intCast((i / 50) % 2);
    var selectors: [8]u8 = undefined;
    var models: [3]Model = @splat(.{});
    train(&models, &selectors, &symbols, 3);
    try std.testing.expect(selectors[0] != selectors[1]);
    for (selectors, 0..) |value, i| try std.testing.expectEqual(selectors[i % 2], value);
}

test "bzip2 reproduces plan9port Huffman ties on an empty tar record" {
    const data: [10240]u8 = @splat(0);
    var input = Io.Reader.fixed(&data);
    var buf: [128]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    try encode(std.testing.allocator, &input, &out, 6);
    var expected: [46]u8 = undefined;
    _ = try std.fmt.hexToBytes(&expected, "425a6836314159265359597bb8e40000145000c00004000008200030cc0529a61362278bb9229c28482cbddc7200");
    try std.testing.expectEqualSlices(u8, &expected, out.buffered());
}

test "bzip2 level one reserves nineteen bytes at the block boundary" {
    const t = std.testing;
    const data = try t.allocator.alloc(u8, 100000);
    defer t.allocator.free(data);
    var seed: u32 = 1;
    for (data) |*c| {
        seed = seed *% 1664525 +% 1013904223;
        c.* = @truncate(seed >> 24);
    }
    var input = Io.Reader.fixed(data);
    var out: Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    try encode(t.allocator, &input, &out.writer, 1);
    // Length and CRC of the complete bzip2 -1 output from plan9port.
    try t.expectEqual(100865, out.written().len);
    try t.expectEqual(0x69ce2d67, std.hash.Crc32.hash(out.written()));
}

test "bzip2 original row follows the fallback sort on equal cyclic rotations" {
    const t = std.testing;
    // Original-row indices from the pinned plan9port bzip2 block headers.
    for ([_]struct { []const u8, usize, u32 }{
        .{ "aba", 2, 3 },
        .{ "abc", 100, 99 },
        .{ "apples and oranges!\n", 10, 69 },
        .{ "aabbaacaba", 23, 29 },
        .{ "xyzxxxyzyz", 121, 263 },
        .{ "ab", 12345, 12344 },
    }) |case| {
        const data = try t.allocator.alloc(u8, case[0].len * case[1]);
        defer t.allocator.free(data);
        for (0..case[1]) |i| @memcpy(data[i * case[0].len ..][0..case[0].len], case[0]);
        const sorted = try rotations(t.allocator, data);
        defer t.allocator.free(sorted);
        try t.expectEqual(case[2], std.mem.findScalar(u32, sorted, 0).?);
    }
}

test "bzip2 original row changes at the main sort threshold" {
    const t = std.testing;
    // Repeating a long sequence twice keeps ties but allows the main
    // sort to finish within budget. Row indices from plan9port bzip2.
    var data: [10000]u8 = undefined;
    for ([_]usize{ 4999, 5000 }, [_]usize{ 2389, 2388 }) |len, expected| {
        var seed: u32 = 1;
        for (data[0..len]) |*c| {
            seed = seed *% 1664525 +% 1013904223;
            c.* = @truncate(seed >> 24);
        }
        @memcpy(data[len .. 2 * len], data[0..len]);
        const sorted = try rotations(t.allocator, data[0 .. 2 * len]);
        defer t.allocator.free(sorted);
        try t.expectEqual(expected, std.mem.findScalar(u32, sorted, 0).?);
    }
}
