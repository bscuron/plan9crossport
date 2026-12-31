// The current path is independent of the saved graphics state. Transform
// vertices at construction, so changes of matrix within a path are preserved.
const std = @import("std");
const pdf = @import("document.zig");
const plot = @import("../plot/canvas.zig");
const XY = plot.XY;
const clip = @import("../scanclip.zig");
const eq = pdf.eq;
const num = pdf.num;
const Str = []const u8;
const Alloc = std.mem.Allocator;

const Space = @import("colorspace.zig");
const Crossing = struct {
    x: f64,
    delta: i32,
    fn less(_: void, a: Crossing, b: Crossing) bool {
        return a.x < b.x;
    }
};
fn pixel(x: f64, limit: i32) i32 {
    return @intFromFloat(std.math.clamp(@ceil(x - 0.5), 0, @as(f64, @floatFromInt(limit))));
}
pub const Path = struct {
    pending: ?bool = null,
    pts: std.ArrayList(XY) = .empty,
    ends: std.ArrayList(usize) = .empty,
    fn first(path: Path) usize {
        return path.ends.getLastOrNull() orelse 0;
    }
    fn close(path: *Path, a: Alloc) !void {
        if (path.pts.items.len > path.first()) try path.pts.append(a, path.pts.items[path.first()]);
    }
    fn end(path: *Path, a: Alloc) !void {
        if (path.pts.items.len > path.first()) try path.ends.append(a, path.pts.items.len);
    }
    fn cubic(path: *Path, a: Alloc, b: XY, c: XY, d: XY) !void {
        const start = path.pts.getLastOrNull() orelse return error.MissingPath;
        for (1..25) |i| {
            const t = @as(f64, @floatFromInt(i)) / 24;
            const u = 1 - t;
            const p = start.mul(u * u * u).add(b.mul(3 * u * u * t)).add(c.mul(3 * u * t * t)).add(d.mul(t * t * t));
            try path.pts.append(a, p);
        }
    }
    // Test pixel centers against a half-open edge range. Nonzero fills
    // accumulate edge direction, while starred operators toggle parity.
    fn runs(path: *Path, p: anytype, odd: bool, output: enum { fill, clip, text }) !void {
        const im = p.raster.image;
        const a = im.a;
        const scale = @as(f64, @floatFromInt(p.raster.dpi)) / 72;
        const points = try a.alloc(XY, path.pts.items.len);
        defer a.free(points);
        const crossings = try a.alloc(Crossing, points.len);
        defer a.free(crossings);
        var low = im.r.max.y;
        var high: i32 = 0;
        for (path.pts.items, points) |pt, *q| {
            q.* = pt.mul(scale);
            if (!std.math.isFinite(q.x) or !std.math.isFinite(q.y)) return error.InvalidPath;
            const y = pixel(q.y, im.r.max.y);
            low = @min(low, y);
            high = @max(high, y);
        }
        var builder = clip.Builder{ .clip = p.state.clip };
        defer builder.spans.deinit(a);
        var y = low;
        while (y < high) : (y += 1) {
            const line = @as(f64, @floatFromInt(y)) + 0.5;
            var n: usize = 0;
            var offset: usize = 0;
            for (path.ends.items) |end_| {
                var prev = points[end_ - 1];
                for (points[offset..end_]) |pt| {
                    if ((pt.y > line) != (prev.y > line)) {
                        const t = (line - prev.y) / (pt.y - prev.y);
                        const x = prev.x + (pt.x - prev.x) * t;
                        if (!std.math.isFinite(x)) return error.InvalidPath;
                        crossings[n] = .{ .x = x, .delta = if (pt.y > prev.y) 1 else -1 };
                        n += 1;
                    }
                    prev = pt;
                }
                offset = end_;
            }
            std.mem.sort(Crossing, crossings[0..n], {}, Crossing.less);
            var depth: i32 = 0;
            var left: i32 = 0;
            for (crossings[0..n]) |e| {
                const before = depth;
                depth = if (odd) depth ^ 1 else depth + e.delta;
                if (before == 0) left = pixel(e.x, im.r.max.x);
                if (depth == 0) try builder.add(a, y, left, pixel(e.x, im.r.max.x));
            }
        }
        if (output != .clip and p.state.fill_pattern != null) {
            if (output == .text) {
                if (p.state.mode >= 4) for (builder.spans.items) |span| try p.saveSpan(span);
                if (p.state.mode == 1 or p.state.mode == 5 or p.state.mode == 7) return;
            }
            return p.pattern(p.state.fill_pattern.?, builder.spans.items, p.state.fill);
        }
        if (output == .clip) {
            if (builder.spans.items.len > p.clip_budget.*) return error.ClipTooComplex;
            p.clip_budget.* -= builder.spans.items.len;
            p.state.clip = try p.a.dupe(clip.Span, builder.spans.items);
        } else for (builder.spans.items) |span| {
            if (output == .text) {
                if (p.state.mode >= 4) try p.saveSpan(span);
                if (p.state.mode == 1 or p.state.mode == 5 or p.state.mode == 7) continue;
            }

            const row = im.data[@as(usize, @intCast(span.y)) * im.stride ..];
            @memset(row[@intCast(span.left)..@intCast(span.right)], @intCast(p.state.fill));
        }
    }
    pub fn glyph(path: *Path, p: anytype, a: Alloc) !void {
        try path.end(a);
        if (p.state.mode != 1) try path.runs(p, false, .text);
        switch (p.state.mode) {
            1, 2, 5, 6 => try @import("stroke.zig").paint(p, path.pts.items, path.ends.items),
            else => {},
        }
    }
    pub fn op(path: *Path, p: anytype, key: Str, args: []const Str) !void {
        const a = p.a;
        const s = &p.state;
        const m = s.ctm;
        if (try s.pen.op(a, key, args)) return;
        if (eq(key, "cs") or eq(key, "CS")) {
            if (p.stencil) return;
            if (args.len != 1) return error.InvalidColor;
            const cs = Space.resolve(p, args[0]) catch |err| switch (err) {
                error.UnsupportedColorSpace => null,
                else => return err,
            };
            const initial: u32 = if (cs) |space| try space.initial() else 0;
            if (key[0] == 'c') {
                s.fill_pattern = null;
                s.fill_space = cs;
                s.fill = initial;
            } else {
                s.stroke_pattern = null;
                s.stroke_space = cs;
                s.stroke = initial;
            }
            return;
        }
        const fill_color = eq(key, "g") or eq(key, "rg") or eq(key, "k") or eq(key, "sc") or eq(key, "scn");
        const stroke_color = eq(key, "G") or eq(key, "RG") or eq(key, "K") or eq(key, "SC") or eq(key, "SCN");
        if (fill_color or stroke_color) {
            if (p.stencil) return;
            const pattern = if (fill_color) &s.fill_pattern else &s.stroke_pattern;
            const ink = if (fill_color) &s.fill else &s.stroke;
            const space = if (fill_color) &s.fill_space else &s.stroke_space;
            pattern.* = null;
            if ((eq(key, "scn") or eq(key, "SCN")) and args.len != 0 and pdf.starts(args[args.len - 1], "/")) {
                const table = p.doc.resolve(pdf.get(p.resources, "/Pattern"));
                const entry = pdf.get(table, args[args.len - 1]);
                if (entry.len == 0) return error.InvalidPattern;
                if (args.len > 1) {
                    const base = space.* orelse return error.UnsupportedColorSpace;
                    ink.* = try base.shade(args[0 .. args.len - 1]);
                }
                pattern.* = entry;
                return;
            }
            switch (std.ascii.toLower(key[0])) {
                'g' => space.* = .{ .samples = 1 },
                'r' => space.* = .{ .samples = 3 },
                'k' => space.* = .{ .samples = 4 },
                else => {},
            }
            if (space.*) |cs| ink.* = try cs.shade(args);
            return;
        }
        if (eq(key, "W") or eq(key, "W*")) {
            path.pending = key.len == 2;
            return;
        }
        if (eq(key, "h")) return path.close(a);
        if (eq(key, "m") or eq(key, "l") or eq(key, "re") or eq(key, "c") or eq(key, "v") or eq(key, "y")) {
            if (args.len < 2) return error.MissingPosition;
            const x = try num(args[0]);
            const y = try num(args[1]);
            const start = m.point(x, y);
            if (eq(key, "m") or eq(key, "re")) try path.end(a);
            if (eq(key, "m") or eq(key, "l")) return path.pts.append(a, start);
            if (args.len < 4) return error.MissingPosition;
            const w = try num(args[2]);
            const h = try num(args[3]);
            if (eq(key, "re")) {
                try path.pts.appendSlice(a, &.{ start, m.point(x + w, y), m.point(x + w, y + h), m.point(x, y + h), start });
                return;
            }
            const second = m.point(w, h);
            if (eq(key, "v")) return path.cubic(a, path.pts.getLastOrNull() orelse return error.MissingPath, start, second);
            if (eq(key, "y")) return path.cubic(a, start, second, second);
            if (args.len < 6) return error.MissingPosition;
            return path.cubic(a, start, second, m.point(try num(args[4]), try num(args[5])));
        }
        const stroke = eq(key, "S") or eq(key, "s") or eq(key, "B") or eq(key, "B*") or eq(key, "b") or eq(key, "b*");
        const fill = eq(key, "f") or eq(key, "f*") or eq(key, "F") or eq(key, "B") or eq(key, "b") or eq(key, "B*") or eq(key, "b*");
        if (!stroke and !fill and !eq(key, "n")) return;
        if (key[0] == 's' or key[0] == 'b') try path.close(a);
        try path.end(a);
        if (fill) try path.runs(p, key[key.len - 1] == '*', .fill);
        if (stroke) try @import("stroke.zig").paint(p, path.pts.items, path.ends.items);
        if (path.pending) |odd| try path.runs(p, odd, .clip);
        path.pending = null;
        path.pts.clearRetainingCapacity();
        path.ends.clearRetainingCapacity();
    }
};
