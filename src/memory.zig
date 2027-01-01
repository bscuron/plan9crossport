// lib9/malloc.c, mallocz.c, strdup.c and malloctag.c.
const std = @import("std");
const Allocator = std.mem.Allocator;
const alignment = std.mem.Alignment.of(std.c.max_align_t);

/// Keep the allocation extent and C malloc alignment for realloc and free.
pub const Block = []align(alignment.toByteUnits()) u8;

/// lib9 reserves a real byte even for an empty request.
pub fn p9malloc(a: Allocator, n: usize) Allocator.Error!Block {
    return a.alignedAlloc(u8, alignment, @max(n, 1));
}

pub fn mallocz(a: Allocator, n: usize, clear: bool) Allocator.Error!Block {
    const block = try p9malloc(a, n);
    if (clear) @memset(block[0..n], 0);
    return block;
}

pub fn p9calloc(a: Allocator, count: usize, size: usize) Allocator.Error!Block {
    // Preserve lib9's calloc(1, 1) for either zero operand, but never
    // turn an overflowing, nonempty request into a small allocation.
    const n = std.math.mul(usize, count, size) catch return error.OutOfMemory;
    return mallocz(a, @max(1, n), true);
}

/// As in lib9, realloc does not apply malloc's minimum-size adjustment.
/// A zero size releases the block and returns an empty slice. On error
/// the old allocation remains owned by the caller.
pub fn p9realloc(a: Allocator, old: ?Block, n: usize) Allocator.Error!Block {
    if (old) |block| return a.realloc(block, n);
    return a.alignedAlloc(u8, alignment, n);
}

pub fn p9strdup(a: Allocator, s: []const u8) Allocator.Error![:0]u8 {
    return a.dupeSentinel(u8, std.mem.sliceTo(s, 0), 0);
}

/// Preserve the slice's alignment and any sentinel when freeing it.
pub fn p9free(a: Allocator, allocation: anytype) void {
    switch (@typeInfo(@TypeOf(allocation))) {
        .null => {},
        .optional => if (allocation) |v| a.free(v),
        else => a.free(allocation),
    }
}

// The ordinary lib9 allocator ignores the debug allocator's caller tags.
pub fn setmalloctag(_: ?*anyopaque, _: c_ulong) void {}
pub fn setrealloctag(_: ?*anyopaque, _: c_ulong) void {}

test "lib9 empty requests reserve a byte and realloc preserves contents" {
    const t = std.testing;
    const a = t.allocator;
    var p = try p9malloc(a, 0);
    defer p9free(a, p);
    try t.expectEqual(1, p.len);
    try t.expectEqual(0, @intFromPtr(p.ptr) % @alignOf(std.c.max_align_t));
    setmalloctag(p.ptr, 3);
    p[0] = 0xa5;
    p = try p9realloc(a, p, 16);
    setrealloctag(p.ptr, 4);
    try t.expectEqual(0xa5, p[0]);
    p = try p9realloc(a, p, 0);
    try t.expectEqual(0, p.len);
    p = try p9realloc(a, null, 2);
    try t.expectEqual(2, p.len);
    p9free(a, null);
}

test "calloc handles either zero factor and checks multiplication" {
    const t = std.testing;
    const a = t.allocator;
    for ([_][2]usize{ .{ 0, 100 }, .{ 100, 0 }, .{ 0, 0 }, .{ 3, 4 } }) |pair| {
        const q = try p9calloc(a, pair[0], pair[1]);
        defer p9free(a, q);
        try t.expectEqual(@max(1, pair[0] * pair[1]), q.len);
        try t.expect(std.mem.allEqual(u8, q, 0));
    }
    const r = try mallocz(a, 12, true);
    defer p9free(a, r);
    try t.expectEqualSlices(u8, &(@as([12]u8, @splat(0))), r);
    try t.expectError(error.OutOfMemory, p9calloc(a, std.math.maxInt(usize), 2));
}

test "lib9 failed realloc leaves the old block intact" {
    const t = std.testing;
    var bytes: [64]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&bytes);
    const a = fixed.allocator();
    const p = try mallocz(a, 2, false);
    defer p9free(a, p);
    @memcpy(p, "ok");
    try t.expectError(error.OutOfMemory, p9realloc(a, p, bytes.len + 1));
    try t.expectEqualStrings("ok", p);
}

test "lib9 strdup owns bytes through the first NUL" {
    const t = std.testing;
    var text = "abc\x00tail".*;
    const copy: ?[:0]u8 = try p9strdup(t.allocator, &text);
    defer p9free(t.allocator, copy);
    text[0] = 'x';
    try t.expectEqualStrings("abc", copy.?);
    try t.expectEqual(0, copy.?[copy.?.len]);
}
