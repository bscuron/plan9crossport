// SFNT TrueType outlines. This reader uses unhinted horizontal metrics and
// maps Unicode scalar values through format 4 and 12 cmap subtables.
const Ttf = @This();
const Cff = @import("cff.zig");
const std = @import("std");
const Io = std.Io;
const Alloc = std.mem.Allocator;
const Str = []const u8;
const font = @import("font.zig");
const draw = @import("draw.zig");
const mem = @import("memdraw.zig");
const Map = std.AutoHashMapUnmanaged(u21, u16);
const Blocks = std.StaticBitSet(0x110000 / 32);
cff: ?Cff = null,
glyf: Str,
loca: Str,
hmtx: Str,
long_offsets: bool,
n: u16,
metrics: u16,
units: u16,
up: i32,
down: i32,
mapping: Map = .empty,
blocks: Blocks = .empty,

fn take(s: Str, offset: usize, n: usize) !Str {
    if (offset > s.len or n > s.len - offset) return error.BadTrueType;
    return s[offset..][0..n];
}
fn read(comptime T: type, s: Str, i: usize) !T {
    const bytes = try take(s, i, @sizeOf(T));
    return std.mem.readInt(T, bytes[0..@sizeOf(T)], .big);
}
fn table(file: Str, base: usize, name: *const [4]u8) !Str {
    const n = try read(u16, file, base + 4);
    for (0..n) |i| {
        const dir = try take(file, base + 12 + i * 16, 16);
        if (std.mem.eql(u8, dir[0..4], name)) return take(file, try read(u32, dir, 8), try read(u32, dir, 12));
    }
    return error.MissingTable;
}
pub fn open(io: Io, a: Alloc, path: Str, index: usize) !Ttf {
    const file = try Io.Dir.cwd().readFileAlloc(io, path, a, .limited(64 << 20));
    return parse(a, file, index);
}
pub fn parse(a: Alloc, file: Str, index: usize) !Ttf {
    return parseSfnt(a, file, index, true);
}
/// CID-keyed PDF subsets address glyph IDs directly and may omit cmap.
pub fn parseIndexed(a: Alloc, file: Str) !Ttf {
    return parseSfnt(a, file, 0, false);
}
fn parseSfnt(a: Alloc, file: Str, index: usize, unicode: bool) !Ttf {
    var base: usize = 0;
    if (std.mem.startsWith(u8, file, "ttcf")) {
        if (index >= try read(u32, file, 8)) return error.BadTrueType;
        base = try read(u32, file, 12 + 4 * index);
        if (base > file.len) return error.BadTrueType;
    } else if (index != 0) return error.BadTrueType;
    const version = try read(u32, file, base);
    if (version != 0x10000 and version != 0x74727565 and version != 0x4f54544f) return error.BadTrueType;
    const head = try table(file, base, "head");
    const hhea = try table(file, base, "hhea");
    const cff = version == 0x4f54544f;
    var t = Ttf{
        .cff = if (cff) try Cff.parse(try table(file, base, "CFF ")) else null,
        .glyf = if (cff) "" else try table(file, base, "glyf"),
        .loca = if (cff) "" else try table(file, base, "loca"),
        .hmtx = try table(file, base, "hmtx"),
        .long_offsets = try read(i16, head, 50) == 1,
        .n = try read(u16, try table(file, base, "maxp"), 4),
        .metrics = try read(u16, hhea, 34),
        .units = try read(u16, head, 18),
        .up = try read(i16, hhea, 4),
        .down = try read(i16, hhea, 6),
    };
    if (t.units < 16 or t.units > 16384 or t.n == 0 or t.metrics == 0 or t.metrics > t.n or t.up <= 0 or t.down > 0) return error.BadTrueType;
    if (!unicode) return t;
    const cmap = try table(file, base, "cmap");
    const n = try read(u16, cmap, 2);
    var bmp: ?Str = null;
    var full: ?Str = null;
    for (0..n) |i| {
        const row = try take(cmap, 4 + 8 * i, 8);
        const platform = try read(u16, row, 0);
        const enc = try read(u16, row, 2);
        if (platform != 0 and !(platform == 3 and (enc == 1 or enc == 10))) continue;
        const off = try read(u32, row, 4);
        if (off >= cmap.len) return error.BadTrueType;
        const s = cmap[off..];
        switch (try read(u16, s, 0)) {
            4 => bmp = try take(s, 0, try read(u16, s, 2)),
            12 => full = try take(s, 0, try read(u32, s, 4)),
            else => {},
        }
    }
    if (bmp) |s| try t.bmpMap(a, s);
    if (full) |s| try t.fullMap(a, s);
    if (t.mapping.count() == 0) return error.NoUnicode;
    t.blocks.set(0);
    return t;
}
fn map(t: *Ttf, a: Alloc, code: usize, gid: usize) !void {
    if (gid == 0 or gid >= t.n or code > 0x10ffff or (code >= 0xd800 and code < 0xe000)) return;
    try t.mapping.put(a, @intCast(code), @intCast(gid));
    t.blocks.set(code / 32);
}
fn bmpMap(t: *Ttf, a: Alloc, s: Str) !void {
    const count: usize = (try read(u16, s, 6)) / 2;
    var previous: usize = 0;
    for (0..count) |i| {
        const end = try read(u16, s, 14 + i * 2);
        const start = try read(u16, s, 16 + (count + i) * 2);
        if (start == 65535) break;
        if (start < previous or end < start) return error.BadTrueType;
        previous = @as(usize, end) + 1;
        const delta = try read(u16, s, 16 + (2 * count + i) * 2);
        const base = 16 + (3 * count + i) * 2;
        const offset = try read(u16, s, base);
        for (start..previous) |code| {
            const idx = if (offset == 0) @as(u16, @intCast(code)) else try read(u16, s, base + offset + (code - start) * 2);
            if (idx != 0 or offset == 0) try t.map(a, code, idx +% delta);
        }
    }
}
fn fullMap(t: *Ttf, a: Alloc, s: Str) !void {
    const count = try read(u32, s, 12);
    var previous: usize = 0;
    for (0..count) |i| {
        const row = try take(s, 16 + i * 12, 12);
        const start = try read(u32, row, 0);
        const end = try read(u32, row, 4);
        const gid = try read(u32, row, 8);
        if (start < previous or end < start or end > 0x10ffff or gid > 65535) return error.BadTrueType;
        previous = end + 1;
        for (start..previous) |code| try t.map(a, code, gid + (code - start));
    }
}
fn glyphOffset(t: *const Ttf, id: usize) !usize {
    if (t.long_offsets) return try read(u32, t.loca, 4 * id);
    return @as(usize, try read(u16, t.loca, 2 * id)) * 2;
}
fn glyph(t: *const Ttf, id: u16) !Str {
    if (id >= t.n) return error.BadTrueType;
    const start = try t.glyphOffset(id);
    const end = try t.glyphOffset(@as(usize, id) + 1);
    if (end < start) return error.BadTrueType;
    return take(t.glyf, start, end - start);
}
fn number(v: anytype) f64 {
    return @floatFromInt(v);
}
fn rounded(v: f64) i32 {
    return @intFromFloat(@round(v));
}
pub fn ascent(t: *const Ttf, height: i32) i32 {
    return rounded(number(t.up * height) / number(t.up - t.down));
}

const Point = struct {
    x: f64 = 0,
    y: f64 = 0,
    on: bool = true,
    fn mid(l: Point, r: Point) Point {
        return .{ .x = (l.x + r.x) / 2, .y = (l.y + r.y) / 2 };
    }
};
const Shape = struct {
    a: Alloc,
    points: std.ArrayList(Point) = .empty,
    ends: std.ArrayList(usize) = .empty,
    components: usize = 0,
    fn simple(sh: *Shape, r: *Io.Reader, contours: usize) !void {
        const base = sh.points.items.len;
        var total: usize = 0;
        for (0..contours) |_| {
            const end = @as(usize, try r.takeInt(u16, .big)) + 1;
            if (end <= total) return error.BadTrueType;
            try sh.ends.append(sh.a, base + end);
            total = end;
        }
        if (total + base > 65536) return error.BadTrueType;
        const len = try r.takeInt(u16, .big);
        _ = try r.take(len);
        const flags = try sh.a.alloc(u8, total);
        var i: usize = 0;
        while (i < total) {
            const flag = try r.takeByte();
            const count = if (flag & 8 != 0) @as(usize, try r.takeByte()) + 1 else 1;
            if (count > total - i) return error.BadTrueType;
            @memset(flags[i..][0..count], flag);
            i += count;
        }
        const points = try sh.points.addManyAsSlice(sh.a, total);
        inline for (.{ 0, 1 }) |axis| {
            var pos: i64 = 0;
            const short = 2 << axis;
            const same = 16 << axis;
            for (points, flags) |*pt, flag| {
                if (flag & short != 0) {
                    const n: i32 = try r.takeByte();
                    pos += if (flag & same != 0) n else -n;
                } else if (flag & same == 0) pos += try r.takeInt(i16, .big);
                if (pos < -65536 or pos > 65536) return error.BadTrueType;
                if (axis == 0) pt.x = number(pos) else pt.y = number(pos);
                pt.on = flag & 1 != 0;
            }
        }
    }
    fn scalar(r: *Io.Reader) !f64 {
        return number(try r.takeInt(i16, .big)) / 16384;
    }
    fn outline(sh: *Shape, t: *const Ttf, id: u16, depth: u8) anyerror!void {
        if (depth > 16 or sh.components > 512) return error.BadTrueType;
        sh.components += 1;
        const bytes = try t.glyph(id);
        if (bytes.len == 0) return;
        var r = Io.Reader.fixed(bytes);
        const count = try r.takeInt(i16, .big);
        _ = try r.take(8);
        if (count == 0) return;
        if (count > 0) return sh.simple(&r, @intCast(count));
        const base = sh.points.items.len;
        while (true) {
            const flags = try r.takeInt(u16, .big);
            const child = try r.takeInt(u16, .big);
            const xy = flags & 2 != 0;
            var args: [2]i32 = undefined;
            for (&args) |*v| {
                if (flags & 1 != 0) v.* = if (xy) try r.takeInt(i16, .big) else try r.takeInt(u16, .big) else v.* = if (xy) try r.takeByteSigned() else try r.takeByte();
            }
            var xx: f64 = 1;
            var yy: f64 = 1;
            var xycoeff: f64 = 0;
            var yx: f64 = 0;
            if (flags & 8 != 0) {
                xx = try scalar(&r);
                yy = xx;
            } else if (flags & 64 != 0) {
                xx = try scalar(&r);
                yy = try scalar(&r);
            } else if (flags & 128 != 0) {
                xx = try scalar(&r);
                xycoeff = try scalar(&r);
                yx = try scalar(&r);
                yy = try scalar(&r);
            }
            const first = sh.points.items.len;
            try sh.outline(t, child, depth + 1);
            for (sh.points.items[first..]) |*pt| {
                const x = pt.x * xx + pt.y * yx;
                pt.y = pt.x * xycoeff + pt.y * yy;
                pt.x = x;
            }
            var dx = number(args[0]);
            var dy = number(args[1]);
            if (!xy) {
                const a = base + @as(usize, @intCast(args[0]));
                const b = first + @as(usize, @intCast(args[1]));
                if (a >= first or b >= sh.points.items.len) return error.BadTrueType;
                dx = sh.points.items[a].x - sh.points.items[b].x;
                dy = sh.points.items[a].y - sh.points.items[b].y;
            } else if (flags & 2048 != 0) {
                dx = number(args[0]) * xx + number(args[1]) * yx;
                dy = number(args[0]) * xycoeff + number(args[1]) * yy;
            }
            for (sh.points.items[first..]) |*pt| {
                pt.x += dx;
                pt.y += dy;
                if (@abs(pt.x) > 131072 or @abs(pt.y) > 131072) return error.BadTrueType;
            }
            if (flags & 32 == 0) break;
        }
    }
};

const Edge = struct { a: Point, b: Point };
const Path = struct {
    a: Alloc,
    edges: std.ArrayList(Edge) = .empty,
    keep_horizontal: bool = false,
    fn line(p: *Path, a: Point, b: Point) !void {
        if (p.edges.items.len > 131072) return error.BadTrueType;
        if (a.y != b.y or (p.keep_horizontal and a.x != b.x)) try p.edges.append(p.a, .{ .a = a, .b = b });
    }
    fn quadratic(p: *Path, a: Point, b: Point, c: Point, depth: u8) anyerror!void {
        const ab = a.mid(b);
        const bc = b.mid(c);
        const mid = ab.mid(bc);
        const chord = a.mid(c);
        if (depth >= 9 or @abs(mid.x - chord.x) + @abs(mid.y - chord.y) < 0.125) return p.line(a, c);
        try p.quadratic(a, ab, mid, depth + 1);
        try p.quadratic(mid, bc, c, depth + 1);
    }
    fn contour(p: *Path, points: []const Point) !void {
        const first = points[0];
        const last = points[points.len - 1];
        const start = if (first.on) first else if (last.on) last else last.mid(first);
        var prev = start;
        var control: ?Point = null;
        for (points) |next| {
            if (control) |off| {
                const dest = if (next.on) next else off.mid(next);
                try p.quadratic(prev, off, dest, 0);
                prev = dest;
            } else if (next.on) {
                try p.line(prev, next);
                prev = next;
            }
            control = if (next.on) null else next;
        }
        if (control) |off| try p.quadratic(prev, off, start, 0) else try p.line(prev, start);
    }
    const Hit = struct {
        x: f64,
        delta: i32,
        fn less(_: void, l: Hit, r: Hit) bool {
            return l.x < r.x;
        }
    };
    fn raster(p: *Path, im: mem.Image, left: i32, width: i32, top: i32, bottom: i32, aa: bool) !void {
        const hits = try p.a.alloc(Hit, p.edges.items.len);
        const coverage = try p.a.alloc(u8, @intCast(width));
        const samples: usize = if (aa) 4 else 1;
        var y = top;
        while (y < bottom) : (y += 1) {
            @memset(coverage, 0);
            for (0..samples) |sy| {
                const scan = number(y) + (number(sy) + 0.5) / number(samples);
                var n: usize = 0;
                for (p.edges.items) |e| {
                    if ((e.a.y <= scan) == (e.b.y <= scan)) continue;
                    hits[n] = .{ .x = e.a.x + (e.b.x - e.a.x) * (scan - e.a.y) / (e.b.y - e.a.y), .delta = if (e.a.y < e.b.y) 1 else -1 };
                    n += 1;
                }
                std.mem.sort(Hit, hits[0..n], {}, Hit.less);
                var winding: i32 = 0;
                var prev: usize = 0;
                for (hits[0..n]) |h| {
                    const x: usize = @intFromFloat(std.math.clamp(@ceil(h.x * number(samples) - 0.5), 0, number(width) * number(samples)));
                    if (winding != 0) for (prev..x) |col| {
                        coverage[col / samples] += 1;
                    };
                    winding += h.delta;
                    prev = x;
                }
            }
            for (coverage, 0..) |level, col| if (level != 0) {
                im.put(draw.Pt(left + @as(i32, @intCast(col)), y), if (aa) (@as(u32, level) * 255 + 8) / 16 else 1);
            };
        }
    }
};
/// Emit closed contours in em units, with the baseline at y=0 and
/// positive y up. The requested em size sets the curve tolerance only.
pub fn trace(t: *const Ttf, a: Alloc, id: u16, pixels: f64, sink: anytype) !void {
    if (id >= t.n or !std.math.isFinite(pixels)) return error.BadTrueType;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    const em = std.math.clamp(pixels, 32, 4096);
    const scale = em / number(t.units);
    var shape = Shape{ .a = scratch };
    if (t.cff) |c| {
        const outline = try c.outline(scratch, id, scale);
        for (outline.points.items) |pt| try shape.points.append(scratch, .{ .x = pt.x, .y = pt.y });
        try shape.ends.appendSlice(scratch, outline.ends.items);
    } else try shape.outline(t, id, 0);
    for (shape.points.items) |*pt| {
        pt.x *= scale;
        pt.y *= scale;
    }
    var path = Path{ .a = scratch, .keep_horizontal = true };
    var from: usize = 0;
    for (shape.ends.items) |end| {
        if (end <= from or end > shape.points.items.len) return error.BadTrueType;
        const start = path.edges.items.len;
        try path.contour(shape.points.items[from..end]);
        const edges = path.edges.items[start..];
        if (edges.len > 0) {
            try sink.move(edges[0].a.x / em, edges[0].a.y / em);
            for (edges) |e| try sink.line(e.b.x / em, e.b.y / em);
        }
        from = end;
    }
}

pub fn glyphAdvance(t: *const Ttf, id: u16) !f64 {
    if (id >= t.n) return error.BadTrueType;
    return number(try read(u16, t.hmtx, @as(usize, @min(id, t.metrics - 1)) * 4)) / number(t.units);
}

// The reference X11 driver rounds the nominal font metrics using a 1.35
// factor but renders glyph masks at 96 DPI. The two baselines can differ.
pub fn metricsAt(t: *const Ttf, points: i32) struct { height: i32, ascent: i32 } {
    const scale = number(points) / number(t.units);
    const h: i32 = @intFromFloat(@ceil(@floor(number(t.up - t.down) * 1.35) * scale));
    const desc: i32 = @intFromFloat(@ceil(number(-t.down) * 1.35 * scale));
    return .{ .height = h, .ascent = h - desc };
}
pub fn pointBlock(t: *const Ttf, a: Alloc, lo: u21, points: i32, aa: bool) !font.Subfont {
    const scale = number(points) * 96 / (72 * number(t.units));
    const height: i32 = @intFromFloat(@ceil(number(t.up - t.down) * scale));
    const desc: i32 = @intFromFloat(@ceil(number(-t.down) * scale));
    return t.render(a, lo, height, aa, scale, height - desc);
}
pub fn block(t: *const Ttf, a: Alloc, lo: u21, size: i32, aa: bool) !font.Subfont {
    return t.render(a, lo, size, aa, number(size) / number(t.up - t.down), t.ascent(size));
}
fn render(t: *const Ttf, a: Alloc, lo: u21, size: i32, aa: bool, scale: f64, base: i32) !font.Subfont {
    if (size <= 0 or size > 255) return error.BadFontSize;
    const table_bytes = try a.alloc(u8, 33 * 6);
    errdefer a.free(table_bytes);
    @memset(table_bytes, 0);
    var ids: [32]?u16 = @splat(null);
    var bearings: [32]i32 = @splat(0);
    var cubics: [32]?Cff.Outline = @splat(null);
    var paths = std.heap.ArenaAllocator.init(a);
    defer paths.deinit();
    var width: i32 = 0;
    for (0..32) |i| {
        const ch = table_bytes[6 * i ..];
        std.mem.writeInt(u16, ch[0..2], @intCast(width), .little);
        const code = lo + @as(u21, @intCast(i));
        const id = t.mapping.get(code) orelse if (code == 0) @as(u16, 0) else continue;
        const advance = try read(u16, t.hmtx, @as(usize, @min(id, t.metrics - 1)) * 4);
        if (advance == 0) continue;
        ch[5] = std.math.lossyCast(u8, @max(1, rounded(scale * number(advance))));
        const bounds: [4]f64 = if (t.cff) |c| blk: {
            const shape = try c.outline(paths.allocator(), id, scale);
            if (shape.points.items.len == 0) continue;
            cubics[i] = shape;
            break :blk .{ shape.min.x, shape.min.y, shape.max.x, shape.max.y };
        } else blk: {
            const g = try t.glyph(id);
            if (g.len == 0) continue;
            break :blk .{ number(try read(i16, g, 2)), number(try read(i16, g, 4)), number(try read(i16, g, 6)), number(try read(i16, g, 8)) };
        };
        const x0: i32 = @intFromFloat(@floor(bounds[0] * scale));
        const y0: i32 = @intFromFloat(@floor(bounds[1] * scale));
        const x1: i32 = @intFromFloat(@ceil(bounds[2] * scale));
        const y1: i32 = @intFromFloat(@ceil(bounds[3] * scale));
        if (x1 < x0 or y1 < y0 or x1 - x0 > size * 8) return error.BadTrueType;
        ch[2] = @intCast(std.math.clamp(base - y1, 0, size));
        ch[3] = @intCast(std.math.clamp(base - y0, 0, size));
        ch[4] = @bitCast(std.math.lossyCast(i8, x0));
        ids[i] = id;
        bearings[i] = x0;
        width += x1 - x0;
    }
    std.mem.writeInt(u16, table_bytes[192..194], @intCast(width), .little);
    const step: i32 = if (aa) 4 else 32;
    const padded = (@max(1, width) + step - 1) & -step;
    var im = try mem.Image.init(a, draw.Rect(0, 0, padded, size), if (aa) draw.GREY8 else draw.GREY1);
    errdefer im.deinit();
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    for (ids, 0..) |maybe, i| {
        const id = maybe orelse continue;
        const ch = table_bytes[6 * i ..];
        const left = std.mem.readInt(u16, ch[0..2], .little);
        const right = std.mem.readInt(u16, ch[6..8], .little);
        if (left == right or ch[2] >= ch[3]) continue;
        var shape = Shape{ .a = scratch.allocator() };
        if (cubics[i]) |outline| {
            for (outline.points.items) |pt| try shape.points.append(shape.a, .{ .x = pt.x, .y = pt.y });
            try shape.ends.appendSlice(shape.a, outline.ends.items);
        } else try shape.outline(t, id, 0);
        for (shape.points.items) |*pt| {
            pt.x = pt.x * scale - number(bearings[i]);
            pt.y = number(base) - pt.y * scale;
        }
        var path = Path{ .a = scratch.allocator() };
        var from: usize = 0;
        for (shape.ends.items) |end| {
            try path.contour(shape.points.items[from..end]);
            from = end;
        }
        try path.raster(im, left, right - left, ch[2], ch[3], aa);
        _ = scratch.reset(.retain_capacity);
    }
    return .{ .bits = im, .ascent = base, .table = table_bytes };
}

test "DejaVu simple, composite and supplementary glyphs" {
    const testkit = std.testing;
    var arena = std.heap.ArenaAllocator.init(testkit.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const t = open(testkit.io, a, "/usr/X11R6/lib/X11/fonts/TTF/DejaVuSans.ttf", 0) catch |err| if (err == error.FileNotFound) return error.SkipZigTest else return err;
    for ([_]u21{ 'A', 'é', 'λ', '😀' }) |rune| {
        try testkit.expect(t.mapping.contains(rune));
        const sf = try t.block(a, rune / 32 * 32, 35, true);
        const ch = sf.table[(rune % 32) * 6 ..];
        const left = std.mem.readInt(u16, ch[0..2], .little);
        const right = std.mem.readInt(u16, ch[6..8], .little);
        try testkit.expect(ch[5] > 0 and left < right);
        var ink: usize = 0;
        var fringe: usize = 0;
        for (0..35) |y| for (left..right) |x| {
            const v = sf.bits.pixel(draw.Pt(@intCast(x), @intCast(y)));
            if (v > 0) ink += 1;
            if (v > 0 and v < 255) fringe += 1;
        };
        try testkit.expect(ink > 10 and fringe > 5);
    }
}

test "oppositely wound counters and implied quadratic points" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var shape = Path{ .a = a };
    try shape.contour(&.{
        .{ .x = 1, .y = 1, .on = false },   .{ .x = 15, .y = 1, .on = false },
        .{ .x = 15, .y = 15, .on = false }, .{ .x = 1, .y = 15, .on = false },
    });
    try shape.contour(&.{
        .{ .x = 5, .y = 5 }, .{ .x = 5, .y = 11 }, .{ .x = 11, .y = 11 }, .{ .x = 11, .y = 5 },
    });
    const im = try mem.Image.init(a, draw.Rect(0, 0, 16, 16), draw.GREY8);
    try shape.raster(im, 0, 16, 0, 16, true);
    try t.expectEqual(0, im.pixel(draw.Pt(7, 7)));
    try t.expectEqual(255, im.pixel(draw.Pt(7, 3)));
    try t.expectEqual(0, im.pixel(draw.Pt(1, 1)));
    try t.expect(std.mem.findScalar(u8, im.data, 16) != null or std.mem.findScalar(u8, im.data, 128) != null);
}

// Read just the SFNT directories and PostScript names while enumerating fonts.
// Table offsets in a collection are absolute, even when two faces share a table.
pub const Name = struct { index: usize, name: Str };
fn readAt(io: Io, file: Io.File, offset: u64, buf: []u8) !void {
    if (try file.readPositionalAll(io, buf, offset) != buf.len) return error.BadTrueType;
}
pub fn names(io: Io, a: Alloc, path: Str) ![]Name {
    const file = try Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var header: [12]u8 = undefined;
    try readAt(io, file, 0, &header);
    const collection = std.mem.eql(u8, header[0..4], "ttcf");
    const count = if (collection) try read(u32, &header, 8) else 1;
    if (count > 1024) return error.BadTrueType;
    var result: std.ArrayList(Name) = .empty;
    for (0..count) |index| {
        var base: u64 = 0;
        if (collection) {
            var offset: [4]u8 = undefined;
            try readAt(io, file, 12 + 4 * index, &offset);
            base = try read(u32, &offset, 0);
            try readAt(io, file, base, &header);
        }
        const version = try read(u32, &header, 0);
        if (version != 0x10000 and version != 0x74727565 and version != 0x4f54544f) continue;
        var records: [4096]u8 = undefined;
        const num = try read(u16, &header, 4);
        if (num > records.len / 16) continue;
        try readAt(io, file, base + 12, records[0 .. @as(usize, num) * 16]);
        for (0..num) |i| {
            const row = records[i * 16 ..][0..16];
            if (!std.mem.eql(u8, row[0..4], "name")) continue;
            const off = try read(u32, row, 8);
            const len = try read(u32, row, 12);
            if (len > 1024 * 1024) continue;
            const buf = try std.heap.page_allocator.alloc(u8, len);
            defer std.heap.page_allocator.free(buf);
            try readAt(io, file, off, buf);
            const name = try postscript(a, buf) orelse break;
            try result.append(a, .{ .name = name, .index = index });
            break;
        }
    }
    return result.items;
}
fn postscript(a: Alloc, bytes: Str) !?Str {
    const count = try read(u16, bytes, 2);
    const pool: usize = try read(u16, bytes, 4);
    for (0..count) |i| {
        const row = try take(bytes, 6 + i * 12, 12);
        if (try read(u16, row, 6) != 6) continue;
        const platform = try read(u16, row, 0);
        const len = try read(u16, row, 8);
        const raw = try take(bytes, pool + try read(u16, row, 10), len);
        if (len == 0 or len > 254) continue;
        var buf: [254]u8 = undefined;
        const value = if (platform == 1) raw else blk: {
            if ((platform != 0 and platform != 3) or len % 2 != 0) continue;
            for (0..len / 2) |j| {
                if (raw[j * 2] != 0) break;
                buf[j] = raw[j * 2 + 1];
            } else break :blk buf[0 .. len / 2];
            continue;
        };
        if (std.mem.eql(u8, value, ".") or std.mem.eql(u8, value, "..")) continue;
        for (value) |c| {
            if (c < 33 or c > 126 or c == '/' or c == '\\') break;
        } else return try a.dupe(u8, value);
    }
    return null;
}
test "PostScript name ID 6 in UTF16BE" {
    const t = std.testing;
    const got = (try postscript(t.allocator, "\x00\x00\x00\x01\x00\x12\x00\x03\x00\x01\x04\x09\x00\x06\x00\x08\x00\x00\x00F\x00a\x00c\x00e")).?;
    defer t.allocator.free(got);
    try t.expectEqualStrings("Face", got);
}

test "collection offsets and shared TrueType tables" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const file = Io.Dir.cwd().readFileAlloc(t.io, "/usr/X11R6/lib/X11/fonts/TTF/DejaVuSans.ttf", a, .limited(16 << 20)) catch |err| if (err == error.FileNotFound) return error.SkipZigTest else return err;
    const collection = try a.alloc(u8, file.len + 20);
    var header = Io.Writer.fixed(collection[0..20]);
    try header.writeAll("ttcf");
    for ([_]u32{ 0x10000, 2, 20, 20 }) |n| try header.writeInt(u32, n, .big);
    @memcpy(collection[20..], file);
    for (0..try read(u16, file, 4)) |i| {
        const pos = 12 + 16 * i + 8;
        std.mem.writeInt(u32, collection[20 + pos ..][0..4], try read(u32, file, pos) + 20, .big);
    }
    const face = try parse(a, collection, 1);
    try t.expect(face.mapping.contains('λ'));
    try t.expectError(error.BadTrueType, parse(a, collection, 2));
}

test "local OpenType CFF Ethiopic outlines" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const face = open(t.io, a, "/usr/X11R6/lib/X11/fonts/OTF/GohaTibebZemen.otf", 0) catch |err| if (err == error.FileNotFound) return error.SkipZigTest else return err;
    try t.expect(face.cff != null);
    try t.expect(face.mapping.contains(0x1200));
    const sf = try face.pointBlock(a, 0x1200, 18, true);
    try t.expectEqual(255, std.mem.max(u8, sf.bits.data));
}
