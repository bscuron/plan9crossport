// Find the range of cells whose translated bounding boxes intersect the
// fill in pattern coordinates. Paint each cell under its own graphics state.
const std = @import("std");
const pdf = @import("document.zig");
const Span = @import("../scanclip.zig").Span;
const Str = []const u8;
fn real(x: anytype) f64 {
    return @floatFromInt(x);
}
const Range = struct {
    step: f64,
    min: f64 = std.math.inf(f64),
    max: f64 = -std.math.inf(f64),
    first: i64 = 0,
    count: usize = 0,
    fn include(r: *Range, val: f64) !void {
        if (!std.math.isFinite(val)) return error.InvalidMatrix;
        r.min = @min(r.min, val);
        r.max = @max(r.max, val);
    }
    fn cells(r: *Range, lo: f64, hi: f64) !void {
        if (r.step == 0 or lo >= hi) return error.InvalidPattern;
        // Reversing a step still covers the same infinite lattice.
        r.step = @abs(r.step);
        const first = @floor((r.min - hi) / r.step) + 1;
        const limit = @ceil((r.max - lo) / r.step);
        if (!std.math.isFinite(first) or !std.math.isFinite(limit) or @abs(first) > 1e15 or limit - first > 16384) return error.PatternTooComplex;
        r.first = @intFromFloat(first);
        r.count = @intFromFloat(@max(0, limit - first));
    }
    fn offset(r: Range, n: usize) f64 {
        return (real(r.first) + real(n)) * r.step;
    }
};

pub fn paint(p: anytype, reference: Str, mask: []const Span) anyerror!void {
    const doc = p.doc;
    const obj = doc.objects.get(pdf.ref(reference) orelse return error.InvalidPattern) orelse return error.MissingStream;
    const dict = obj.value;
    const paintType = doc.resolve(pdf.get(dict, "/PaintType"));
    if (pdf.eq(paintType, "2")) {
        p.state.stroke = p.state.fill;
    } else if (pdf.eq(paintType, "1")) {
        p.state.fill = 0;
        p.state.stroke = 0;
    } else return error.InvalidPattern;
    var xs = Range{ .step = try pdf.num(doc.resolve(pdf.get(dict, "/XStep"))) };
    var ys = Range{ .step = try pdf.num(doc.resolve(pdf.get(dict, "/YStep"))) };
    var bounds: [4]f64 = undefined;
    try @import("function.zig").numbers(doc.resolve(pdf.get(dict, "/BBox")), &bounds);
    const m = p.initial;
    const det = m.a * m.d - m.b * m.c;
    if (!std.math.isFinite(det)) return error.InvalidMatrix;
    if (@abs(det) < 1e-12) return;
    const scale = 72 / real(p.raster.dpi);
    var left = mask[0].left;
    var right = mask[0].right;
    for (mask) |s| {
        left = @min(left, s.left);
        right = @max(right, s.right);
    }
    for ([_]i32{ left, right }) |x| {
        const dx = real(x) * scale - m.e;
        for ([_]i32{ mask[0].y, mask[mask.len - 1].y + 1 }) |y| {
            const dy = real(y) * scale - m.f;
            try xs.include((dx * m.d - dy * m.c) / det);
            try ys.include((dy * m.a - dx * m.b) / det);
        }
    }
    try xs.cells(bounds[0], bounds[2]);
    try ys.cells(bounds[1], bounds[3]);
    const cells = xs.count * ys.count;
    if (cells == 0) return;
    if (cells > p.remaining.*) return error.PatternTooComplex;
    p.remaining.* -= cells;
    const data = try obj.contents(p.a);
    if (data.len > 64 * 1024 * 1024 / cells) return error.PatternTooComplex;
    p.resources = doc.resolve(pdf.get(dict, "/Resources"));
    var arena = std.heap.ArenaAllocator.init(p.raster.image.a);
    defer arena.deinit();
    for (0..ys.count) |j| {
        for (0..xs.count) |i| {
            defer _ = arena.reset(.{ .retain_with_limit = 256 * 1024 });
            var tile = p.*;
            tile.a = arena.allocator();
            tile.initial.translate(xs.offset(i), ys.offset(j));
            tile.state.ctm = tile.initial;
            try tile.clipBox(bounds);
            if (tile.state.clip.?.len != 0) try tile.execute(data);
        }
    }
}
