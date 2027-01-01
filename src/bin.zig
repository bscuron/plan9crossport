// Bin allocations share a lifetime. Old slices remain valid when growth moves data.
const std = @import("std");
const Bin = @This();
const alignment = 8;
const quantum = 8192;
pub const Bytes = []align(alignment) u8;
const Block = struct {
    previous: ?*Block,
    data: Bytes,
    used: usize = 0,
    last: usize = 0,
};

allocator: std.mem.Allocator,
head: ?*Block = null,

pub fn init(allocator: std.mem.Allocator) Bin {
    return .{ .allocator = allocator };
}

fn push(b: *Bin, n: usize) !*Block {
    if (n > (std.math.maxInt(usize) - (quantum - 1)) / 2) return error.OutOfMemory;
    const capacity = std.mem.alignForward(usize, 2 * n, quantum);
    const block = try b.allocator.create(Block);
    errdefer b.allocator.destroy(block);
    block.* = .{ .previous = b.head, .data = try b.allocator.alignedAlloc(u8, .@"8", capacity) };
    b.head = block;
    return block;
}

pub fn binalloc(b: *Bin, size: usize, zero: bool) !Bytes {
    const n = @max(size, 1);
    var block = b.head orelse try b.push(n);
    var offset = std.mem.alignForward(usize, block.used, alignment);
    if (n > block.data.len - offset) {
        block = try b.push(n);
        offset = 0;
    }
    block.last = offset;
    block.used = offset + n;
    const result: Bytes = @alignCast(block.data[offset..block.used]);
    if (zero) @memset(result, 0);
    return result;
}

/// A null block starts a new allocation. As in libbin, the last block
/// can also be shortened in place without clearing. Its tail is released.
pub fn bingrow(b: *Bin, previous: ?Bytes, size: usize, zero: bool) !Bytes {
    const old = previous orelse return b.binalloc(size, zero);
    if (zero and size < old.len) return error.InvalidSize;
    if (b.head) |block| {
        if (old.ptr == block.data[block.last..].ptr and size <= block.data.len - block.last) {
            block.used = block.last + size;
            const result: Bytes = @alignCast(block.data[block.last..block.used]);
            if (zero) @memset(result[old.len..], 0);
            return result;
        }
    }
    // The reference copies osize bytes on relocation, so do not allow
    // a smaller destination on that path.
    if (size < old.len) return error.InvalidSize;
    const result = try b.binalloc(size, false);
    @memcpy(result[0..old.len], old);
    if (zero) @memset(result[old.len..], 0);
    return result;
}

pub fn binfree(b: *Bin) void {
    while (b.head) |block| {
        b.head = block.previous;
        b.allocator.free(block.data);
        b.allocator.destroy(block);
    }
}

test "aligned empty allocation, last growth, relocation and reuse" {
    var b = Bin.init(std.testing.allocator);
    defer b.binfree();
    const x = try b.binalloc(0, true);
    try std.testing.expectEqual(1, x.len);
    x[0] = 7;
    const y = try b.bingrow(x, 3, true);
    try std.testing.expect(y.ptr == x.ptr);
    try std.testing.expectEqualSlices(u8, &.{ 7, 0, 0 }, y);
    const z = try b.binalloc(1, false);
    try std.testing.expect(@intFromPtr(z.ptr) % 8 == 0);
    z[0] = 42;
    const moved = try b.bingrow(y, 4, true);
    try std.testing.expect(moved.ptr != y.ptr);
    try std.testing.expectEqualSlices(u8, &.{ 7, 0, 0, 0 }, moved);
    const huge = try b.bingrow(moved, quantum + 1, true);
    try std.testing.expectEqual(7, huge[0]);
    try std.testing.expectEqual(0, huge[quantum]);
    try std.testing.expectEqual(42, z[0]);
    try std.testing.expectError(error.OutOfMemory, b.binalloc(std.math.maxInt(usize), true));
    b.binfree();
    try std.testing.expect(b.head == null);
    _ = try b.binalloc(8, true);
}

test "nil growth, last-block shrink and reuse of the aligned tail" {
    const t = std.testing;
    var b = Bin.init(t.allocator);
    defer b.binfree();
    const original = try b.bingrow(null, 24, true);
    try t.expectEqual(0, original[23]);
    original[0] = 9;
    try t.expectError(error.InvalidSize, b.bingrow(original, 4, true));
    const small = try b.bingrow(original, 4, false);
    try t.expectEqual(original.ptr, small.ptr);
    try t.expectEqual(9, small[0]);
    const next = try b.bingrow(null, 1, true);
    try t.expectEqual(@intFromPtr(small.ptr) + alignment, @intFromPtr(next.ptr));
    try t.expectError(error.InvalidSize, b.bingrow(small, 2, false));
    try t.expectEqual(0, next[0]);
}
