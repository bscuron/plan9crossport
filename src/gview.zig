// Interactive polygonal line viewer, following src/cmd/draw/gview.c.
const std = @import("std");
const Io = std.Io;
const Alloc = std.mem.Allocator;
const Str = []const u8;
const d = @import("draw.zig");
const mem = @import("memdraw.zig");
const Image = mem.Image;
const Font = @import("font.zig").Font;
const window = @import("window.zig");
const cursor = @import("cursor.zig");
const Size = @import("imageview.zig").Size;
const Format = @import("floatfmt.zig").Format;
const Pt = d.Pt;
const Point = struct {
    x: f64,
    y: f64,
    fn sub(p: Point, q: Point) Point {
        return .{ .x = p.x - q.x, .y = p.y - q.y };
    }
    fn add(p: Point, q: Point) Point {
        return .{ .x = p.x + q.x, .y = p.y + q.y };
    }
    fn mul(p: Point, n: f64) Point {
        return .{ .x = p.x * n, .y = p.y * n };
    }
    fn pixel(p: Point) d.Point {
        return Pt(int(p.x), int(p.y));
    }
};
fn real(n: anytype) f64 {
    return @floatFromInt(n);
}
fn int(x: f64) i32 {
    return @intFromFloat(std.math.clamp(x, -1e8, 1e8));
}
const palette = [_]struct { Str, u32 }{
    .{ "Red", 0xff0000ff },    .{ "Pink", 0xffaaaaff },     .{ "Dkred", 0xcc0000ff },  .{ "Orange", 0xffaa00ff },
    .{ "Yellow", 0xffff00ff }, .{ "Dkyellow", 0xaaaa00ff }, .{ "Green", 0x00ff00ff },  .{ "Dkgreen", 0x009900ff },
    .{ "Cyan", 0x00ffffff },   .{ "Blue", 0x0000ffff },     .{ "Ltblue", 0xaaaaffff }, .{ "Magenta", 0xff00ffff },
    .{ "Violet", 0x990099ff }, .{ "Gray", 0xbbbbbbff },     .{ "Black", 0x000000ff },  .{ "White", 0xffffffff },
};
const Path = struct {
    points: []Point,
    name: Str,
    color: u32 = 0xff,
    thick: bool,
    fn move(path: *Path, delta: Point) void {
        for (path.points) |*p| p.* = p.add(delta);
    }
    fn rotate(path: *Path, center: Point, angle: f64) void {
        const sin = @sin(angle);
        const cos = @cos(angle);
        for (path.points) |*p| {
            const v = p.sub(center);
            p.* = .{ .x = center.x + cos * v.x - sin * v.y, .y = center.y + sin * v.x + cos * v.y };
        }
    }
    fn outputName(path: Path, buf: *[255]u8) Str {
        const orig = Path.init(path.points, path.name);
        if (orig.color == path.color and orig.thick == path.thick) return path.name;
        var n: usize = @min(path.name.len, buf.len);
        @memcpy(buf[0..n], path.name[0..n]);
        if (orig.color != path.color) _ = removeWord(buf, &n, colorName(orig.color));
        if (orig.thick and !path.thick) while (removeWord(buf, &n, "Thick")) {};
        if (Path.init(path.points, buf[0..n]).color != path.color) prepend(buf, &n, colorName(path.color));
        if (!orig.thick and path.thick) prepend(buf, &n, "Thick");
        return buf[0..n];
    }
    fn colorName(color: u32) Str {
        for (palette) |item| if (item[1] == color) return item[0];
        unreachable;
    }
    fn removeWord(buf: []u8, n: *usize, word: Str) bool {
        const i = std.mem.find(u8, buf[0..n.*], word) orelse return false;
        const end = i + word.len;
        // Keep the rest of a longer word intact (e.g. Blueberry).
        if (end < n.* and std.ascii.isLower(buf[end])) {
            buf[i] = std.ascii.toLower(buf[i]);
        } else {
            std.mem.copyForwards(u8, buf[i..], buf[end..n.*]);
            n.* -= word.len;
        }
        return true;
    }
    fn prepend(buf: []u8, n: *usize, word: Str) void {
        const offset = word.len + 1;
        const keep = @min(n.*, buf.len - offset);
        std.mem.copyBackwards(u8, buf[offset..][0..keep], buf[0..keep]);
        @memcpy(buf[0..word.len], word);
        buf[word.len] = ' ';
        n.* = offset + keep;
    }
    fn init(points: []Point, name: Str) Path {
        var path = Path{ .points = points, .name = name, .thick = std.mem.find(u8, name, "Thick") != null };
        var first = name.len;
        for (palette) |entry| if (std.mem.find(u8, name, entry[0])) |i| {
            if (i < first) {
                first = i;
                path.color = entry[1];
            }
        };
        return path;
    }
};
const Range = struct {
    lo: f64 = 1e30,
    hi: f64 = -1e30,
    fn span(r: Range) f64 {
        return r.hi - r.lo;
    }
    fn include(r: *Range, v: f64) void {
        r.lo = @min(r.lo, v);
        r.hi = @max(r.hi, v);
    }
    fn fit(r: Range) Range {
        if (r.lo >= r.hi) {
            const mid = (r.lo + r.hi) * 0.5;
            const delta = 1e-6 + 1e-6 * @abs(mid);
            return .{ .lo = mid - delta, .hi = mid + delta };
        }
        const margin = r.span() * 0.05;
        return .{ .lo = r.lo - margin, .hi = r.hi + margin };
    }
    fn expand(r: Range, width: f64) Range {
        const center = (r.lo + r.hi) * 0.5;
        return .{ .lo = center - width * 0.5, .hi = center + width * 0.5 };
    }
};
// y stores the visible range of y - slope*x. This is the horizontal
// strip used by set_unslanted_y, including when zooming a slanted view.
const Bounds = struct {
    x: Range = .{},
    y: Range = .{},
    slope: f64 = 0,
    upper_anchor: bool = false,
    fn clipY(v: Bounds) Range {
        // set_unslanted_y reconstructs one bound from the signed height.
        // Keep its rounding before truncating a clipped edge to pixels.
        if (v.upper_anchor) return .{ .lo = v.y.hi - v.y.span(), .hi = v.y.hi };
        return .{ .lo = v.y.lo, .hi = v.y.lo + v.y.span() };
    }
    fn fullY(v: Bounds) Range {
        const a = v.slope * v.x.lo;
        const b = v.slope * v.x.hi;
        return .{ .lo = v.y.lo + @min(a, b), .hi = v.y.hi + @max(a, b) };
    }
    fn slant(v: *Bounds, p: Point, q: Point) void {
        if (p.x == q.x) return;
        const slope = (q.y - p.y) / (q.x - p.x);
        const a = (v.slope - slope) * v.x.lo;
        const b = (v.slope - slope) * v.x.hi;
        if (!std.math.isFinite(a) or !std.math.isFinite(b)) return;
        v.y.lo += @min(a, b);
        v.y.hi += @max(a, b);
        v.upper_anchor = slope <= 0;
        v.slope = slope;
    }
};
fn pair(line: Str) ?Point {
    var rest = line;
    var p: Point = undefined;
    for ([_]*f64{ &p.x, &p.y }) |v| {
        rest = std.mem.trimStart(u8, rest, &std.ascii.whitespace);
        const num = @import("atof.zig").prefix(rest, false);
        v.* = std.fmt.parseFloat(f64, num) catch return null;
        if (!std.math.isFinite(v.*)) return null;
        rest = rest[num.len..];
    }
    return if (std.mem.trim(u8, rest, &std.ascii.whitespace).len == 0) p else null;
}
fn label(line: Str) ?Str {
    const quote = std.mem.findScalarLast(u8, line, '"');
    if (std.mem.startsWith(u8, line, "\"")) {
        const end = quote.?;
        if (end == 0 or std.mem.trim(u8, line[end + 1 ..], " \t\r\n").len != 0) return null;
        return line[1..end];
    }
    if (std.mem.findAny(u8, line, " \t") != null) return null;
    return if (quote) |end| line[0..end] else std.mem.trimEnd(u8, line, "\r\n");
}
const Graph = struct {
    // Keep the path identity stable through restack, delete and undo.
    paths: std.ArrayList(*Path) = .empty,
    bounds: Bounds = .{},
    fn include(g: *Graph, path: *Path) void {
        for (path.points) |p| {
            g.bounds.x.include(p.x);
            g.bounds.y.include(p.y);
        }
    }
    // Storage and input labels are retained in the graph's arena.
    fn read(g: *Graph, a: Alloc, source: Str) !usize {
        var rest = source;
        var line_no: usize = 0;
        var points: std.ArrayList(Point) = .empty;
        while (rest.len != 0) {
            // The original counts each 1023-byte fgets chunk as a line.
            const chunk = rest[0..@min(1023, rest.len)];
            const n = @min(chunk.len, std.mem.sliceTo(chunk, '\n').len + 1);
            const line = std.mem.sliceTo(chunk[0..n], 0);
            rest = rest[n..];
            line_no += 1;
            const coords = pair(line);
            if (coords) |p| {
                try points.append(a, p);
                if (rest.len != 0) continue;
            } else if (points.items.len == 0) return line_no;
            const name = if (coords != null) "" else label(line) orelse return line_no;
            const path = try a.create(Path);
            path.* = Path.init(points.items, name);
            try g.paths.append(a, path);
            g.include(path);
            points = .empty;
        }
        return 0;
    }
    fn load(g: *Graph, io: Io, a: Alloc, path: Str) !usize {
        const data = if (std.mem.eql(u8, path, "-")) blk: {
            var buf: [8192]u8 = undefined;
            var stream = Io.File.stdin().readerStreaming(io, &buf);
            break :blk try stream.interface.allocRemaining(a, .unlimited);
        } else try Io.Dir.cwd().readFileAlloc(io, path, a, .unlimited);
        return g.read(a, data);
    }
    fn write(g: Graph, out: *Io.Writer) !void {
        // C temporarily reverses the linked list to recover input order.
        for (g.paths.items) |path| {
            var buf: [600]u8 = undefined;
            for (path.points) |p| {
                try out.writeAll(try number(&buf, p.x, 12));
                try out.writeByte('\t');
                try out.writeAll(try number(&buf, p.y, 12));
                try out.writeByte('\n');
            }
            var name: [255]u8 = undefined;
            try out.print("\"{s}\"\n", .{path.outputName(&name)});
        }
    }
    fn save(g: Graph, io: Io, path: Str) !void {
        const file = try Io.Dir.cwd().createFile(io, path, .{});
        defer file.close(io);
        var buf: [8192]u8 = undefined;
        var output = file.writerStreaming(io, &buf);
        try g.write(&output.interface);
        try output.interface.flush();
    }
    fn fit(g: Graph) Bounds {
        return .{ .x = g.bounds.x.fit(), .y = g.bounds.y.fit() };
    }
};

const Transform = struct {
    frame: d.Rectangle,
    origin: Point,
    scale: Point,
    slope: f64,
    fn init(screen: d.Rectangle, view: Bounds, digit: i32, height: i32) ?Transform {
        const left = digit * (if (view.fullY().lo < 0) @as(i32, 5) else 4) + 3;
        const frame = d.Rect(screen.min.x + left, screen.min.y + height + 3, screen.max.x - 2 * digit - 1, screen.max.y - height - 3);
        if (d.Dx(frame) <= 0 or d.Dy(frame) <= 0) return null;
        const s = Point{ .x = real(d.Dx(frame)) / view.x.span(), .y = -real(d.Dy(frame)) / view.y.span() };
        const origin = Point{ .x = real(frame.min.x) - s.x * view.x.lo, .y = real(frame.min.y) - s.y * view.y.hi };
        if (!(s.x > 0 and s.y < 0) or !std.math.isFinite(origin.x) or !std.math.isFinite(origin.y)) return null;
        return .{ .frame = frame, .origin = origin, .scale = s, .slope = view.slope };
    }
    fn project(t: Transform, p: Point) Point {
        return .{ .x = t.origin.x + t.scale.x * p.x, .y = t.origin.y + t.scale.y * p.y - t.scale.y * t.slope * p.x };
    }
    fn inverse(t: Transform, p: d.Point) Point {
        const x = (real(p.x) + 0.5 - t.origin.x) / t.scale.x;
        return .{ .x = x, .y = (real(p.y) + 0.5 + t.scale.y * t.slope * x - t.origin.y) / t.scale.y };
    }
    fn zoom(t: Transform, r: d.Rectangle, out: bool) ?Bounds {
        if (d.Dx(r) == 0 or d.Dy(r) == 0) return null;
        var ul = Point{ .x = real(r.min.x), .y = real(r.min.y) };
        var lr = Point{ .x = real(r.max.x), .y = real(r.max.y) };
        if (out) {
            // disp_zoomout divides integer pixel widths before assigning
            // the ratios to doubles. Keep this for nonintegral zooms.
            const sx = real(@divTrunc(d.Dx(t.frame), d.Dx(r)));
            const sy = real(@divTrunc(d.Dy(t.frame), d.Dy(r)));
            ul.x = real(t.frame.min.x) + sx * real(t.frame.min.x - r.min.x);
            ul.y = real(t.frame.min.y) + sy * real(t.frame.min.y - r.min.y);
            lr.x = real(t.frame.max.x) + sx * real(t.frame.max.x - r.max.x);
            lr.y = real(t.frame.max.y) + sy * real(t.frame.max.y - r.max.y);
        }
        const x = Range{ .lo = (ul.x + 0.5 - t.origin.x) / t.scale.x, .hi = (lr.x + 0.5 - t.origin.x) / t.scale.x };
        const y = Range{ .lo = (lr.y + 0.5 - t.origin.y) / t.scale.y, .hi = (ul.y + 0.5 - t.origin.y) / t.scale.y };
        if (!(x.span() > 0 and y.span() > 0) or !std.math.isFinite(x.span()) or !std.math.isFinite(y.span())) return null;
        return .{ .x = x, .y = y, .slope = t.slope, .upper_anchor = t.slope <= 0 };
    }
};

fn pow10(x: f64) f64 {
    return std.math.pow(f64, 10, x);
}
fn leadDigits(n: f64, r: f64) f64 {
    var rr = pow10(@ceil(@log10(r)));
    var nn = if (n < rr) 0 else rr * @floor(n / rr);
    if (n + r - nn >= 1000) {
        rr /= 10;
        nn = if (n < rr) 0 else rr * @floor(n / rr);
    }
    return nn;
}
const Interval = struct {
    step: f64,
    unit: f64,
    exponent: i32,
    offset: f64,
    fn init(min: f64, r: Range) ?Interval {
        if (min <= 0 or !std.math.isFinite(min)) return null;
        var exp = int(@floor(@log10(min) + 0.301029995664));
        var unit = pow10(real(exp));
        if (unit == 0 or !std.math.isFinite(unit)) return null;
        const lo = r.lo / unit;
        const hi = r.hi / unit;
        const offset = if (hi >= 1000) unit * leadDigits(lo, hi - lo) else if (lo <= -1000) -unit * leadDigits(-hi, hi - lo) else 0;
        const step = if (min <= unit) unit else if (min < 2 * unit) 2 * unit else 5 * unit;
        switch (@rem(exp, 3)) {
            1 => {
                unit *= 0.1;
                exp -= 1;
            },
            -1, 2 => {
                unit *= 10;
                exp += 1;
            },
            -2 => {
                unit *= 100;
                exp += 2;
            },
            else => {},
        }
        return .{ .step = step, .unit = unit, .exponent = @divTrunc(exp, 3), .offset = offset };
    }
    fn info(iv: Interval, out: *Io.Writer, slope: f64) !void {
        const names = [_]Str{ "one", "thousand", "million", "billion", "trillion", "quadrillion", "quintillion" };
        var buf: [600]u8 = undefined;
        if (iv.offset != 0) try out.print("{c}{s}", .{ if (iv.offset > 0) @as(u8, '-') else '+', try number(&buf, @abs(iv.offset), 12) });
        if (slope != 0) try out.print("{c}{s}x", .{ if (slope > 0) @as(u8, '-') else '+', try number(&buf, @abs(slope), 6) });
        if (@abs(iv.exponent) >= names.len) try out.print(" in 1e{d} units", .{3 * iv.exponent}) else if (iv.exponent != 0) try out.print(" in {s}{s}", .{ names[@abs(iv.exponent)], if (iv.exponent > 0) "s" else "ths" });
    }
};
fn number(buf: *[600]u8, value: f64, precision: usize) !Str {
    return (Format{ .printf = true, .precision = precision }).render(buf, value);
}
fn text(s: Image, font: *Font, pos: d.Point, source: Str) !void {
    var p = pos;
    var rest = source;
    while (@import("utf.zig").decode(rest)) |rune| {
        rest = rest[rune.width..];
        const g = try font.glyph(rune.value) orelse continue;
        g.render(s, p, s.r, 0xff);
        p.x += g.advance;
    }
}
fn ticks(s: Image, font: *Font, ink: Image, tr: Transform, r: Range, horizontal: bool, digit: i32) !Interval {
    const min = if (horizontal) real(digit * (if (r.lo < 0) @as(i32, 6) else 5)) / tr.scale.x else -real(font.height) / tr.scale.y;
    const iv = Interval.init(min, r) orelse return error.InvalidRange;
    const first = @ceil(r.lo / iv.step);
    const count = @floor(r.hi / iv.step) - first;
    var i: f64 = 0;
    while (i <= count and i <= real(@max(d.Dx(s.r), d.Dy(s.r)))) : (i += 1) {
        const coord = iv.step * (first + i);
        const value = iv.step * @floor((coord - iv.offset) / iv.step + 0.5) / iv.unit;
        var buf: [600]u8 = undefined;
        const num = try number(&buf, value, 6);
        const w = try font.stringWidth(num);
        if (horizontal) {
            const x = int(tr.origin.x + coord * tr.scale.x);
            const y = tr.frame.max.y;
            try mem.memline(s, Pt(x, y - 15), Pt(x, y), 1, 1, 0, ink, d.ZP, .SoverD);
            try text(s, font, Pt(x - @divTrunc(w, 2), y + 2), num);
        } else {
            const x = tr.frame.min.x - 1;
            const y = int(tr.origin.y + coord * tr.scale.y);
            try mem.memline(s, Pt(x + 15, y), Pt(x, y), 1, 1, 0, ink, d.ZP, .SoverD);
            try text(s, font, Pt(x - 2 - w, y - @divTrunc(font.height, 2)), num);
        }
    }
    return iv;
}

fn clipAxis(start: f64, delta: f64, lo: f64, hi: f64, times: *Range) bool {
    if (delta == 0) return start >= lo and start <= hi;
    const a = (lo - start) / delta;
    const b = (hi - start) / delta;
    times.lo = @max(times.lo, @min(a, b));
    times.hi = @min(times.hi, @max(a, b));
    return times.lo <= times.hi;
}
fn clipEntry(view: Bounds, p: Point, q: Point) ?f64 {
    const range = view.y;
    const y = p.y - view.slope * p.x;
    const dy = (q.y - view.slope * q.x) - y;
    var times = Range{ .lo = 0, .hi = 1 };
    if (!clipAxis(p.x, q.x - p.x, view.x.lo, view.x.hi, &times) or
        !clipAxis(y, dy, range.lo, range.hi, &times) or times.lo >= times.hi) return null;
    return times.lo;
}
// One contiguous portion of a path inside the viewport or the mouse's
// pick rectangle. Its first point may be partway along an original edge.
const Run = struct {
    points: []const Point,
    index: usize,
    start: Point,
    entry: f64,
    length: f64,
    fn knot(piece: Run, i: usize) Point {
        return if (i == 0) piece.start else piece.points[i];
    }
    fn at(piece: Run, t: f64) Point {
        const i: usize = @intFromFloat(t);
        const p = piece.knot(i);
        if (real(i) == t) return p;
        return p.add(piece.points[i + 1].sub(p).mul(t - real(i)));
    }
};
const Runs = struct {
    view: Bounds,
    points: []const Point,
    index: usize = 0,
    fn inside(r: Runs, p: Point) bool {
        const y = p.y - r.view.slope * p.x;
        return p.x >= r.view.x.lo and p.x <= r.view.x.hi and y >= r.view.y.lo and y <= r.view.y.hi;
    }
    fn next(r: *Runs) ?Run {
        const base = r.index;
        while (r.index + 1 < r.points.len) : (r.index += 1) {
            const path = r.points[r.index..];
            var p = path[0];
            var entry: f64 = 0;
            if (!r.inside(p)) {
                const start = clipEntry(r.view, p, path[1]) orelse continue;
                // Preserve out_length's rounding when the entry is after
                // several complete segments, then shorten the first edge.
                const before = real(r.index - base);
                entry = (before + 1 + start) - 1 - before;
                if (entry >= 1) continue;
                p = p.add(path[1].sub(p).mul(entry));
            }
            var i: usize = 1;
            while (i < path.len and r.inside(path[i])) : (i += 1) {}
            // in_length works backwards from the first point outside.
            const length = if (i == path.len) real(i - 1) else real(i) - (clipEntry(r.view, path[i], if (i == 1) p else path[i - 1]) orelse 1);
            const piece = Run{ .points = path, .index = r.index, .start = p, .entry = entry, .length = length };
            r.index += @max(1, @as(usize, @intFromFloat(@ceil(length))));
            return piece;
        }
        return null;
    }
};
fn stroke(s: Image, tr: Transform, ink: Image, path: Path, view: Bounds) !void {
    ink.fill(path.color);
    const radius: i32 = @intFromBool(path.thick);
    if (path.points.len == 1) {
        const p = tr.project(path.points[0]).pixel();
        if (d.ptinrect(p, tr.frame)) try mem.memellipse(s, p, 1 + radius, 1 + radius, -1, ink, d.ZP, .SoverD);
        return;
    }
    var runs = Runs{ .view = view, .points = path.points };
    runs.view.y = view.clipY();
    while (runs.next()) |piece| {
        var end = tr.project(piece.at(piece.length)).pixel();
        var i: usize = @intFromFloat(@ceil(piece.length));
        if (i == 0) try mem.memellipse(s, end, 1 + radius, 1 + radius, -1, ink, d.ZP, .SoverD);
        while (i > 0) {
            i -= 1;
            const p = tr.project(piece.knot(i)).pixel();
            try mem.memline(s, end, p, 1, 1, radius, ink, d.ZP, .SoverD);
            end = p;
        }
    }
}
fn border(s: Image, ink: Image, r: d.Rectangle) !void {
    const a = r.min;
    const b = Pt(r.max.x - 1, a.y);
    const c = d.subpt(r.max, Pt(1, 1));
    const e = Pt(a.x, c.y);
    for ([_]d.Point{ a, b, c, e }, [_]d.Point{ b, c, e, a }) |p, q| try mem.memline(s, p, q, 1, 1, 0, ink, d.ZP, .SoverD);
}
fn rounded(x: f64, tolerance: f64) f64 {
    const unit = pow10(@floor(@log10(tolerance)));
    return unit * @floor(x / unit + 0.5);
}
const Selection = struct {
    path: *Path,
    p: Point,
    t: f64,
    fn coords(sel: Selection, buf: []u8) !Str {
        var x: [600]u8 = undefined;
        var y: [600]u8 = undefined;
        return std.fmt.bufPrint(buf, "{s}\t{s}\n", .{ try number(&x, sel.p.x, 14), try number(&y, sel.p.y, 14) });
    }
    fn describe(sel: Selection, tr: Transform, buf: []u8, limit: usize) !Str {
        const dx = 1 / tr.scale.x;
        const dy = -1 / tr.scale.y;
        var tol: f64 = 1;
        if (@floor(sel.t) != sel.t) {
            const i: usize = @intFromFloat(sel.t);
            const v = sel.path.points[i + 1].sub(sel.path.points[i]);
            tol = @min(dx / @max(dx, @abs(v.x)), dy / @max(dy, @abs(v.y)));
        }
        var x: [600]u8 = undefined;
        var y: [600]u8 = undefined;
        var t: [600]u8 = undefined;
        const prefix = try std.fmt.bufPrint(buf, "({s},{s}) at t={s}", .{ try number(&x, rounded(sel.p.x, dx), 14), try number(&y, rounded(sel.p.y, dy), 14), try number(&t, rounded(sel.t, tol), 14) });
        if (sel.path.name.len == 0) return prefix;
        // say_where limits only the label. Negative printf precision
        // leaves it intact even if the coordinates overlap the ranges.
        const name = sel.path.name;
        const count = if (limit > prefix.len) @min(name.len, limit - prefix.len - 1) else name.len;
        const suffix = try std.fmt.bufPrint(buf[prefix.len..], " {s}", .{name[0..count]});
        return buf[0 .. prefix.len + suffix.len];
    }
};
// Work in graph coordinates with the same x/y weights as improve_pt.
// This also preserves the precision of interpolated coordinates in -l.
const Pick = struct {
    view: Bounds,
    center: Point,
    weight: Point,
    result: ?Selection = null,
    fn init(tr: Transform, pt: d.Point) Pick {
        const a = tr.inverse(d.addpt(pt, Pt(-6, 6)));
        const b = tr.inverse(d.addpt(pt, Pt(6, -6)));
        const x = Range{ .lo = a.x, .hi = b.x };
        const y = Range{ .lo = a.y - tr.slope * a.x, .hi = b.y - tr.slope * b.x };
        const wx = 2 / x.span();
        const wy = 2 / y.span();
        return .{
            .view = .{ .x = x, .y = y, .slope = tr.slope },
            .center = .{ .x = (x.lo + x.hi) * 0.5, .y = (y.lo + y.hi) * 0.5 },
            .weight = .{ .x = wx * wx, .y = wy * wy },
        };
    }
    fn flat(k: Pick, p: Point) Point {
        return .{ .x = p.x, .y = p.y - k.view.slope * p.x };
    }
    fn dot(k: Pick, p: Point, q: Point) f64 {
        return k.weight.x * p.x * q.x + k.weight.y * p.y * q.y;
    }
    fn distance(k: Pick, p: Point) f64 {
        const dxy = k.flat(p).sub(k.center);
        return k.dot(dxy, dxy);
    }
    fn improve(k: *Pick, path: *Path, piece: Run) void {
        var best = if (k.result) |sel| k.distance(sel.p) else 1e30;
        const end: usize = @intFromFloat(piece.length);
        if (end > 0 or piece.length == 0) {
            // With whole edges in the box, only their end knots compete.
            // The entry point itself competes only for a lone point.
            for (@as(usize, @intFromBool(end > 0))..end + 1) |i| {
                const p = piece.knot(i);
                const dist = k.distance(p);
                if (dist < best) {
                    best = dist;
                    k.result = .{ .path = path, .p = p, .t = real(piece.index + i) };
                }
            }
            return;
        }
        const a = k.flat(piece.start);
        const delta = k.flat(piece.points[1]).sub(a);
        const den = k.dot(delta, delta);
        var t = if (den == 0) 0 else @min(piece.length, -k.dot(a.sub(k.center), delta) / den);
        var p = piece.start.add(piece.points[1].sub(piece.start).mul(t));
        if (k.distance(p) >= best) return;
        if (piece.entry == 0 and t != @trunc(t)) {
            t = 0;
            p = piece.start;
        } else if (t < 1) t += piece.entry * (1 - t);
        k.result = .{ .path = path, .p = p, .t = real(piece.index) + t };
    }
};
fn select(paths: []const *Path, tr: Transform, pt: d.Point) ?Selection {
    var pick = Pick.init(tr, pt);
    var n = paths.len;
    while (n > 0) {
        n -= 1;
        const path = paths[n];
        var runs = Runs{ .view = pick.view, .points = path.points };
        if (path.points.len == 1 and runs.inside(path.points[0])) {
            pick.improve(path, .{ .points = path.points, .start = path.points[0], .entry = 0, .index = 0, .length = 0 });
        }
        while (runs.next()) |piece| pick.improve(path, piece);
    }
    if (pick.result) |sel| if (sel.t < 0 or !std.math.isFinite(sel.t)) return null;
    return pick.result;
}
const Edit = struct {
    path: *Path,
    change: union(enum) {
        color: u32,
        thick: bool,
        delete,
        move: Point,
        rotate: struct { center: Point, angle: f64 },
    },
    fn labelForUndo(e: Edit) Str {
        return switch (e.change) {
            .color => "uncolor",
            .thick => if (e.path.thick) "unthicken" else "unthin",
            .delete => "undelete",
            .move => "unmove",
            .rotate => "unrotate",
        };
    }
};
const Turn = struct {
    start: f64,
    angle: f64,
    fn direction(tr: Transform, pt: d.Point, center: Point) f64 {
        const v = tr.inverse(pt).sub(center);
        return if (v.x == 0 and v.y == 0) 0 else std.math.atan2(v.y, v.x);
    }
};
const Paint = enum {
    all,
    one,
    const count = palette.len - 1; // White is not a selectable patch.
    fn draw(s: Image, frame: d.Rectangle) void {
        const dy = @divTrunc(d.Dy(frame), @as(i32, count));
        var y = frame.min.y;
        for (palette[0..count]) |item| {
            const color = mem.decode(d.CMAP8, mem.encode(d.CMAP8, item[1]));
            paintRect(s, d.Rect(frame.max.x + 1, y, s.r.max.x, y + dy), color >> 8);
            y += dy;
        }
    }
    fn pick(mode: Paint, v: *Viewer, frame: d.Rectangle, p: d.Point) void {
        const dy = @divTrunc(d.Dy(frame), @as(i32, count));
        if (p.x <= frame.max.x or p.y < frame.min.y or dy <= 0) return;
        const index: usize = @intCast(@divTrunc(p.y - frame.min.y, dy));
        if (index >= count) return;
        const color = palette[index][1];
        if (mode == .all) {
            for (v.graph.paths.items) |path| path.color = color;
        } else if (v.selected) |sel| sel.path.color = color;
    }
};

const Viewer = struct {
    graph: Graph,
    view: Bounds,
    selected: ?Selection = null,
    previous: ?Point = null,
    top_right: i32 = 0,
    history: std.ArrayList(Edit) = .empty,
    preview: std.ArrayList(Point) = .empty,
    fn startPreview(v: *Viewer, a: Alloc, path: *Path) !void {
        v.preview.clearRetainingCapacity();
        try v.preview.appendSlice(a, path.points);
    }
    fn unselect(v: *Viewer) void {
        if (v.selected) |sel| v.previous = sel.p;
        v.selected = null;
    }
    fn undo(v: *Viewer, a: Alloc) !void {
        const action = v.history.pop() orelse return;
        const path = action.path;
        switch (action.change) {
            .color => |color| path.color = color,
            .thick => |thick| path.thick = thick,
            .delete => {
                // C prepends restored paths to its reverse-order list.
                try v.graph.paths.append(a, path);
                v.graph.include(path);
            },
            .move => |delta| {
                path.move(delta.mul(-1));
                if (v.selected) |*sel| {
                    v.previous = sel.p;
                    if (sel.path == path) sel.p = sel.p.sub(delta);
                }
            },
            .rotate => |r| {
                v.unselect();
                path.rotate(r.center, -r.angle);
            },
        }
    }
    fn edit(v: *Viewer, a: Alloc, action: EditAction) !void {
        const sel = v.selected orelse return;
        const path = sel.path;
        switch (action) {
            .thick => {
                try v.history.append(a, .{ .path = path, .change = .{ .thick = path.thick } });
                path.thick = !path.thick;
            },
            .recolor => try v.history.append(a, .{ .path = path, .change = .{ .color = path.color } }),
            .delete => {
                try v.history.append(a, .{ .path = path, .change = .delete });
                for (v.graph.paths.items, 0..) |candidate, i| {
                    if (candidate == path) {
                        _ = v.graph.paths.orderedRemove(i);
                        break;
                    }
                }
                v.graph.bounds = .{};
                for (v.graph.paths.items) |other| v.graph.include(other);
                v.unselect();
            },
            .undo => try v.undo(a),
            .rotate => try v.history.append(a, .{ .path = path, .change = .{ .rotate = .{ .center = sel.p, .angle = 0 } } }),
        }
    }
    fn draw(v: *Viewer, s: Image, font: *Font) !?Transform {
        s.fill(0xffffffff);
        const digit = try font.stringWidth("8");
        const tr = Transform.init(s.r, v.view, digit, font.height) orelse return null;
        var ink = try Image.init(s.a, d.Rect(0, 0, 1, 1), d.CMAP8);
        defer ink.deinit();
        ink.repl = true;
        ink.clipr = d.Rect(-0x3fffffff, -0x3fffffff, 0x3fffffff, 0x3fffffff);
        ink.fill(0xaaaaffff);
        try border(s, ink, d.insetrect(tr.frame, -1));
        const x = try ticks(s, font, ink, tr, v.view.x, true, digit);
        const y = try ticks(s, font, ink, tr, v.view.clipY(), false, digit);
        var buf: [1200]u8 = undefined;
        var out = Io.Writer.fixed(&buf);
        try out.writeByte('x');
        try x.info(&out, 0);
        try out.writeAll("; y");
        try y.info(&out, v.view.slope);
        const right = tr.frame.max.x - try font.stringWidth(out.buffered());
        v.top_right = right;
        try text(s, font, Pt(right, 1), out.buffered());
        // rd_fpolys prepends each path. The first input path is on top.
        var i = v.graph.paths.items.len;
        while (i > 0) {
            i -= 1;
            try stroke(s, tr, ink, v.graph.paths.items[i].*, v.view);
        }
        if (v.selected) |sel| {
            if (v.preview.items.len != 0) {
                // prepare_mv removes the old path with white ink. The
                // moving path stays above its neighbors until a redraw.
                var erase = sel.path.*;
                erase.color = 0xffffffff;
                erase.points = v.preview.items;
                try stroke(s, tr, ink, erase, v.view);
                try stroke(s, tr, ink, sel.path.*, v.view);
            }
            const p = tr.project(sel.p).pixel();
            if (d.ptinrect(p, tr.frame)) {
                ink.fill(0xff0000ff);
                try mem.memellipse(s, p, 2, 2, -1, ink, d.ZP, .SoverD);
                const width = @max(1, @divTrunc(try font.stringWidth("MMMg") + 3, 4));
                const limit: usize = @intCast(@max(0, @divTrunc(right - tr.frame.min.x, width)));
                const desc = try sel.describe(tr, &buf, @min(99, limit));
                const end = tr.frame.min.x + try font.stringWidth(desc);
                if (end > right) {
                    ink.fill(0xffffffff);
                    try mem.memimagedraw(s, d.Rect(right, 1, end, 1 + font.height), ink, d.ZP, null, d.ZP, .S);
                }
                try text(s, font, Pt(tr.frame.min.x, 1), desc);
            } else v.selected = null;
        }
        return tr;
    }
    fn recenter(v: *Viewer, tr: Transform, p: d.Point) void {
        const center = tr.inverse(p);
        const dx = center.x - (v.view.x.lo + v.view.x.hi) * 0.5;
        const dy = center.y - center.x * v.view.slope - (v.view.y.lo + v.view.y.hi) * 0.5;
        v.view.x.lo += dx;
        v.view.x.hi += dx;
        v.view.y.lo += dy;
        v.view.y.hi += dy;
    }
    fn square(v: *Viewer, tr: Transform) void {
        v.view.y = v.view.fullY();
        v.view.slope = 0;
        const unit = @max(1 / tr.scale.x, v.view.y.span() / real(d.Dy(tr.frame)));
        v.view = .{
            .x = v.view.x.expand(unit * real(d.Dx(tr.frame))),
            .y = v.view.y.expand(unit * real(d.Dy(tr.frame))),
        };
    }
};
const EditAction = enum { recolor, thick, delete, undo, rotate };
const Action = enum { zoom_in, zoom_out, unzoom, slant, unslant, square, recenter, recolor, restack, read, write, exit };
const labels = [_]Str{ "zoom in", "zoom out", "unzoom", "slant", "unslant", "square up", "recenter", "recolor", "restack", "read", "write", "exit" };

const Prompt = struct {
    action: Action,
    buf: [200]u8 = undefined,
    len: usize = 0,

    fn key(p: *Prompt, ch: u32) bool {
        if (ch == '\n' or ch == '\r') return true;
        if (ch == 8) {
            if (p.len > 0) {
                p.len -= 1;
                while (p.len > 0 and p.buf[p.len] & 0xc0 == 0x80) p.len -= 1;
            }
        } else if (ch != 0) {
            const utf = @import("utf.zig");
            p.len += utf.runetochar(p.buf[p.len..][0..utf.UTFmax], ch);
        }
        return p.len >= p.buf.len - 1 - @import("utf.zig").UTFmax;
    }
    fn draw(p: Prompt, s: Image, font: *Font, left: i32, right: i32, status: Str) !void {
        const width = @max(1, @divTrunc(try font.stringWidth("MMMg") + 3, 4));
        const prompt = "File:";
        const start = left + try font.stringWidth(prompt);
        var x = start;
        var shown: usize = 0;
        // Continue collecting the path even after the echoed name
        // reaches the axis labels at the right of the header.
        while (right - x >= width) {
            const rune = @import("utf.zig").decode(p.buf[shown..p.len]) orelse break;
            const glyph = try font.glyph(rune.value);
            if (glyph) |g| x += g.advance;
            shown += rune.width;
        }
        const end = @max(right, x + try font.stringWidth(status));
        paintRect(s, d.Rect(left, 1, end, 1 + font.height), 0xffffff);
        try text(s, font, Pt(left, 1), prompt);
        try text(s, font, Pt(start, 1), p.buf[0..shown]);
        try text(s, font, Pt(x, 1), status);
    }
};

fn paintRect(s: Image, area: d.Rectangle, rgb: u32) void {
    var r = area;
    if (!d.rectclip(&r, s.r)) return;
    var y = r.min.y;
    while (y < r.max.y) : (y += 1) {
        var x = r.min.x;
        while (x < r.max.x) : (x += 1) s.put(Pt(x, y), rgb);
    }
}

// libdraw/emenuhit centers the previously chosen row under the pointer.
const Popup = struct {
    rect: d.Rectangle,
    row: i32,
    selected: ?usize,
    button: u32,
    items: []const Str,
    fn open(s: Image, font: *Font, p: d.Point, last: usize, button: u32, items: []const Str, win: *window.Window) !Popup {
        var width: i32 = 0;
        for (items) |item| width = @max(width, try font.stringWidth(item));
        const row = font.height + 2;
        const height = row * @as(i32, @intCast(items.len));
        const dy = @as(i32, @intCast(last)) * row + @divTrunc(font.height, 2);
        const x = std.math.clamp(p.x - @divTrunc(width, 2), 4, @max(4, s.r.max.x - width - 4));
        const y = std.math.clamp(p.y - dy, 4, @max(4, s.r.max.y - height - 4));
        win.warp(Pt(x + @divTrunc(width, 2), y + dy + 1));
        return .{ .rect = d.Rect(x, y, x + width, y + height), .row = row, .selected = last, .button = button, .items = items };
    }
    fn hit(m: *Popup, p: d.Point) void {
        m.selected = if (d.ptinrect(p, d.insetrect(m.rect, 4))) @intCast(@divTrunc(p.y - m.rect.min.y, m.row)) else null;
    }
    fn draw(m: Popup, s: Image, font: *Font) !void {
        const back = mem.composite(0xaaffaaff, 0xffffffff, 0x3f, .SoverD);
        paintRect(s, d.insetrect(m.rect, -4), 0x88cc88);
        paintRect(s, d.insetrect(m.rect, -2), back >> 8);
        if (m.selected) |item| {
            const y = m.rect.min.y + @as(i32, @intCast(item)) * m.row;
            paintRect(s, d.insetrect(d.Rect(m.rect.min.x, y, m.rect.max.x, y + m.row), -2), 0x448844);
        }
        for (m.items, 0..) |item, i| {
            var p = Pt(@divTrunc(m.rect.min.x + m.rect.max.x - try font.stringWidth(item), 2), m.rect.min.y + @as(i32, @intCast(i)) * m.row);
            for (item) |ch| {
                const glyph = try font.glyph(ch) orelse continue;
                glyph.render(s, p, s.r, if (m.selected == i) back else 0xff);
                p.x += glyph.advance;
            }
        }
    }
};

const Gesture = struct {
    action: Action,
    start: ?d.Point = null,
    end: d.Point = d.ZP,
    fn rect(g: Gesture) d.Rectangle {
        return d.canonrect(.{ .min = g.start.?, .max = g.end });
    }
    fn draw(g: Gesture, s: Image) void {
        if (g.start == null) return;
        var r = g.rect();
        r.max.x = @max(r.min.x + 8, r.max.x);
        r.max.y = @max(r.min.y + 8, r.max.y);
        const inner = d.insetrect(r, 4);
        paintRect(s, d.Rect(r.min.x, r.min.y, r.max.x, inner.min.y), 0xff0000);
        paintRect(s, d.Rect(r.min.x, inner.max.y, r.max.x, r.max.y), 0xff0000);
        paintRect(s, d.Rect(r.min.x, inner.min.y, inner.min.x, inner.max.y), 0xff0000);
        paintRect(s, d.Rect(inner.max.x, inner.min.y, r.max.x, inner.max.y), 0xff0000);
    }
};
// Original gview and egetrect cursor masks.
const bullseye = cursor.scalecursor(.{ .offset = Pt(-7, -7), .clr = .{
    0x1F, 0xF8, 0x3F, 0xFC, 0x7F, 0xFE, 0xFB, 0xDF,
    0xF3, 0xCF, 0xE3, 0xC7, 0xFF, 0xFF, 0xFF, 0xFF,
    0xFF, 0xFF, 0xFF, 0xFF, 0xE3, 0xC7, 0xF3, 0xCF,
    0x7B, 0xDF, 0x7F, 0xFE, 0x3F, 0xFC, 0x1F, 0xF8,
}, .set = .{
    0x00, 0x00, 0x0F, 0xF0, 0x31, 0x8C, 0x21, 0x84,
    0x41, 0x82, 0x41, 0x82, 0x41, 0x82, 0x7F, 0xFE,
    0x7F, 0xFE, 0x41, 0x82, 0x41, 0x82, 0x41, 0x82,
    0x21, 0x84, 0x31, 0x8C, 0x0F, 0xF0, 0x00, 0x00,
} });
const sweep = cursor.scalecursor(.{ .offset = Pt(-7, -7), .clr = .{
    0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xE0, 0x07,
    0xE0, 0x07, 0xE0, 0x07, 0xE3, 0xF7, 0xE3, 0xF7,
    0xE3, 0xE7, 0xE3, 0xF7, 0xE3, 0xFF, 0xE3, 0x7F,
    0xE0, 0x3F, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
}, .set = .{
    0x00, 0x00, 0x7F, 0xFE, 0x40, 0x02, 0x40, 0x02,
    0x40, 0x02, 0x40, 0x02, 0x40, 0x02, 0x41, 0xE2,
    0x41, 0xC2, 0x41, 0xE2, 0x41, 0x72, 0x40, 0x38,
    0x40, 0x1C, 0x40, 0x0E, 0x7F, 0xE6, 0x00, 0x00,
} });

fn usage(name: Str) u8 {
    std.debug.print("Usage {s} [options] [infile]\n", .{name});
    std.debug.print(
        \\option ::= -W winsize | -l logfile | -m
        \\
        \\Read a polygonal line graph in an ASCII format (one x y pair per line, delimited
        \\by spaces with a label after each polyline), and view it interactively.  Use
        \\standard input if no infile is specified.
        \\Option -l specifies a file in which to log the coordinates of each point selected.
        \\(Clicking a point with button one selects it and displays its coordinates and
        \\the label of its polylone.)  Option -m allows polylines to be moved and rotated.
        \\The polyline labels can use the following color names:
    , .{});
    for (palette, 0..) |entry, i| std.debug.print("{s}{s:>8}", .{ if (i % 8 == 0) "\n" else "  ", entry[0] });
    std.debug.print("\n", .{});
    return 1;
}

pub fn run(io: Io, a: Alloc, env: *const std.process.Environ.Map, name: Str, argv: []const [:0]const u8) !u8 {
    var args = argv;
    var log: ?Io.File = null;
    defer if (log) |file| file.close(io);
    var move = false;
    var size: ?Size = null;
    while (args.len != 0 and args[0].len > 1 and args[0][0] == '-') {
        const opt = args[0];
        args = args[1..];
        if (std.mem.eql(u8, opt, "--")) break;
        for (opt[1..], 2..) |flag, i| switch (flag) {
            'm' => move = true,
            'l', 'W' => {
                const arg = if (i < opt.len) opt[i..] else blk: {
                    if (args.len == 0) return usage(name);
                    defer args = args[1..];
                    break :blk args[0];
                };
                if (flag == 'W') size = Size.parse(arg) catch return usage(name) else {
                    if (log) |file| file.close(io);
                    log = Io.Dir.cwd().createFile(io, arg, .{}) catch null;
                }
                break;
            },
            else => return usage(name),
        };
    }
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const storage = arena.allocator();
    const path = if (args.len == 0) "-" else args[0];
    var graph = Graph{};
    const bad = graph.load(io, storage, path) catch |err| {
        if (err == error.OutOfMemory or err == error.Canceled) return err;
        std.debug.print("Cannot read input file {s}\n", .{path});
        return 1;
    };
    if (bad != 0) {
        std.debug.print("Bad syntax at line {d} in input file\n", .{bad});
        return 1;
    }
    var v = Viewer{ .graph = graph, .view = graph.fit() };
    const dims = size orelse try window.initialSize(io, a, env);
    var win: window.Window = undefined;
    try win.openResizable(io, a, env, "gview", dims.w, dims.h);
    defer win.close();
    var s = try Image.init(a, d.Rect(0, 0, dims.w, dims.h), d.XRGB32);
    defer s.deinit();
    var font = try Font.open(io, a, "*default*");
    defer font.deinit();
    var prompt: ?Prompt = null;
    var menu: ?Popup = null;
    var last: usize = 0;
    var edit_last: usize = 0;
    var edits = [_]Str{ "recolor", "thick", "delete", "can't undo", "rotate" };
    var paint: ?Paint = null;
    var rotating = false;
    var turn: ?Turn = null;
    var drag_start: ?Point = null;
    var pending: ?Gesture = null;
    var wait_release = false;
    var held: ?i64 = null;
    var dirty = true;
    var transform: ?Transform = null;
    while (true) {
        if (dirty) {
            transform = try v.draw(s, &font);
            if (paint != null) if (transform) |tr| Paint.draw(s, tr.frame);
            if (prompt) |entry| if (transform) |tr| try entry.draw(s, &font, tr.frame.min.x, v.top_right, "");
            if (menu) |popup| try popup.draw(s, &font);
            if (pending) |g| g.draw(s);
            try win.present(s);
            dirty = false;
        }
        switch (try win.event()) {
            .close => return 0,
            .expose => try win.present(s),
            .ignored => if (win.takeResize()) |next| {
                const image = try Image.init(a, d.Rect(0, 0, next.w, next.h), d.XRGB32);
                s.deinit();
                s = image;
                v.preview.clearRetainingCapacity();
                menu = null;
                pending = null;
                paint = null;
                rotating = false;
                turn = null;
                drag_start = null;
                wait_release = false;
                try win.setCursor(null);
                held = null;
                dirty = true;
            },
            .key => |ch| if (prompt) |*entry| {
                var msg: [80]u8 = undefined;
                var status: Str = "";
                const done = entry.key(ch);
                if (done) {
                    const filename = entry.buf[0..entry.len];
                    if (entry.action == .read) {
                        if (v.graph.load(io, storage, filename)) |line| {
                            if (line == 0) {
                                prompt = null;
                                dirty = true;
                                continue;
                            }
                            status = try std.fmt.bufPrint(&msg, " - error line {d}", .{line});
                        } else |err| switch (err) {
                            error.OutOfMemory, error.Canceled => return err,
                            else => status = " - can't read",
                        }
                    } else {
                        v.graph.save(io, filename) catch |err| switch (err) {
                            error.Canceled => return err,
                            else => status = " - can't write",
                        };
                    }
                }
                if (transform) |tr| try entry.draw(s, &font, tr.frame.min.x, v.top_right, status);
                try win.present(s);
                if (done) prompt = null;
            },
            .mouse => |m| {
                if (prompt != null) continue;
                const p = Pt(m.x, m.y);
                if (wait_release) {
                    wait_release = m.buttons != 0;
                } else if (paint) |mode| {
                    if (m.buttons == 0) continue;
                    const required: u32 = if (mode == .all) 4 else 2;
                    if (m.buttons == required) if (transform) |tr| mode.pick(&v, tr.frame, p);
                    paint = null;
                    wait_release = true;
                    dirty = true;
                } else if (rotating) {
                    if (turn == null and m.buttons == 0) continue;
                    if (v.selected) |sel| {
                        const tr = transform orelse continue;
                        const angle = Turn.direction(tr, p, sel.p);
                        if (turn) |*r| {
                            sel.path.rotate(sel.p, angle - r.angle);
                            r.angle = angle;
                            v.history.items[v.history.items.len - 1].change.rotate.angle = angle - r.start;
                            dirty = true;
                        } else if (m.buttons == 2) {
                            try v.startPreview(storage, sel.path);
                            turn = .{ .start = angle, .angle = angle };
                        }
                    }
                    if (m.buttons & 2 == 0 or turn == null) {
                        if (turn != null) if (v.selected) |sel| {
                            v.previous = sel.p;
                        };
                        rotating = false;
                        turn = null;
                        wait_release = m.buttons != 0;
                    }
                } else if (pending) |*g| {
                    if (m.buttons == 0 and g.start == null) continue;
                    if (m.buttons == 4 and g.action != .recenter) {
                        if (g.start == null) g.start = p;
                        g.end = p;
                    } else {
                        if (transform) |tr| {
                            if (g.action == .recenter and m.buttons == 4) v.recenter(tr, p) else if (m.buttons == 0 and g.start != null) v.view = tr.zoom(g.rect(), g.action == .zoom_out) orelse v.view;
                        }
                        pending = null;
                        wait_release = m.buttons != 0;
                        try win.setCursor(null);
                    }
                    dirty = true;
                } else if (menu) |*popup| {
                    popup.hit(p);
                    if (m.buttons & popup.button == 0) {
                        if (m.buttons == 0) if (popup.selected) |idx| {
                            v.preview.clearRetainingCapacity();
                            if (popup.button == 2) {
                                edit_last = idx;
                                const action: EditAction = @fromBackingInt(@intCast(idx));
                                try v.edit(storage, action);
                                if (action == .recolor) paint = .one;
                                if (action == .rotate) rotating = true;
                            } else {
                                last = idx;
                                const action: Action = @fromBackingInt(@intCast(idx));
                                switch (action) {
                                    .zoom_in, .zoom_out, .recenter => {
                                        pending = .{ .action = action };
                                        try win.setCursor(if (action == .recenter) bullseye else sweep);
                                    },
                                    .unzoom => v.view = v.graph.fit(),
                                    .slant => if (v.selected) |sel| if (v.previous) |prev| v.view.slant(prev, sel.p),
                                    .unslant => {
                                        v.view.y = v.view.fullY();
                                        v.view.slope = 0;
                                        v.view.upper_anchor = false;
                                    },
                                    .square => if (transform) |tr| v.square(tr),
                                    .recolor => paint = .all,
                                    .restack => std.mem.reverse(*Path, v.graph.paths.items),
                                    .read, .write => {
                                        v.unselect();
                                        prompt = .{ .action = action };
                                    },
                                    .exit => return 0,
                                }
                            }
                        };
                        menu = null;
                    }
                    dirty = true;
                } else if (m.buttons & 2 != 0 and held == null) {
                    const sel = v.selected orelse continue;
                    edits[1] = if (sel.path.thick) "thin" else "thick";
                    edits[3] = if (v.history.getLastOrNull()) |action| action.labelForUndo() else "can't undo";
                    menu = try Popup.open(s, &font, p, edit_last, 2, edits[0..if (move) @as(usize, 5) else 4], &win);
                    dirty = true;
                } else if (m.buttons & 4 != 0 and held == null) {
                    menu = try Popup.open(s, &font, p, last, 4, &labels, &win);
                    held = null;
                    dirty = true;
                } else if (transform) |tr| {
                    const now = Io.Timestamp.now(io, .awake).toMilliseconds();
                    if (held) |since| {
                        if (move and now - since >= 400) if (v.selected) |*sel| {
                            if (drag_start == null) {
                                drag_start = sel.p;
                                try v.startPreview(storage, sel.path);
                                v.previous = sel.p;
                                try v.history.append(storage, .{ .path = sel.path, .change = .{ .move = .{ .x = 0, .y = 0 } } });
                            }
                            const q = tr.inverse(p);
                            sel.path.move(q.sub(sel.p));
                            v.history.items[v.history.items.len - 1].change.move = q.sub(drag_start.?);
                            sel.p = q;
                            dirty = true;
                        };
                        if (m.buttons & 1 == 0) {
                            held = null;
                            drag_start = null;
                        }
                    } else if (m.buttons & 1 != 0) {
                        if (v.selected) |previous| v.previous = previous.p;
                        v.preview.clearRetainingCapacity();
                        v.selected = select(v.graph.paths.items, tr, p);
                        held = now;
                        dirty = true;
                        if (v.selected) |sel| if (log) |file| {
                            var buf: [100]u8 = undefined;
                            try file.writeStreamingAll(io, try sel.coords(&buf));
                        };
                    }
                }
            },
        }
    }
}

test "gview reads quoted names, blank labels and an unterminated final polyline" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var graph = Graph{};
    try t.expectEqual(0, try graph.read(arena.allocator(), "-1e1 0\r\n2 +1.5\n\"plot Thick Dkgreen Blue\" \r\n9 7\n\n.1-2"));
    const paths = graph.paths.items;
    try t.expectEqual(3, paths.len);
    try t.expectEqual(2, paths[0].points.len);
    try t.expectEqualStrings("plot Thick Dkgreen Blue", paths[0].name);
    try t.expect(paths[0].thick);
    try t.expectEqual(0x009900ff, paths[0].color);
    try t.expectEqualStrings("", paths[1].name);
    try t.expectEqual(Point{ .x = 0.1, .y = -2 }, paths[2].points[0]);
    try t.expectEqual(Range{ .lo = -10, .hi = 9 }, graph.bounds.x);
}
test "gview reports the physical error line and preserves complete paths" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    for ([_]Str{ "\n", "1 2\nthree words\n", "1 2\nRed\nbad\n", "1 2\nRed\n4 5\n\"x\"junk\n" }, 1..) |bad, line| {
        var graph = Graph{};
        try t.expectEqual(line, try graph.read(arena.allocator(), bad));
        try t.expectEqual(@as(usize, @intFromBool(line > 2)), graph.paths.items.len);
    }
}
test "gview ticks use engineering units and shift narrow large ranges" {
    const t = std.testing;
    try t.expectEqual(Range{ .lo = -0.5, .hi = 10.5 }, (Range{ .lo = 0, .hi = 10 }).fit());
    const iv = Interval.init(0.00016, .{ .lo = 0, .hi = 0.002 }).?;
    try t.expectApproxEqAbs(0.0002, iv.step, 1e-12);
    try t.expectEqual(-1, iv.exponent);
    const shifted = Interval.init(1.1, .{ .lo = 5001, .hi = 5028 }).?;
    try t.expectEqual(5000, shifted.offset);
    var buf: [100]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    try shifted.info(&out, 0);
    try iv.info(&out, 0);
    try t.expectEqualStrings("-5000 in thousandths", out.buffered());
}
test "gview renders in reverse input order and selects knots and interpolated points" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var graph = Graph{};
    try t.expectEqual(0, try graph.read(arena.allocator(), "0 0\n10 10\n\"Red Thick\"\n0 0\n10 10\nBlue\n0 10\nGreen\n"));
    var viewer = Viewer{ .graph = graph, .view = graph.fit() };
    var s = try Image.init(t.allocator, d.Rect(0, 0, 600, 400), d.XRGB32);
    defer s.deinit();
    var font = try Font.open(t.io, t.allocator, "*default*");
    defer font.deinit();
    const tr = (try viewer.draw(s, &font)).?;
    const mid = tr.project(.{ .x = 5, .y = 5 }).pixel();
    try t.expectEqual(0xff0000ff, s.rgba(mid));
    try t.expectEqual(0x00ff00ff, s.rgba(tr.project(.{ .x = 0, .y = 10 }).pixel()));
    const hit = select(graph.paths.items, tr, mid).?;
    try t.expectApproxEqAbs(0.5, hit.t, 0.003);
    const knot = select(graph.paths.items, tr, tr.project(.{ .x = 0, .y = 10 }).pixel()).?;
    var buf: [100]u8 = undefined;
    try t.expectEqualStrings("0\t10\n", try knot.coords(&buf));
    try t.expectEqualStrings("(0,10) at t=0 Green", try knot.describe(tr, &buf, 4));
    try t.expectEqualStrings("(0,10) at t=0 Gr", try knot.describe(tr, &buf, 16));
    try t.expect(select(graph.paths.items, tr, d.ZP) == null);
    viewer.selected = knot;
    _ = try viewer.draw(s, &font);
    try t.expectEqual(0xff0000ff, s.rgba(tr.project(knot.p).pixel()));
    try t.expect(Transform.init(d.Rect(0, 0, 20, 10), graph.fit(), 8, 15) == null);
}

test "gview zoom uses integer scale ratios and pixel centers" {
    const t = std.testing;
    const tr = Transform{ .frame = d.Rect(20, 10, 520, 310), .origin = .{ .x = 20, .y = 310 }, .scale = .{ .x = 10, .y = -10 }, .slope = 0 };
    const r = d.Rect(40, 35, 230, 205);
    const zoomed = tr.zoom(r, false).?;
    try t.expectEqual(Range{ .lo = 2.05, .hi = 21.05 }, zoomed.x);
    try t.expectEqual(Range{ .lo = 10.45, .hi = 27.45 }, zoomed.y);
    const out = tr.zoom(r, true).?;
    try t.expectEqual(Range{ .lo = -3.95, .hi = 108.05 }, out.x);
    try t.expectEqual(Range{ .lo = -10.55, .hi = 32.45 }, out.y);
    try t.expect(tr.zoom(d.Rect(4, 5, 4, 30), true) == null);
}
test "gview slant keeps both selected data points level and round trips mouse coordinates" {
    const t = std.testing;
    const r = Range{ .lo = 0, .hi = 10 };
    for ([_]f64{ 1, -1 }) |sign| {
        var view = Bounds{ .x = r, .y = r };
        const p = Point{ .x = 2, .y = 4 };
        const q = Point{ .x = 5, .y = 4 + 3 * sign };
        view.slant(p, q);
        const tr = Transform.init(d.Rect(0, 0, 600, 400), view, 9, 15).?;
        try t.expectApproxEqAbs(tr.project(p).y, tr.project(q).y, 1e-10);
        const here = tr.project(tr.inverse(Pt(300, 200)));
        try t.expectApproxEqAbs(300.5, here.x, 1e-10);
        try t.expectApproxEqAbs(200.5, here.y, 1e-10);
        try t.expectEqual(sign, tr.zoom(d.Rect(60, 40, 300, 200), false).?.slope);
    }
}

test "gview undo follows its path through deletion and restacking" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var graph = Graph{};
    try t.expectEqual(0, try graph.read(a, "0 0\n1 1\nRed\n2 2\nBlue\n3 3\nGray\n"));
    var v = Viewer{ .graph = graph, .view = graph.fit() };
    const first = graph.paths.items[0];
    const next = graph.paths.items[1];
    v.selected = .{ .path = first, .p = first.points[0], .t = 0 };
    try v.edit(a, .recolor);
    const frame = d.Rect(40, 20, 580, 380);
    Paint.one.pick(&v, frame, Pt(590, 20 + 6 * 24));
    try t.expectEqual(0x00ff00ff, first.color);
    try v.edit(a, .thick);
    try t.expectEqualStrings("unthicken", v.history.getLast().labelForUndo());
    try v.edit(a, .delete);
    try t.expect(v.selected == null);
    try t.expectEqual(2, v.graph.paths.items.len);
    try t.expectEqual(2, v.graph.bounds.x.lo);
    v.selected = .{ .path = next, .p = next.points[0], .t = 0 };
    try v.edit(a, .undo);
    try t.expectEqual(first, v.graph.paths.getLast());
    try t.expectEqual(0, v.graph.bounds.x.lo);
    std.mem.reverse(*Path, v.graph.paths.items);
    try v.edit(a, .undo);
    try t.expect(!first.thick);
    try v.edit(a, .undo);
    try t.expectEqual(0xff0000ff, first.color);
    try t.expectEqual(next, v.selected.?.path);
    try t.expectEqual(0, v.history.items.len);
    Paint.all.pick(&v, frame, Pt(590, 20 + 14 * 24));
    for (v.graph.paths.items) |path| try t.expectEqual(0xff, path.color);
}
test "gview undo preserves selection after move but clears it after rotation" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var graph = Graph{};
    try t.expectEqual(0, try graph.read(a, "2 3\n5 3\nRed\n"));
    var v = Viewer{ .graph = graph, .view = graph.fit() };
    const path = graph.paths.items[0];
    const p = path.points[0];
    const delta = Point{ .x = 3, .y = 4 };
    path.move(delta);
    v.selected = .{ .path = path, .p = p.add(delta), .t = 0 };
    try v.history.append(a, .{ .path = path, .change = .{ .move = delta } });
    try v.edit(a, .undo);
    try t.expectEqual(p, v.selected.?.p);
    try v.edit(a, .rotate);
    const angle = std.math.pi / 2.0;
    path.rotate(p, angle);
    v.history.items[0].change.rotate.angle = angle;
    try t.expectEqual(6, path.points[1].y);
    try v.edit(a, .undo);
    try t.expect(v.selected == null);
    try t.expectApproxEqAbs(5, path.points[1].x, 1e-12);
    try t.expectApproxEqAbs(3, path.points[1].y, 1e-12);
}

test "gview saves edited labels in input order without mutating the displayed names" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var graph = Graph{};
    try t.expectEqual(0, try graph.read(a, "-0.125 0.3333333333333333\n\"Blueberry Thick Thick\"\n12 3\nRed\n0 0\n"));
    const paths = graph.paths.items;
    paths[0].color = 0xff0000ff;
    paths[0].thick = false;
    paths[1].color = 0x0000ffff;
    paths[1].thick = true;
    var out = Io.Writer.Allocating.init(a);
    try graph.write(&out.writer);
    try t.expectEqualStrings("-0.125\t0.333333333333\n\"Red blueberry  \"\n12\t3\n\"Thick Blue \"\n0\t0\n\"\"\n", out.written());
    try t.expectEqualStrings("Blueberry Thick Thick", paths[0].name);
    var copy = Graph{};
    try t.expectEqual(0, try copy.read(a, out.written()));
    for (paths, copy.paths.items) |path, reloaded| {
        try t.expectEqual(path.thick, reloaded.thick);
        try t.expectEqual(path.color, reloaded.color);
    }
}
test "gview retains long unmodified labels and bounds rewritten names" {
    const t = std.testing;
    const name: [300]u8 = @splat('a');
    var path = Path.init(&.{}, &name);
    var buf: [255]u8 = undefined;
    try t.expectEqualStrings(&name, path.outputName(&buf));
    path.thick = true;
    const changed = path.outputName(&buf);
    try t.expectEqualStrings("Thick ", changed[0..6]);
    try t.expectEqualStrings(name[0..249], changed[6..]);
}
test "gview prompt accepts UTF-8 names and backs up by a full character" {
    const t = std.testing;
    var p = Prompt{ .action = .read };
    for ([_]u32{ 'a', '地', 'Ω', 8, 'x' }) |c| try t.expect(!p.key(c));
    try t.expect(p.key('\n'));
    try t.expectEqualStrings("a地x", p.buf[0..p.len]);
    p.len = 0;
    for (0..194) |_| try t.expect(!p.key('a'));
    try t.expect(p.key('地'));
    try t.expectEqual(197, p.len);
}

test "gview ranks complete knots inside the pick box before projections" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var graph = Graph{};
    try t.expectEqual(0, try graph.read(arena.allocator(), "0 0\n.06 .06\n1 8\n3 3\n10 10\nRed\n10 0\nBlue\n"));
    const tr = Transform.init(d.Rect(0, 0, 600, 400), graph.fit(), 9, 15).?;
    const knot = select(graph.paths.items, tr, Pt(72, 365)).?;
    try t.expectEqual(1, knot.t);
    try t.expectEqual(Point{ .x = 0.06, .y = 0.06 }, knot.p);
    const hit = select(graph.paths.items, tr, Pt(95, 240)).?;
    var buf: [100]u8 = undefined;
    try t.expectEqualStrings("0.49936815834264\t3.7712586991921\n", try hit.coords(&buf));
}
test "gview finds disjoint visible portions without changing the input vertices" {
    const t = std.testing;
    const r = Range{ .lo = 0, .hi = 4 };
    const points = [_]Point{ .{ .x = -4, .y = 2 }, .{ .x = 2, .y = 2 }, .{ .x = 8, .y = 2 }, .{ .x = 8, .y = 3 }, .{ .x = -4, .y = 3 } };
    var runs = Runs{ .view = .{ .x = r, .y = r }, .points = &points };
    const a = runs.next().?;
    try t.expectEqual(0, a.index);
    try t.expectApproxEqAbs(0, a.start.x, 1e-12);
    try t.expectApproxEqAbs(4, a.at(a.length).x, 1e-12);
    const b = runs.next().?;
    try t.expectEqual(3, b.index);
    try t.expectApproxEqAbs(4, b.start.x, 1e-12);
    try t.expectApproxEqAbs(0, b.at(b.length).x, 1e-12);
    try t.expect(runs.next() == null);
}
