const std = @import("std");
const draw = @import("../draw.zig");
const mem = @import("../memdraw.zig");
const Str = []const u8;
pub const XY = struct {
    x: f64 = 0,
    y: f64 = 0,
    pub fn add(a: XY, b: XY) XY {
        return .{ .x = a.x + b.x, .y = a.y + b.y };
    }
    pub fn sub(a: XY, b: XY) XY {
        return .{ .x = a.x - b.x, .y = a.y - b.y };
    }
    pub fn mul(a: XY, n: f64) XY {
        return .{ .x = a.x * n, .y = a.y * n };
    }
    pub fn midpoint(a: XY, b: XY) XY {
        return a.add(b).mul(0.5);
    }
    fn length(a: XY) f64 {
        return @sqrt(a.x * a.x + a.y * a.y);
    }
};
fn real(n: anytype) f64 {
    return @floatFromInt(n);
}
fn integer(n: f64) i32 {
    return @intFromFloat(@min(1e8, @max(-1e8, n)));
}
pub const State = struct {
    origin: XY = .{},
    size: XY = .{},
    lower: XY = .{},
    scale: XY = .{},
    pos: XY = .{},
    quantum: f64 = 0.5,
    grade: f64 = 1,
    fg: u32 = 0x000000ff,
    bg: u32 = 0xffffffff,
    fn quality(s: *State) void {
        s.quantum = @max(0.01, 0.5 / s.scale.length());
    }
    pub fn range(s: *State, a: XY, b: XY) void {
        const side = b.sub(a);
        if (side.x == 0 or side.y == 0) return;
        s.lower = a;
        s.scale = .{ .x = s.size.x / side.x, .y = s.size.y / side.y };
        s.quality();
    }
    fn screen(s: State, a: XY) draw.Point {
        const delta = a.sub(s.lower);
        return draw.Pt(integer(s.origin.x + delta.x * s.scale.x + 0.5), integer(s.origin.y + delta.y * s.scale.y + 0.5));
    }
};
pub const Canvas = struct {
    image: mem.Image,
    font: ?mem.Image = null,
    unicode: ?@import("../font.zig").Font = null,
    margin: i32 = 4,
    clip: @import("../scanclip.zig").Mask = null,
    base: State,
    state: State,
    // A path-only view of an existing image. The caller retains ownership.
    pub fn paths(image: mem.Image, origin: XY, scale: f64) Canvas {
        var state = State{ .scale = .{ .x = scale, .y = scale }, .origin = origin, .fg = 0 };
        state.quality();
        return .{ .image = image, .margin = 0, .base = state, .state = state };
    }
    pub fn init(gpa: std.mem.Allocator, w: i32, h: i32) !Canvas {
        if (w < 10 or h < 10 or w > 8192 or h > 8192) return error.InvalidSize;
        const side = @min(w, h) - 9;
        const base = State{ .origin = .{ .x = real(4 + @divTrunc(w - 9 - side, 2)), .y = real(4 + @divTrunc(h - 9 - side, 2) + side) }, .size = .{ .x = real(side), .y = real(-side) }, .scale = .{ .x = real(side), .y = real(-side) } };
        var image = try mem.Image.init(gpa, draw.Rect(0, 0, w, h), draw.RGBA32);
        errdefer image.deinit();
        image.fill(base.bg);
        var r = std.Io.Reader.fixed(@embedFile("ascii.6x10"));
        return .{ .image = image, .font = try mem.readmemimage(gpa, &r), .base = base, .state = base };
    }
    pub fn loadUnicode(c: *Canvas, io: std.Io) !void {
        if (c.unicode == null) c.unicode = @import("../font.zig").Font.open(io, c.image.a, "#9/font/fixed/unicode.6x10.font") catch |err| if (err == error.FileNotFound) null else return err;
    }
    pub fn deinit(c: *Canvas) void {
        if (c.unicode) |*font| font.deinit();
        if (c.font) |*font| font.deinit();
        c.image.deinit();
    }
    pub fn frame(c: *Canvas, a: XY, b: XY) void {
        const delta = b.sub(a);
        if (delta.x == 0 or delta.y == 0) return;
        const s = &c.state;
        s.origin = c.base.origin.add(.{ .x = a.x * c.base.size.x, .y = a.y * c.base.size.y });
        const size = XY{ .x = delta.x * c.base.size.x, .y = delta.y * c.base.size.y };
        s.scale.x *= size.x / s.size.x;
        s.scale.y *= size.y / s.size.y;
        s.size = size;
        s.quality();
    }
    fn dot(c: *Canvas, x: i32, y: i32, color: u32) void {
        if (x >= c.margin and y >= c.margin and x < c.image.r.max.x - c.margin and y < c.image.r.max.y - c.margin and @import("../scanclip.zig").visible(c.clip, x, y)) c.image.put(draw.Pt(x, y), color);
    }
    fn span(c: *Canvas, l: i32, r: i32, y: i32, color: u32) void {
        if (y < c.margin or y >= c.image.r.max.y - c.margin) return;
        var x = @max(l, c.margin);
        while (x <= @min(c.image.r.max.x - c.margin - 1, r)) : (x += 1) c.dot(x, y, color);
    }
    // Step only inside the viewport, including when a projected point is very far away.
    pub fn vec(c: *Canvas, to: XY) void {
        const a = c.state.screen(c.state.pos);
        const b = c.state.screen(to);
        c.state.pos = to;
        const dx = b.x - a.x;
        const dy = b.y - a.y;
        if (dx == 0 and dy == 0) return c.dot(a.x, a.y, c.state.fg);
        const flat = @abs(dx) >= @abs(dy);
        const start = if (flat) a.x else a.y;
        const end = if (flat) b.x else b.y;
        const limit = if (flat) c.image.r.max.x else c.image.r.max.y;
        var i = @max(c.margin, @min(start, end));
        while (i <= @min(limit - c.margin - 1, @max(start, end))) : (i += 1) {
            const x = if (flat) i else a.x + integer(@round(real(i - a.y) * real(dx) / real(dy)));
            const y = if (flat) a.y + integer(@round(real(i - a.x) * real(dy) / real(dx))) else i;
            c.dot(x, y, c.state.fg);
        }
    }
    pub fn line(c: *Canvas, a: XY, b: XY) void {
        c.state.pos = a;
        c.vec(b);
    }
    pub fn box(c: *Canvas, a: XY, b: XY, solid: bool) void {
        if (solid) {
            const l = c.state.screen(a);
            const r = c.state.screen(b);
            var y = @max(@min(l.y, r.y), 4);
            while (y <= @min(c.image.r.max.y - 5, @max(l.y, r.y))) : (y += 1) c.span(@min(l.x, r.x), @max(l.x, r.x), y, c.state.bg);
        } else {
            c.line(a, .{ .x = a.x, .y = b.y });
            c.vec(b);
            c.vec(.{ .x = b.x, .y = a.y });
            c.vec(a);
        }
    }
    pub fn circle(c: *Canvas, center: XY, radius: f64, solid: bool) void {
        const p = c.state.screen(center);
        const r = integer(@abs(radius * c.state.scale.x) + 0.5);
        var y = @max(4, p.y - r);
        while (y <= @min(c.image.r.max.y - 5, p.y + r)) : (y += 1) {
            const d = integer(@round(@sqrt(real(r) * real(r) - real(y - p.y) * real(y - p.y))));
            if (solid) c.span(p.x - d, p.x + d, y, c.state.fg) else {
                c.dot(p.x - d, y, c.state.fg);
                c.dot(p.x + d, y, c.state.fg);
            }
        }
        if (solid) return;
        var x = @max(4, p.x - r);
        while (x <= @min(c.image.r.max.x - 5, p.x + r)) : (x += 1) {
            const d = integer(@round(@sqrt(real(r) * real(r) - real(x - p.x) * real(x - p.x))));
            c.dot(x, p.y - d, c.state.fg);
            c.dot(x, p.y + d, c.state.fg);
        }
    }
    pub fn arc(c: *Canvas, a: XY, b: XY, center: XY, reverse: bool) void {
        var d = a.sub(center);
        const r = d.length();
        if (r < c.state.quantum) return c.line(center, center);
        const delta = @max(0.0001, @min(0.7854, std.math.acos(1 - c.state.quantum / r)));
        var phase = std.math.atan2(b.y - center.y, b.x - center.x) - std.math.atan2(d.y, d.x);
        if (phase < 0) phase += 6.2832;
        if (reverse) phase = 6.2832 - phase;
        if (phase < delta) return c.line(a, b);
        c.state.pos = a;
        const ca = @cos(delta);
        const sa = if (reverse) -@sin(delta) else @sin(delta);
        for (0..@as(usize, @intFromFloat(phase / delta)) + 1) |_| {
            d = .{ .x = d.x * ca - d.y * sa, .y = d.x * sa + d.y * ca };
            c.vec(center.add(d));
        }
    }
    pub fn parabola(c: *Canvas, a: XY, b: XY, control: XY) void {
        const d1 = a.sub(control).length();
        const d2 = b.sub(control).length();
        const q = c.state.quantum;
        if (d1 <= q or d2 <= q) return c.line(a, b);
        const quad = a.add(b).sub(control.mul(2));
        const linear = control.sub(a).mul(2);
        c.state.pos = a;
        var t = @max(0.0001, q / d1 / c.state.grade);
        while (t < 1) {
            c.vec(quad.mul(t).add(linear).mul(t).add(a));
            t += @max(0.0001, q / (if (t < 0.5) d1 else d2) / c.state.grade);
        }
        c.vec(b);
    }
    pub fn text(c: *Canvas, str: Str) !void {
        if (c.font == null) return;
        var lines = std.mem.splitSequence(u8, str, "\\n");
        var p = c.state.screen(c.state.pos);
        while (lines.next()) |line_| {
            var line_text = line_;
            var x = p.x;
            if (line_text.len >= 2 and line_text[0] == '\\') {
                const anchor = line_text[1];
                line_text = line_text[if (anchor == 'R' or anchor == 'C' or anchor == 'L') @as(usize, 2) else 1..];
                const count = std.unicode.utf8CountCodepoints(line_text) catch line_text.len;
                const width: i32 = @intCast(@min(1000000, count) * 6);
                if (anchor == 'R') x -= width;
                if (anchor == 'C') x -= @divTrunc(width, 2);
            }
            while (@import("../utf.zig").decode(line_text)) |rune| {
                line_text = line_text[rune.width..];
                const ch = rune.value;
                if (x >= c.image.r.max.x) break;
                if (ch >= 128) if (c.unicode) |*font| {
                    if (try font.glyphExact(ch)) |glyph| {
                        glyph.render(c.image, draw.Pt(x, p.y - 5), draw.insetrect(c.image.r, c.margin), c.state.fg);
                        x += glyph.advance;
                        continue;
                    }
                };
                const col: i32 = @as(i32, if (ch < 128) ch else '?') * 6;
                for (0..10) |j| for (0..6) |i| {
                    const dx: i32 = @intCast(i);
                    const dy: i32 = @intCast(j);
                    if (c.font.?.pixel(draw.Pt(col + dx, dy)) != 0) c.dot(x + dx, p.y + dy - 5, c.state.fg);
                };
                x += 6;
            }
            if (lines.peek() != null) {
                p.y += 10;
                c.state.pos.y = (real(p.y) - c.state.origin.y) / c.state.scale.y + c.state.lower.y + 0.5;
            }
        }
    }
    pub fn fill(c: *Canvas, points: []const XY, ends: []const usize) !void {
        return c.fillContours(points, ends, .path);
    }
    pub fn plotFill(c: *Canvas, points: []const XY, ends: []const usize) !void {
        // libplot/fill.c clips to the entire screen, including the
        // four-pixel border that vec and sbox leave clear.
        var screen = c.*;
        screen.margin = 0;
        return screen.fillContours(points, ends, .plot);
    }
    fn fillContours(c: *Canvas, points: []const XY, ends: []const usize, rule: enum { path, plot }) !void {
        // Collect all crossings before painting so inner contours form holes.
        const crossings = try c.image.a.alloc(i32, points.len);
        defer c.image.a.free(crossings);
        const screen = try c.image.a.alloc(draw.Point, points.len);
        defer c.image.a.free(screen);
        var low = c.image.r.max.y;
        var high: i32 = 0;
        for (points, screen) |p, *q| {
            q.* = c.state.screen(p);
            low = @min(low, q.y);
            high = @max(high, q.y);
        }
        var y = @max(low, c.margin);
        while (y < @min(high, c.image.r.max.y - c.margin)) : (y += 1) {
            var n: usize = 0;
            var offset: usize = 0;
            for (ends) |end| {
                var prev = screen[end - 1];
                for (screen[offset..end]) |p| {
                    if ((p.y > y) != (prev.y > y)) {
                        if (rule == .plot) {
                            // The reference walks each edge from its top
                            // endpoint, rounding the accumulated offset
                            // toward zero regardless of contour orientation.
                            const top, const bottom = if (p.y < prev.y) .{ p, prev } else .{ prev, p };
                            const delta = @as(i64, y - top.y) * (bottom.x - top.x);
                            crossings[n] = top.x + @as(i32, @intCast(@divTrunc(delta, bottom.y - top.y)));
                        } else crossings[n] = p.x + integer(real(y - p.y) * real(prev.x - p.x) / real(prev.y - p.y));
                        n += 1;
                    }
                    prev = p;
                }
                offset = end;
            }
            std.mem.sort(i32, crossings[0..n], {}, std.sort.asc(i32));
            var i: usize = 1;
            while (i < n) : (i += 2) {
                // An Endsquare horizontal line excludes its right endpoint.
                const last = crossings[i] - @as(i32, @intFromBool(rule == .plot));
                c.span(crossings[i - 1], last, y, c.state.fg);
            }
        }
    }
};
