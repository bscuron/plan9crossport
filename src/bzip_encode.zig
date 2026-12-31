// bzip2 block encoder. Cyclic suffixes are sorted by doubling prefix
// lengths. A block uses one frequency model duplicated for both groups.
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

fn least(weights: []const u32) usize {
    var result: usize = 0;
    for (weights, 0..) |w, i| if (w < weights[result]) {
        result = i;
    };
    return result;
}

fn lengthsFor(symbols: []const u16, lengths: []u8) void {
    var freq: [258]u32 = @splat(1);
    for (symbols) |sym| freq[sym] += 1;
    var parent: [515]usize = undefined;
    var weights: [515]u32 = undefined;
    while (true) {
        @memcpy(weights[0..lengths.len], freq[0..lengths.len]);
        const root = 2 * lengths.len - 2;
        for (lengths.len..root + 1) |i| {
            const left = least(weights[0..i]);
            const cost = weights[left];
            weights[left] = std.math.maxInt(u32);
            const right = least(weights[0..i]);
            weights[i] = cost + weights[right];
            weights[right] = std.math.maxInt(u32);
            parent[left] = i;
            parent[right] = i;
        }
        var max: u8 = 0;
        for (lengths, 0..) |*len, i| {
            len.* = 0;
            var p = i;
            while (p != root) : (p = parent[p]) len.* += 1;
            max = @max(max, len.*);
        }
        if (max <= 20) return;
        for (&freq) |*w| w.* = 1 + w.* / 2;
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
    var lengths: [258]u8 = undefined;
    lengthsFor(symbols[0..len], lengths[0 .. n + 2]);
    const selectors = (len + 49) / 50;
    try b.put(3, 2);
    try b.put(15, selectors);
    for (0..selectors) |_| try b.put(1, 0);
    for (0..2) |_| {
        var width = lengths[0];
        try b.put(5, width);
        for (lengths[0 .. n + 2]) |w| {
            while (width < w) : (width += 1) try b.put(2, 2);
            while (width > w) : (width -= 1) try b.put(2, 3);
            try b.put(1, 0);
        }
    }
    var codes: [258]u32 = undefined;
    var code: u32 = 0;
    for (1..21) |width| {
        code <<= 1;
        for (lengths[0 .. n + 2], 0..) |w, i| if (w == width) {
            codes[i] = code;
            code += 1;
        };
    }
    for (symbols[0..len]) |sym| try b.put(@intCast(lengths[sym]), codes[sym]);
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
        while (size + 5 <= block.len) {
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
