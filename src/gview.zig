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
const Menu = @import("viewmenu.zig").Menu;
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
const Bounds = struct { x: Range = .{}, y: Range = .{} };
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
    paths: std.ArrayList(Path) = .empty,
    bounds: Bounds = .{},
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
            try g.paths.append(a, Path.init(points.items, name));
            for (points.items) |p| {
                g.bounds.x.include(p.x);
                g.bounds.y.include(p.y);
            }
            points = .empty;
        }
        return 0;
    }
    fn fit(g: Graph) Bounds {
        return .{ .x = g.bounds.x.fit(), .y = g.bounds.y.fit() };
    }
};

const Transform = struct {
    frame: d.Rectangle,
    origin: Point,
    scale: Point,
    fn init(screen: d.Rectangle, view: Bounds, digit: i32, height: i32) ?Transform {
        const left = digit * (if (view.y.lo < 0) @as(i32, 5) else 4) + 3;
        const frame = d.Rect(screen.min.x + left, screen.min.y + height + 3, screen.max.x - 2 * digit - 1, screen.max.y - height - 3);
        if (d.Dx(frame) <= 0 or d.Dy(frame) <= 0) return null;
        const s = Point{ .x = real(d.Dx(frame)) / view.x.span(), .y = -real(d.Dy(frame)) / view.y.span() };
        const origin = Point{ .x = real(frame.min.x) - s.x * view.x.lo, .y = real(frame.min.y) - s.y * view.y.hi };
        if (!(s.x > 0 and s.y < 0) or !std.math.isFinite(origin.x) or !std.math.isFinite(origin.y)) return null;
        return .{ .frame = frame, .origin = origin, .scale = s };
    }
    fn project(t: Transform, p: Point) Point {
        return .{ .x = t.origin.x + t.scale.x * p.x, .y = t.origin.y + t.scale.y * p.y };
    }
    fn inverse(t: Transform, p: d.Point) Point {
        return .{ .x = (real(p.x) + 0.5 - t.origin.x) / t.scale.x, .y = (real(p.y) + 0.5 - t.origin.y) / t.scale.y };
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
    fn info(iv: Interval, out: *Io.Writer) !void {
        const names = [_]Str{ "one", "thousand", "million", "billion", "trillion", "quadrillion", "quintillion" };
        var buf: [600]u8 = undefined;
        if (iv.offset != 0) try out.print("{c}{s}", .{ if (iv.offset > 0) @as(u8, '-') else '+', try number(&buf, @abs(iv.offset), 12) });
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
fn stroke(s: Image, tr: Transform, ink: Image, path: Path) !void {
    ink.fill(path.color);
    const radius: i32 = @intFromBool(path.thick);
    if (path.points.len == 1) {
        const p = tr.project(path.points[0]).pixel();
        if (d.ptinrect(p, tr.frame)) try mem.memellipse(s, p, 1 + radius, 1 + radius, -1, ink, d.ZP, .SoverD);
        return;
    }
    var i = path.points.len - 1;
    while (i > 0) : (i -= 1) {
        const p = tr.project(path.points[i]);
        const delta = tr.project(path.points[i - 1]).sub(p);
        var times = Range{ .lo = 0, .hi = 1 };
        if (!clipAxis(p.x, delta.x, real(tr.frame.min.x), real(tr.frame.max.x), &times) or
            !clipAxis(p.y, delta.y, real(tr.frame.min.y), real(tr.frame.max.y), &times)) continue;
        try mem.memline(s, p.add(delta.mul(times.lo)).pixel(), p.add(delta.mul(times.hi)).pixel(), 1, 1, radius, ink, d.ZP, .SoverD);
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
fn select(paths: []Path, tr: Transform, pt: d.Point) ?Selection {
    const click = Point{ .x = real(pt.x) + 0.5, .y = real(pt.y) + 0.5 };
    var best: f64 = std.math.inf(f64);
    var result: ?Selection = null;
    var n = paths.len;
    while (n > 0) {
        n -= 1;
        const path = &paths[n];
        for (path.points, 0..) |p, i| {
            const a = tr.project(p).sub(click);
            var v = a;
            var q = p;
            var t = real(i);
            // A knot in the 12-pixel pick box takes precedence over
            // the projection onto either adjacent segment.
            if (@abs(a.x) > 6 or @abs(a.y) > 6) {
                if (i + 1 == path.points.len) continue;
                const next = path.points[i + 1];
                const b = tr.project(next).sub(click);
                if (@abs(b.x) <= 6 and @abs(b.y) <= 6) continue;
                const delta = b.sub(a);
                var times = Range{ .lo = 0, .hi = 1 };
                if (!clipAxis(a.x, delta.x, -6, 6, &times) or !clipAxis(a.y, delta.y, -6, 6, &times)) continue;
                const den = delta.x * delta.x + delta.y * delta.y;
                if (den == 0) continue;
                const f = std.math.clamp(-(a.x * delta.x + a.y * delta.y) / den, times.lo, times.hi);
                v = a.add(delta.mul(f));
                q = p.add(next.sub(p).mul(f));
                t += f;
            }
            const dist = v.x * v.x + v.y * v.y;
            if (dist < best) {
                best = dist;
                result = .{ .path = path, .p = q, .t = t };
            }
        }
    }
    return result;
}

const Viewer = struct {
    graph: Graph,
    view: Bounds,
    selected: ?Selection = null,
    fn draw(v: Viewer, s: Image, font: *Font) !?Transform {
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
        const y = try ticks(s, font, ink, tr, v.view.y, false, digit);
        var buf: [1200]u8 = undefined;
        var out = Io.Writer.fixed(&buf);
        try out.writeByte('x');
        try x.info(&out);
        try out.writeAll("; y");
        try y.info(&out);
        const right = tr.frame.max.x - try font.stringWidth(out.buffered());
        try text(s, font, Pt(right, 1), out.buffered());
        // rd_fpolys prepends each path. The first input path is on top.
        var i = v.graph.paths.items.len;
        while (i > 0) {
            i -= 1;
            try stroke(s, tr, ink, v.graph.paths.items[i]);
        }
        if (v.selected) |sel| {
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
            }
        }
        return tr;
    }
    fn square(v: *Viewer, tr: Transform) void {
        const unit = @max(1 / tr.scale.x, -1 / tr.scale.y);
        v.view = .{
            .x = v.view.x.expand(unit * real(d.Dx(tr.frame))),
            .y = v.view.y.expand(unit * real(d.Dy(tr.frame))),
        };
    }
};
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
    const data = if (std.mem.eql(u8, path, "-")) blk: {
        var buf: [8192]u8 = undefined;
        var stream = Io.File.stdin().readerStreaming(io, &buf);
        break :blk try stream.interface.allocRemaining(storage, .unlimited);
    } else Io.Dir.cwd().readFileAlloc(io, path, storage, .unlimited) catch {
        std.debug.print("Cannot read input file {s}\n", .{path});
        return 1;
    };
    var graph = Graph{};
    const bad = try graph.read(storage, data);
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
    const items = [_]Str{ "unzoom", "square up", "restack", "exit" };
    var menu: ?Menu = null;
    var held: ?i64 = null;
    var dirty = true;
    var transform: ?Transform = null;
    while (true) {
        if (dirty) {
            transform = try v.draw(s, &font);
            if (menu) |popup| try popup.draw(s, &font, 0);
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
                menu = null;
                held = null;
                dirty = true;
            },
            .mouse => |m| {
                const p = Pt(m.x, m.y);
                if (menu) |*popup| {
                    popup.hit(p);
                    if (m.buttons & 4 == 0) {
                        if (m.buttons == 0) if (popup.selected) |index| switch (index) {
                            0 => v.view = graph.fit(),
                            1 => if (transform) |tr| v.square(tr),
                            2 => {
                                std.mem.reverse(Path, graph.paths.items);
                                v.selected = null;
                            },
                            3 => return 0,
                            else => unreachable,
                        };
                        menu = null;
                    }
                    dirty = true;
                } else if (m.buttons & 4 != 0) {
                    menu = Menu.open(s, p, 4, 0, items.len, &items, &font);
                    held = null;
                    dirty = true;
                } else if (transform) |tr| {
                    const now = Io.Timestamp.now(io, .awake).toMilliseconds();
                    if (held) |since| {
                        if (move and now - since >= 400) if (v.selected) |*sel| {
                            const q = tr.inverse(p);
                            const delta = q.sub(sel.p);
                            for (sel.path.points) |*point| point.* = point.add(delta);
                            sel.p = q;
                            dirty = true;
                        };
                        if (m.buttons & 1 == 0) held = null;
                    } else if (m.buttons & 1 != 0) {
                        v.selected = select(graph.paths.items, tr, p);
                        held = now;
                        dirty = true;
                        if (v.selected) |sel| if (log) |file| {
                            var buf: [100]u8 = undefined;
                            try file.writeStreamingAll(io, try sel.coords(&buf));
                        };
                    }
                }
            },
            else => {},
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
    try shifted.info(&out);
    try iv.info(&out);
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
