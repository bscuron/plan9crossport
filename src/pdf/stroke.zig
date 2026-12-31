// Construct segment normals, joins and dash lengths in user space. Only
// transform the resulting outlines to device space, so stretching and
// shearing the CTM affect a pen the same way as the original path.
const std = @import("std");
const pdf = @import("document.zig");
const plot = @import("../plot/canvas.zig");
const clip = @import("../scanclip.zig");
const mem = @import("../memdraw.zig");
const XY = plot.XY;
const Str = []const u8;

pub const Style = struct {
    width: f64 = 1,
    cap: u2 = 0,
    join: u2 = 0,
    miter: f64 = 10,
    pattern: []const f64 = &.{},
    phase: f64 = 0,

    pub fn op(s: *Style, a: std.mem.Allocator, key: Str, args: []const Str) !bool {
        if (key.len != 1 or std.mem.findScalar(u8, "wJjMd", key[0]) == null) return false;
        if (key[0] == 'd') {
            if (args.len != 2 or !pdf.starts(args[0], "[")) return error.InvalidDash;
            var it = pdf.Lexer.array(args[0]);
            var pattern: std.ArrayList(f64) = .empty;
            var length: f64 = 0;
            while (it.next()) |item| {
                const n = try pdf.num(item);
                if (n < 0 or pattern.items.len >= 4096) return error.InvalidDash;
                try pattern.append(a, n);
                length += n;
            }
            const phase = try pdf.num(args[1]);
            if (phase < 0 or (pattern.items.len > 0 and length == 0)) return error.InvalidDash;
            if (pattern.items.len % 2 == 1) length *= 2;
            s.phase = if (length > 0) @mod(phase, length) else 0;
            s.pattern = pattern.items;
            return true;
        }
        if (args.len != 1) return error.InvalidStroke;
        const v = try pdf.num(args[0]);
        switch (key[0]) {
            'J', 'j' => {
                if (v < 0 or v > 2 or @trunc(v) != v) return error.InvalidStroke;
                if (key[0] == 'J') s.cap = @intFromFloat(v) else s.join = @intFromFloat(v);
            },
            'w' => {
                if (v < 0) return error.InvalidStroke;
                s.width = v;
            },
            'M' => {
                if (v < 1) return error.InvalidStroke;
                s.miter = v;
            },
            else => unreachable,
        }
        return true;
    }
};
fn real(n: anytype) f64 {
    return @floatFromInt(n);
}
fn edge(x: f64, limit: i32) i32 {
    return @intFromFloat(std.math.clamp(@ceil(x - 0.5), 0, real(limit)));
}
const Pen = struct {
    im: mem.Image,
    mask: clip.Mask,
    spans: ?*std.ArrayList(clip.Span) = null,
    ink: u8,
    style: Style,
    scale: f64,
    x: XY,
    y: XY,
    det: f64,
    radius: f64,
    budget: usize = 1 << 20,

    fn vector(p: *const Pen, v: XY) XY {
        return p.x.mul(v.x).add(p.y.mul(v.y));
    }
    fn inverse(p: *const Pen, v: XY) XY {
        return .{ .x = (v.x * p.y.y - v.y * p.y.x) / p.det, .y = (v.y * p.x.x - v.x * p.x.y) / p.det };
    }
    fn run(p: *const Pen, y: i32, left: i32, right: i32) !void {
        if (p.spans) |spans| {
            if (spans.items.len >= 4 * 1024 * 1024) return error.ClipTooComplex;
            try spans.append(p.im.a, .{ .y = y, .left = left, .right = right });
            return;
        }
        const row = p.im.data[@as(usize, @intCast(y)) * p.im.stride ..];
        @memset(row[@intCast(left)..@intCast(right)], p.ink);
    }
    fn put(p: *const Pen, y: i32, left: i32, right: i32) !void {
        if (left >= right) return;
        if (p.mask) |runs| {
            var lo: usize = 0;
            var hi = runs.len;
            while (lo < hi) {
                const mid = lo + (hi - lo) / 2;
                const s = runs[mid];
                if (s.y < y or (s.y == y and s.right <= left)) lo = mid + 1 else hi = mid;
            }
            for (runs[lo..]) |s| {
                if (s.y != y or s.left >= right) break;
                try p.run(y, @max(s.left, left), @min(s.right, right));
            }
        } else try p.run(y, left, right);
    }
    // Each primitive is convex and contributes at most one interval per row.
    fn polygon(p: *const Pen, pts: []const XY) !void {
        var low = p.im.r.max.y;
        var high: i32 = 0;
        for (pts) |pt| {
            if (!std.math.isFinite(pt.x) or !std.math.isFinite(pt.y)) return error.InvalidPath;
            const y = edge(pt.y, p.im.r.max.y);
            low = @min(low, y);
            high = @max(high, y);
        }
        var y = low;
        while (y < high) : (y += 1) {
            var prev = pts[pts.len - 1];
            const scan = real(y) + 0.5;
            var left = p.im.r.max.x;
            var right: i32 = 0;
            for (pts) |pt| {
                if ((pt.y > scan) != (prev.y > scan)) {
                    const t = (scan - prev.y) / (pt.y - prev.y);
                    const x = prev.x + (pt.x - prev.x) * t;
                    if (!std.math.isFinite(x)) return error.InvalidPath;
                    const ix = edge(x, p.im.r.max.x);
                    left = @min(left, ix);
                    right = @max(right, ix);
                }
                prev = pt;
            }
            try p.put(y, left, right);
        }
    }
    fn disc(p: *const Pen, center: XY) !void {
        var pts: [32]XY = undefined;
        for (&pts, 0..) |*pt, i| {
            const theta = 2 * std.math.pi * real(i) / pts.len;
            pt.* = center.add(p.vector(.{ .x = @cos(theta) * p.radius, .y = @sin(theta) * p.radius }));
        }
        try p.polygon(&pts);
    }
    fn normal(p: *const Pen, dir: XY) XY {
        return p.vector(.{ .x = -dir.y * p.radius, .y = dir.x * p.radius });
    }
    fn cap(p: *const Pen, pt: XY, dir: XY) !void {
        if (p.style.cap == 1) return p.disc(pt);
        if (p.style.cap != 2) return;
        const n = p.normal(dir);
        const end = pt.add(p.vector(dir.mul(p.radius)));
        try p.polygon(&.{ pt.add(n), pt.sub(n), end.sub(n), end.add(n) });
    }
    fn join(p: *const Pen, pt: XY, before: XY, after: XY) !void {
        if (p.style.join == 1) return p.disc(pt);
        const cross = before.x * after.y - before.y * after.x;
        if (@abs(cross) < 1e-12) return;
        const side: f64 = if (cross > 0) -1 else 1;
        const a = p.normal(before).mul(side);
        const b = p.normal(after).mul(side);
        const denom = 1 + before.x * after.x + before.y * after.y;
        if (p.style.join == 0 and denom > 0 and 2 <= p.style.miter * p.style.miter * denom) {
            const miter = pt.add(a.add(b).mul(1 / denom));
            return p.polygon(&.{ pt, pt.add(a), miter, pt.add(b) });
        }
        try p.polygon(&.{ pt, pt.add(a), pt.add(b) });
    }
    fn section(p: *Pen, points: []const XY) !void {
        if (points.len < 2) return;
        const pattern = p.style.pattern;
        var index: usize = 0;
        var remain = std.math.inf(f64);
        if (pattern.len > 0) {
            var phase = p.style.phase;
            while (phase > 0 and phase >= pattern[index % pattern.len]) : (index += 1) {
                phase -= pattern[index % pattern.len];
                if (index > pattern.len * 2) return error.InvalidDash;
            }
            remain = pattern[index % pattern.len] - phase;
        }
        const start = points[0].mul(p.scale);
        var from = start;
        var first: ?XY = null;
        var previous: ?XY = null;
        var began = false;
        for (points[1..]) |pt| {
            const to = pt.mul(p.scale);
            const diff = p.inverse(to.sub(from));
            const length = @sqrt(diff.x * diff.x + diff.y * diff.y);
            if (!std.math.isFinite(length)) return error.InvalidPath;
            if (length == 0) continue;
            const dir = diff.mul(1 / length);
            const n = p.normal(dir);
            var at: f64 = 0;
            while (at < length) {
                if (p.budget == 0) return error.PathTooComplex;
                p.budget -= 1;
                const step = @min(remain, length - at);
                const left = from.add(to.sub(from).mul(at / length));
                const right = from.add(to.sub(from).mul((at + step) / length));
                if (index % 2 == 0) {
                    if (previous) |prev| try p.join(left, prev, dir) else if (!began) {
                        first = dir;
                    } else try p.cap(left, dir.mul(-1));
                    if (step != 0) try p.polygon(&.{ left.add(n), left.sub(n), right.sub(n), right.add(n) });
                    previous = dir;
                    if (step == remain) {
                        try p.cap(right, dir);
                        previous = null;
                    }
                }
                began = true;
                at += step;
                remain -= step;
                if (remain == 0) {
                    index += 1;
                    remain = pattern[index % pattern.len];
                }
            }
            from = to;
        }
        if (!began and p.style.cap == 1) return p.disc(start);
        if (first != null and previous != null and from.x == start.x and from.y == start.y) {
            try p.join(start, previous.?, first.?);
        } else {
            if (first) |dir| try p.cap(start, dir.mul(-1));
            if (previous) |dir| try p.cap(from, dir);
        }
    }
};

pub fn paint(page: anytype, points: []const XY, ends: []const usize) !void {
    const state = page.state;
    // Pattern strokes need the union of all dashes, caps and joins.
    var spans: std.ArrayList(clip.Span) = .empty;
    defer spans.deinit(page.raster.image.a);
    try drawPath(page.raster.image, state.clip, state.stroke, state.pen, state.ctm, real(page.raster.dpi) / 72, points, ends, if (state.stroke_pattern != null) &spans else null);
    if (state.stroke_pattern) |ref| try page.pattern(ref, page.mergeSpans(spans.items), state.stroke);
}

pub fn drawPath(im: mem.Image, mask: clip.Mask, ink: u32, style: Style, m: anytype, scale: f64, points: []const XY, ends: []const usize, spans: ?*std.ArrayList(clip.Span)) !void {
    const det = (m.a * m.d - m.b * m.c) * scale * scale;
    if (!std.math.isFinite(det)) return error.InvalidMatrix;
    if (@abs(det) < 1e-12) return;
    const unit = @sqrt(@abs(det));
    var pen = Pen{ .im = im, .ink = @intCast(ink), .mask = mask, .style = style, .scale = scale, .x = .{ .x = m.a * scale, .y = m.b * scale }, .y = .{ .x = m.c * scale, .y = m.d * scale }, .det = det, .radius = @max(style.width, 1 / unit) * 0.5 };
    pen.spans = spans;
    // Preserve one-pixel coverage for hairlines, including diagonal edges.
    const thin = spans == null and style.pattern.len == 0 and style.cap == 0 and (style.width == 0 or (style.width * scale * @sqrt(m.a * m.a + m.b * m.b) <= 1 and style.width * scale * @sqrt(m.c * m.c + m.d * m.d) <= 1));
    var canvas = plot.Canvas.paths(im, .{}, scale);
    canvas.clip = mask;
    canvas.state.fg = ink;
    var offset: usize = 0;
    for (ends) |end| {
        if (thin) {
            canvas.state.pos = points[offset];
            for (points[offset + 1 .. end]) |pt| canvas.vec(pt);
        } else try pen.section(points[offset..end]);
        offset = end;
    }
}
