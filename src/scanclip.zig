// Ordered, non-overlapping horizontal pixel runs. Empty and absent masks
// mean "paint nothing" and "no clipping" respectively.
const std = @import("std");
pub const Span = struct {
    y: i32,
    left: i32,
    right: i32,
};
pub const Mask = ?[]const Span;
pub fn visible(mask: Mask, x: i32, y: i32) bool {
    const spans = mask orelse return true;
    var lo: usize = 0;
    var hi = spans.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const span = spans[mid];
        if (span.y < y or (span.y == y and span.right <= x)) lo = mid + 1 else hi = mid;
    }
    return lo < spans.len and spans[lo].y == y and spans[lo].left <= x;
}
pub const Builder = struct {
    clip: Mask,
    index: usize = 0,
    spans: std.ArrayList(Span) = .empty,
    fn append(b: *Builder, a: std.mem.Allocator, y: i32, left: i32, right: i32) !void {
        if (left >= right) return;
        if (b.spans.items.len >= 4 * 1024 * 1024) return error.PathTooComplex;
        try b.spans.append(a, .{ .y = y, .left = left, .right = right });
    }
    // Both the path and its parent clip arrive in scan order. Intersect
    // them in one pass, retaining a clip run if it extends past this span.
    pub fn add(b: *Builder, a: std.mem.Allocator, y: i32, left: i32, right: i32) !void {
        if (left >= right) return;
        const clip = b.clip orelse return b.append(a, y, left, right);
        while (b.index < clip.len) : (b.index += 1) {
            const span = clip[b.index];
            if (span.y < y or (span.y == y and span.right <= left)) continue;
            if (span.y > y or span.left >= right) break;
            try b.append(a, y, @max(left, span.left), @min(right, span.right));
            if (span.right > right) break;
        }
    }
};
