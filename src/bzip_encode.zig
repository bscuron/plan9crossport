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
    return sorted;
}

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
