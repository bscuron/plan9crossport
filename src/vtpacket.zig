// Segmented Venti packets. Duplication and splitting share read-only ranges.
// The allocator and any foreign memory must outlive references to their blocks.
const std = @import("std");
const Packet = @This();
const Allocator = std.mem.Allocator;
const Str = []const u8;

allocator: Allocator,
parts: std.ArrayList(Part) = .empty,
len: usize = 0,

pub const Foreign = struct {
    context: ?*anyopaque,
    release: *const fn (?*anyopaque) void,
};

const Block = struct {
    allocator: Allocator,
    refs: std.atomic.Value(usize) = .init(1),
    storage: union(enum) { owned: []u8, foreign: Foreign },

    fn release(block: *Block) void {
        if (block.refs.fetchSub(1, .acq_rel) != 1) return;
        const a = block.allocator;
        switch (block.storage) {
            .owned => |memory| a.free(memory),
            .foreign => |f| f.release(f.context),
        }
        a.destroy(block);
    }
};

const Part = struct { block: *Block, bytes: Str };

pub fn init(a: Allocator) Packet {
    return .{ .allocator = a };
}

pub fn deinit(p: *Packet) void {
    for (p.parts.items) |part| part.block.release();
    p.parts.deinit(p.allocator);
    p.* = undefined;
}

/// The caller must keep bytes alive until all packet references are released.
pub fn borrow(a: Allocator, bytes: Str) !Packet {
    return foreign(a, bytes, .{ .context = null, .release = struct {
        fn release(_: ?*anyopaque) void {}
    }.release });
}

/// The release callback transfers to the packet on success. It runs once
/// when the last range referencing the foreign bytes is discarded.
pub fn foreign(a: Allocator, bytes: Str, f: Foreign) !Packet {
    var p = init(a);
    if (bytes.len == 0) {
        f.release(f.context);
        return p;
    }
    const b = try a.create(Block);
    errdefer a.destroy(b);
    b.* = .{ .allocator = a, .storage = .{ .foreign = f } };
    try p.parts.append(a, .{ .block = b, .bytes = bytes });
    p.len = bytes.len;
    return p;
}

pub fn allocated(p: *const Packet) usize {
    var n: usize = 0;
    for (p.parts.items) |part| if (part.block.storage == .owned) {
        n += part.block.storage.owned.len;
    };
    return n;
}

fn reserve(p: *Packet, n: usize, front: bool) ![]u8 {
    if (n == 0) return &.{};
    const size = try std.math.add(usize, p.len, n);
    const b = try p.allocator.create(Block);
    errdefer p.allocator.destroy(b);
    const bytes = try p.allocator.alloc(u8, n);
    errdefer p.allocator.free(bytes);
    b.* = .{ .allocator = p.allocator, .storage = .{ .owned = bytes } };
    try p.parts.insert(p.allocator, if (front) 0 else p.parts.items.len, .{ .block = b, .bytes = bytes });
    p.len = size;
    return bytes;
}

/// Fill the returned range before sharing or modifying the packet.
pub fn header(p: *Packet, n: usize) ![]u8 {
    return p.reserve(n, true);
}

pub fn trailer(p: *Packet, n: usize) ![]u8 {
    return p.reserve(n, false);
}

pub fn append(p: *Packet, data: Str) !void {
    @memcpy(try p.trailer(data.len), data);
}

pub fn prefix(p: *Packet, data: Str) !void {
    @memcpy(try p.header(data.len), data);
}

/// Move all ranges from other, leaving a valid empty packet.
pub fn concat(p: *Packet, other: *Packet) !void {
    if (p == other) return error.SelfConcat;
    const size = try std.math.add(usize, p.len, other.len);
    try p.parts.appendSlice(p.allocator, other.parts.items);
    other.parts.clearRetainingCapacity();
    other.len = 0;
    p.len = size;
}

fn range(p: *const Packet, offset: usize, n: usize) !void {
    if (offset > p.len or n > p.len - offset) return error.BadPacketSize;
}

pub fn dup(p: *const Packet, offset: usize, n: usize) !Packet {
    try p.range(offset, n);
    var result = init(p.allocator);
    errdefer result.deinit();
    var start: usize = 0;
    for (p.parts.items) |part| {
        if (start >= offset + n) break;
        const end = start + part.bytes.len;
        if (end > offset and n != 0) {
            const bytes = part.bytes[offset -| start .. @min(end, offset + n) - start];
            try result.parts.append(p.allocator, .{ .block = part.block, .bytes = bytes });
            _ = part.block.refs.fetchAdd(1, .monotonic);
        }
        start = end;
    }
    result.len = n;
    return result;
}

pub fn trim(p: *Packet, offset: usize, n: usize) !void {
    try p.range(offset, n);
    var start: usize = 0;
    var used: usize = 0;
    for (p.parts.items) |part| {
        const end = start + part.bytes.len;
        if (n != 0 and end > offset and start < offset + n) {
            p.parts.items[used] = .{ .block = part.block, .bytes = part.bytes[offset -| start .. @min(end, offset + n) - start] };
            used += 1;
        } else part.block.release();
        start = end;
    }
    p.parts.items.len = used;
    p.len = n;
}

pub fn split(p: *Packet, n: usize) !Packet {
    const head = try p.dup(0, n);
    p.trim(n, p.len - n) catch unreachable;
    return head;
}

/// Return direct views starting at offset, up to the number of supplied slots.
pub fn fragments(p: *const Packet, offset: usize, slots: []Str) ![]Str {
    try p.range(offset, 0);
    var skip = offset;
    var used: usize = 0;
    for (p.parts.items) |part| {
        if (used == slots.len) break;
        if (skip < part.bytes.len) {
            slots[used] = part.bytes[skip..];
            used += 1;
            skip = 0;
        } else skip -= part.bytes.len;
    }
    return slots[0..used];
}

/// Borrow contiguous bytes, copying only when a range spans fragments.
pub fn peek(p: *const Packet, offset: usize, scratch: []u8) !Str {
    try p.range(offset, scratch.len);
    var skip = offset;
    var copied: usize = 0;
    for (p.parts.items) |part| {
        if (copied == scratch.len) break;
        if (skip >= part.bytes.len) {
            skip -= part.bytes.len;
            continue;
        }
        const tail = part.bytes[skip..];
        if (copied == 0 and tail.len >= scratch.len) return tail[0..scratch.len];
        const n = @min(tail.len, scratch.len - copied);
        @memcpy(scratch[copied..][0..n], tail[0..n]);
        copied += n;
        skip = 0;
    }
    return scratch;
}

pub fn copy(p: *const Packet, offset: usize, dest: []u8) !void {
    const bytes = try p.peek(offset, dest);
    if (bytes.ptr != dest.ptr) @memcpy(dest, bytes);
}

pub fn consume(p: *Packet, dest: []u8) !void {
    try p.copy(0, dest);
    try p.trim(dest.len, p.len - dest.len);
}

pub fn compact(p: *Packet) !void {
    if (p.parts.items.len <= 1) return;
    var flat = init(p.allocator);
    errdefer flat.deinit();
    try p.copy(0, try flat.trailer(p.len));
    p.deinit();
    p.* = flat;
}

pub fn compare(p: *const Packet, other: *const Packet) std.math.Order {
    var a = p.parts.items;
    var b = other.parts.items;
    var i: usize = 0;
    var j: usize = 0;
    while (a.len != 0 and b.len != 0) {
        const n = @min(a[0].bytes.len - i, b[0].bytes.len - j);
        const order = std.mem.order(u8, a[0].bytes[i..][0..n], b[0].bytes[j..][0..n]);
        if (order != .eq) return order;
        i += n;
        j += n;
        if (i == a[0].bytes.len) {
            a = a[1..];
            i = 0;
        }
        if (j == b[0].bytes.len) {
            b = b[1..];
            j = 0;
        }
    }
    return std.math.order(p.len, other.len);
}

pub fn putString(p: *Packet, text: Str) !void {
    if (text.len > 1024) return error.StringTooLong;
    const dest = try p.trailer(2 + text.len);
    std.mem.writeInt(u16, dest[0..2], @intCast(text.len), .big);
    @memcpy(dest[2..], text);
}

pub fn getString(p: *Packet, a: Allocator) ![:0]u8 {
    var size: [2]u8 = undefined;
    try p.copy(0, &size);
    const n = std.mem.readInt(u16, &size, .big);
    if (n > 1024) return error.StringTooLong;
    try p.range(2, n);
    const text = try a.allocSentinel(u8, n, 0);
    errdefer a.free(text);
    try p.copy(2, text);
    try p.trim(2 + n, p.len - 2 - n);
    return text;
}

pub fn score(p: *const Packet) [20]u8 {
    var digest = std.crypto.hash.Sha1.init(.{});
    for (p.parts.items) |part| digest.update(part.bytes);
    return digest.finalResult();
}

pub fn writeTo(p: *const Packet, out: *std.Io.Writer) !void {
    for (p.parts.items) |part| try out.writeAll(part.bytes);
}

const t = std.testing;

fn exercise(a: Allocator) !void {
    var p = init(a);
    defer p.deinit();
    try p.append("cd");
    try p.prefix("ab");
    try p.append("ef");
    try t.expectEqual(6, p.len);
    try t.expectEqual(6, p.allocated());
    var slots: [3]Str = undefined;
    const spans = try p.fragments(1, &slots);
    try t.expectEqual(3, spans.len);
    try t.expectEqualStrings("b", spans[0]);
    try t.expectEqualStrings("cd", spans[1]);
    try t.expectEqualStrings("ef", spans[2]);
    var scratch: [6]u8 = undefined;
    try t.expect((try p.peek(2, scratch[0..2])).ptr == spans[1].ptr);
    try t.expectEqualStrings("bcde", try p.peek(1, scratch[0..4]));
    var middle = try p.dup(1, 4);
    defer middle.deinit();
    var first = try p.split(3);
    defer first.deinit();
    try t.expectEqual(.lt, first.compare(&middle));
    try t.expectEqual(.gt, p.compare(&middle));
    try first.concat(&p);
    try t.expectEqual(0, p.len);
    try t.expectError(error.SelfConcat, first.concat(&first));
    try first.compact();
    try t.expectEqual(1, (try first.fragments(0, &slots)).len);
    try t.expectEqualStrings("abcdef", try first.peek(0, &scratch));
    try first.trim(1, 4);
    try t.expectEqual(.eq, first.compare(&middle));
    try t.expectError(error.BadPacketSize, first.trim(1, 4));
    try t.expectError(error.BadPacketSize, first.split(5));
    try t.expectError(error.BadPacketSize, first.dup(std.math.maxInt(usize), 1));
    try first.consume(scratch[0..4]);
    try t.expectEqualStrings("bcde", scratch[0..4]);
    try t.expectEqual(0, first.len);
    var out = std.Io.Writer.fixed(&scratch);
    try middle.writeTo(&out);
    try t.expectEqualStrings("bcde", out.buffered());
    var digest: [20]u8 = undefined;
    std.crypto.hash.Sha1.hash("bcde", &digest, .{});
    try t.expectEqualSlices(u8, &digest, &middle.score());
    try p.putString("alpha");
    var head = try p.split(1);
    defer head.deinit();
    try head.concat(&p);
    const text = try head.getString(a);
    defer a.free(text);
    try t.expectEqualStrings("alpha", text);
    try t.expectEqual(0, head.len);
}

test "packet slices, strings and ownership survive allocation failures" {
    try t.checkAllAllocationFailures(t.allocator, exercise, .{});
}

test "packet rejects malformed strings without consuming bytes" {
    var p = init(t.allocator);
    defer p.deinit();
    try t.expectError(error.StringTooLong, p.putString(&@as([1025]u8, @splat(97))));
    try p.append("\x00\x02a");
    try t.expectError(error.BadPacketSize, p.getString(t.allocator));
    try t.expectEqual(3, p.len);
    try p.prefix("\x04\x01");
    try t.expectError(error.StringTooLong, p.getString(t.allocator));
    try t.expectEqual(5, p.len);
}

test "packet releases external storage once after the final reference" {
    var calls: usize = 0;
    const f = Foreign{ .context = &calls, .release = struct {
        fn release(context: ?*anyopaque) void {
            const count: *usize = @ptrCast(@alignCast(context.?));
            count.* += 1;
        }
    }.release };
    var p = try foreign(t.allocator, "example", f);
    defer p.deinit();
    var q = try p.dup(2, 3);
    defer q.deinit();
    try p.trim(0, 0);
    try t.expectEqual(0, calls);
    try t.expectEqual(0, q.allocated());
    var scratch: [3]u8 = undefined;
    try q.consume(&scratch);
    try t.expectEqualStrings("amp", &scratch);
    try t.expectEqual(1, calls);
    var r = try foreign(t.allocator, "", f);
    defer r.deinit();
    try t.expectEqual(2, calls);
}
