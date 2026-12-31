// OpenType CFF1, single private dictionary. Type 2 programs describe
// relative lines and cubic curves. Horizontal advances come from hmtx.
const Cff = @This();
const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const Reader = Io.Reader;
glyphs: Index,
local: Index = .{},
global: Index,
const Index = struct {
    count: usize = 0,
    width: u8 = 0,
    offsets: Str = "",
    bytes: Str = "",
    fn parse(r: *Reader) !Index {
        const n = try r.takeInt(u16, .big);
        if (n == 0) return .{};
        const width = try r.takeByte();
        if (width == 0 or width > 4) return error.BadCff;
        var idx = Index{ .count = n, .width = width, .offsets = try r.take((@as(usize, n) + 1) * width) };
        idx.bytes = try r.take(try idx.offset(n));
        return idx;
    }
    fn offset(idx: Index, i: usize) !usize {
        var n: usize = 0;
        for (idx.offsets[i * idx.width ..][0..idx.width]) |byte| n = n * 256 + byte;
        if (n == 0) return error.BadCff;
        return n - 1;
    }
    fn get(idx: Index, i: usize) !Str {
        if (i >= idx.count) return error.BadCff;
        const start = try idx.offset(i);
        const end = try idx.offset(i + 1);
        if (end < start or end > idx.bytes.len) return error.BadCff;
        return idx.bytes[start..end];
    }
    fn sub(idx: Index, id: f64) !Str {
        const bias: f64 = if (idx.count < 1240) 107 else if (idx.count < 33900) 1131 else 32768;
        const i = id + bias;
        if (i < 0 or i >= 65536) return error.BadCff;
        return idx.get(@intFromFloat(i));
    }
};
fn operand(r: *Reader, b: u8) !i32 {
    const n: i32 = b;
    return switch (b) {
        28 => try r.takeInt(i16, .big),
        29 => try r.takeInt(i32, .big),
        32...246 => n - 139,
        247...250 => (n - 247) * 256 + try r.takeByte() + 108,
        251...254 => -((n - 251) * 256 + try r.takeByte() + 108),
        else => error.BadCff,
    };
}
const Dict = struct {
    chars: usize = 0,
    private: usize = 0,
    len: usize = 0,
    subrs: usize = 0,
    fn parse(data: Str) !Dict {
        var r = Reader.fixed(data);
        var d = Dict{};
        var prev: i32 = 0;
        var last: i32 = 0;
        while (r.bufferedLen() != 0) {
            const code = try r.takeByte();
            if (code == 30) {
                while (true) {
                    const pair = try r.takeByte();
                    if (pair & 15 == 15 or pair >> 4 == 15) break;
                }
            } else if (code >= 28) {
                prev = last;
                last = try operand(&r, code);
                continue;
            } else switch (code) {
                12 => if (try r.takeByte() == 30) return error.CidFont,
                17 => d.chars = std.math.cast(usize, last) orelse return error.BadCff,
                18 => {
                    d.private = std.math.cast(usize, last) orelse return error.BadCff;
                    d.len = std.math.cast(usize, prev) orelse return error.BadCff;
                },
                19 => d.subrs = std.math.cast(usize, last) orelse return error.BadCff,
                else => {},
            }
            last = 0;
            prev = 0;
        }
        return d;
    }
};
pub fn parse(data: Str) !Cff {
    if (data.len < 4 or data[0] != 1 or data[2] < 4 or data[2] >= data.len) return error.BadCff;
    var r = Reader.fixed(data[data[2]..]);
    _ = try Index.parse(&r);
    const top = try Index.parse(&r);
    const d = try Dict.parse(try top.get(0));
    _ = try Index.parse(&r);
    const global = try Index.parse(&r);
    if (d.chars == 0 or d.chars >= data.len or d.private > data.len or d.len > data.len - d.private) return error.BadCff;
    var glyphs = Reader.fixed(data[d.chars..]);
    var result = Cff{ .glyphs = try Index.parse(&glyphs), .global = global };
    const private = try Dict.parse(data[d.private..][0..d.len]);
    if (private.subrs != 0) {
        if (private.subrs >= data.len - d.private) return error.BadCff;
        var local = Reader.fixed(data[d.private + private.subrs ..]);
        result.local = try Index.parse(&local);
    }
    return result;
}
const Point = struct {
    x: f64 = 0,
    y: f64 = 0,
    fn add(p: Point, x: f64, y: f64) Point {
        return .{ .x = p.x + x, .y = p.y + y };
    }
    fn mid(p: Point, q: Point) Point {
        return .{ .x = (p.x + q.x) / 2, .y = (p.y + q.y) / 2 };
    }
};
pub const Outline = struct {
    a: std.mem.Allocator,
    points: std.ArrayList(Point) = .empty,
    ends: std.ArrayList(usize) = .empty,
    scale: f64,
    min: Point = .{ .x = std.math.inf(f64), .y = std.math.inf(f64) },
    max: Point = .{ .x = -std.math.inf(f64), .y = -std.math.inf(f64) },
    fn line(o: *Outline, p: Point) !void {
        if (@abs(p.x) > 131072 or @abs(p.y) > 131072 or o.points.items.len > 65536) return error.BadCff;
        o.min.x = @min(o.min.x, p.x);
        o.min.y = @min(o.min.y, p.y);
        o.max.x = @max(o.max.x, p.x);
        o.max.y = @max(o.max.y, p.y);
        try o.points.append(o.a, p);
    }
    fn cubic(o: *Outline, a: Point, b: Point, c: Point, d: Point, depth: usize) anyerror!void {
        const flat = @abs(a.x - 2 * b.x + c.x) + @abs(a.y - 2 * b.y + c.y) + @abs(b.x - 2 * c.x + d.x) + @abs(b.y - 2 * c.y + d.y);
        if (flat * o.scale < 0.5 or depth >= 10) return o.line(d);
        const ab = a.mid(b);
        const bc = b.mid(c);
        const cd = c.mid(d);
        const abc = ab.mid(bc);
        const bcd = bc.mid(cd);
        const m = abc.mid(bcd);
        try o.cubic(a, ab, abc, m, depth + 1);
        try o.cubic(m, bcd, cd, d, depth + 1);
    }
    fn close(o: *Outline) !void {
        if ((o.ends.getLastOrNull() orelse 0) != o.points.items.len) try o.ends.append(o.a, o.points.items.len);
    }
};
pub fn outline(c: Cff, a: std.mem.Allocator, index: u16, scale: f64) !Outline {
    var state = State{ .font = c, .o = .{ .a = a, .scale = scale } };
    try state.exec(try c.glyphs.get(index), 0);
    try state.o.close();
    return state.o;
}
const State = struct {
    font: Cff,
    o: Outline,
    stack: [48]f64 = undefined,
    n: usize = 0,
    hints: usize = 0,
    pos: Point = .{},
    calls: usize = 0,
    fn line(s: *State, dx: f64, dy: f64) !void {
        s.pos = s.pos.add(dx, dy);
        try s.o.line(s.pos);
    }
    fn curve(s: *State, x1: f64, y1: f64, x2: f64, y2: f64, x3: f64, y3: f64) !void {
        const a = s.pos;
        const b = a.add(x1, y1);
        const c = b.add(x2, y2);
        s.pos = c.add(x3, y3);
        try s.o.cubic(a, b, c, s.pos, 0);
    }
    fn exec(s: *State, data: Str, depth: usize) anyerror!void {
        s.calls += 1;
        if (depth > 10 or s.calls > 4096) return error.BadCff;
        var r = Reader.fixed(data);
        while (r.bufferedLen() != 0) {
            const op = try r.takeByte();
            if (op == 28 or op >= 32) {
                if (s.n >= s.stack.len) return error.BadCff;
                s.stack[s.n] = if (op == 255) @as(f64, @floatFromInt(try r.takeInt(i32, .big))) / 65536 else @floatFromInt(try operand(&r, op));
                s.n += 1;
                continue;
            }
            var v = s.stack[0..s.n];
            switch (op) {
                1, 3, 18, 23, 19, 20 => {
                    s.hints += v.len / 2;
                    if (op == 19 or op == 20) _ = try r.take((s.hints + 7) / 8);
                },
                4, 21, 22 => {
                    const need: usize = if (op == 21) 2 else 1;
                    if (v.len < need or v.len > need + 1) return error.BadCff;
                    v = v[v.len - need ..];
                    try s.o.close();
                    try s.line(if (op == 4) 0 else v[0], if (op == 22) 0 else v[need - 1]);
                },
                5, 25 => {
                    while (v.len >= 2 and (op != 25 or v.len > 6)) : (v = v[2..]) try s.line(v[0], v[1]);
                    if (op == 25 and v.len == 6) try s.curve(v[0], v[1], v[2], v[3], v[4], v[5]) else if (v.len != 0) return error.BadCff;
                },
                6, 7 => {
                    var horizontal = op == 6;
                    for (v) |n| {
                        try s.line(if (horizontal) n else 0, if (horizontal) 0 else n);
                        horizontal = !horizontal;
                    }
                },
                8, 24 => {
                    while (v.len >= 6) : (v = v[6..]) try s.curve(v[0], v[1], v[2], v[3], v[4], v[5]);
                    if (op == 24 and v.len == 2) try s.line(v[0], v[1]) else if (v.len != 0) return error.BadCff;
                },
                26, 27 => {
                    var other: f64 = 0;
                    if (v.len % 4 == 1) {
                        other = v[0];
                        v = v[1..];
                    }
                    while (v.len >= 4) : (v = v[4..]) {
                        if (op == 26) try s.curve(other, v[0], v[1], v[2], 0, v[3]) else try s.curve(v[0], other, v[1], v[2], v[3], 0);
                        other = 0;
                    }
                    if (v.len != 0) return error.BadCff;
                },
                30, 31 => {
                    var horizontal = op == 31;
                    while (v.len >= 4) {
                        const other = if (v.len == 5) v[4] else 0;
                        if (horizontal) try s.curve(v[0], 0, v[1], v[2], other, v[3]) else try s.curve(0, v[0], v[1], v[2], v[3], other);
                        v = v[if (v.len == 5) @as(usize, 5) else 4..];
                        horizontal = !horizontal;
                    }
                    if (v.len != 0) return error.BadCff;
                },
                10, 29 => {
                    if (s.n == 0) return error.BadCff;
                    s.n -= 1;
                    const idx = if (op == 10) s.font.local else s.font.global;
                    try s.exec(try idx.sub(s.stack[s.n]), depth + 1);
                    continue;
                },
                11, 14 => return,
                12 => try s.flex(try r.takeByte(), v),
                else => return error.BadCff,
            }
            s.n = 0;
        }
    }
    fn flex(s: *State, op: u8, v: []const f64) !void {
        if (op == 34 and v.len == 7) {
            try s.curve(v[0], 0, v[1], v[2], v[3], 0);
            try s.curve(v[4], 0, v[5], -v[2], v[6], 0);
        } else if (op == 35 and v.len == 13) {
            try s.curve(v[0], v[1], v[2], v[3], v[4], v[5]);
            try s.curve(v[6], v[7], v[8], v[9], v[10], v[11]);
        } else if (op == 36 and v.len == 9) {
            try s.curve(v[0], v[1], v[2], v[3], v[4], 0);
            try s.curve(v[5], 0, v[6], v[7], v[8], -(v[1] + v[3] + v[7]));
        } else if (op == 37 and v.len == 11) {
            const dx = v[0] + v[2] + v[4] + v[6] + v[8];
            const dy = v[1] + v[3] + v[5] + v[7] + v[9];
            const h = @abs(dx) > @abs(dy);
            try s.curve(v[0], v[1], v[2], v[3], v[4], v[5]);
            try s.curve(v[6], v[7], v[8], v[9], if (h) v[10] else -dx, if (h) -dy else v[10]);
        } else return error.UnsupportedCharstring;
    }
};
test "Type 2 stem hints, subroutine, lines and cubic curves" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    // A stem, mask, move to (0,0), call subr 0 and close a straight edge.
    const code = [_]u8{ 139, 141, 1, 19, 128, 139, 139, 21, 32, 10, 119, 139, 5, 14 };
    const sub = [_]u8{ 139, 149, 159, 139, 139, 129, 8, 11 };
    const c = Cff{ .glyphs = .{ .count = 1, .width = 1, .offsets = &.{ 1, code.len + 1 }, .bytes = &code }, .local = .{ .count = 1, .width = 1, .offsets = &.{ 1, sub.len + 1 }, .bytes = &sub }, .global = .{} };
    const path = try c.outline(arena.allocator(), 0, 1);
    try t.expectEqual(1, path.ends.items.len);
    try t.expectEqual(20, path.max.x);
    try t.expectEqual(7.5, path.max.y);
    try t.expectEqual(0, path.points.items[path.points.items.len - 1].x);
}
