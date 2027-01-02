//! Layout shared by pic's troff and SVG devices. Positions use inches before scaling.
const std = @import("std");
const Str = []const u8;
const Alloc = std.mem.Allocator;
pub const P = @import("../plot/canvas.zig").XY;
pub const Kind = enum { box, circle, ellipse, arc, line, arrow, spline, move, text, block, troff };
pub const Text = struct {
    value: Str,
    missing: bool = false,
    just: enum { left, center, right } = .center,
    offset: i32 = 0,

    // Contiguous modifiers set independent flags. The original devices
    // test above before below and left justification before right.
    fn modify(t: *Text, word: Str) bool {
        if (eq(word, "above")) {
            t.offset = 1;
        } else if (eq(word, "below")) {
            if (t.offset == 0) t.offset = -1;
        } else if (eq(word, "ljust")) {
            t.just = .left;
        } else if (eq(word, "rjust")) {
            if (t.just == .center) t.just = .right;
        } else if (!eq(word, "center") and !eq(word, "spread")) return false;
        return true;
    }
};
pub const Object = struct {
    kind: Kind,
    center: P = .{},
    exit: P = .{},
    size: P = .{},
    path: []P = &.{},
    labels: []const Text = &.{},
    invis: bool = false,
    fill: ?f64 = null,
    dash: f64 = 0,
    dot: bool = false,
    heads: u2 = 0,
    head_size: P = .{},
    clockwise: bool = false,
    inside_block: bool = false,
    block: ?*Block = null,
    arc_radius: f64 = 0,
    head_count: usize = 2,
    fn anchor(o: Object, side: Str) P {
        // Bare line names denote the initial point. Moves denote
        // their destination for every corner.
        if (o.kind == .move) return o.center;
        if (side.len == 0) return switch (o.kind) {
            .line, .arrow, .spline => o.path[0],
            else => o.center,
        };
        if (o.path.len != 0) {
            if (eq(side, "start")) return if (o.clockwise) o.path[1] else o.path[0];
            if (eq(side, "end")) return if (o.clockwise) o.path[0] else o.path[o.path.len - 1];
        }
        var offset = P{};
        if (eq(side, "top") or eq(side, "north") or eq(side, "t")) offset.y = 1 else if (eq(side, "bottom") or eq(side, "south") or eq(side, "bot") or eq(side, "b")) offset.y = -1 else if (eq(side, "right") or eq(side, "east") or eq(side, "r")) offset.x = 1 else if (eq(side, "left") or eq(side, "west") or eq(side, "l")) offset.x = -1 else if (side.len <= 2) for (side) |ch| switch (ch) {
            'n' => offset.y = 1,
            's' => offset.y = -1,
            'w' => offset.x = -1,
            'e' => offset.x = 1,
            else => {},
        };
        if (o.kind == .line or o.kind == .arrow or o.kind == .spline) {
            const a = o.path[0];
            const b = o.path[o.path.len - 1];
            if (offset.x != 0 and offset.y != 0) return asPlace(o.center);
            if (offset.x != 0 or offset.y != 0) return if (offset.x * (b.x - a.x) + offset.y * (b.y - a.y) > 0) b else a;
        }
        if ((o.kind == .circle or o.kind == .ellipse or o.kind == .arc) and offset.x * offset.y != 0) offset = offset.mul(0.707);
        const p = o.center.add(.{ .x = o.size.x * offset.x / 2, .y = o.size.y * offset.y / 2 });
        return asPlace(p);
    }
};
pub const Bounds = struct {
    fn quadrant(v: P) usize {
        if (v.y > 0 and v.x >= 0) return 0;
        if (v.x < 0 and v.y >= 0) return 1;
        if (v.x <= 0 and v.y < 0) return 2;
        return 3;
    }
    // Paths are stored counterclockwise. Add every cardinal point crossed
    // between the endpoints, including a full turn within one quadrant.
    fn arcExtrema(b: *Bounds, o: Object) void {
        const start = o.path[0].sub(o.center);
        const end = o.path[1].sub(o.center);
        const r = dist(start);
        if (r == 0 or (end.x == 0 and end.y == 0)) return;
        const first = quadrant(start);
        const last = quadrant(end);
        const steps = if (first == last and end.y * start.x < end.x * start.y) 4 else (last + 4 - first) % 4;
        const cardinal = [_]P{ .{ .y = r }, .{ .x = -r }, .{ .y = -r }, .{ .x = r } };
        for (0..steps) |i| b.include(o.center.add(cardinal[(first + i) % 4]));
    }

    lo: P = .{ .x = 30000, .y = 30000 },
    hi: P = .{ .x = -30000, .y = -30000 },
    fn include(b: *Bounds, p: P) void {
        b.lo.x = @min(b.lo.x, p.x);
        b.lo.y = @min(b.lo.y, p.y);
        b.hi.x = @max(b.hi.x, p.x);
        b.hi.y = @max(b.hi.y, p.y);
    }
};
pub fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}
fn direction(word: Str) ?P {
    if (eq(word, "right")) return .{ .x = 1 };
    if (eq(word, "left")) return .{ .x = -1 };
    if (eq(word, "up")) return .{ .y = 1 };
    if (eq(word, "down")) return .{ .y = -1 };
    return null;
}
pub const Lexer = struct {
    rest: Str,
    pic_words: bool = false,
    pub fn take(l: *Lexer) Str {
        while (true) {
            const word = l.raw();
            // picl ignores these words outside quoted strings. Keep them
            // visible to grap and to the macro expansion pass.
            if (!l.pic_words or !(eq(word, "of") or eq(word, "the") or eq(word, "way") or eq(word, "solid"))) return word;
        }
    }
    fn raw(l: *Lexer) Str {
        while (true) {
            l.rest = std.mem.trimStart(u8, l.rest, " \r\t");
            if (l.rest.len == 0) return "";
            if (l.rest[0] == '#') {
                l.rest = l.rest[std.mem.findScalar(u8, l.rest, '\n') orelse l.rest.len ..];
                continue;
            }
            if (std.mem.startsWith(u8, l.rest, "\\\n")) {
                l.rest = l.rest[2..];
                continue;
            }
            break;
        }
        const s = l.rest;
        const ch = s[0];
        var n: usize = 1;
        if (ch == '"') {
            while (n < s.len and s[n] != '"') : (n += 1) {
                if (s[n] == '\\' and n + 1 < s.len) n += 1;
            }
            if (n < s.len) n += 1;
        } else if (std.ascii.isAlphabetic(ch) or ch == '_') {
            while (n < s.len and (std.ascii.isAlphanumeric(s[n]) or s[n] == '_')) n += 1;
        } else if (std.ascii.isDigit(ch) or (ch == '.' and s.len > 1 and std.ascii.isDigit(s[1]))) {
            while (n < s.len and (std.ascii.isDigit(s[n]) or s[n] == '.')) n += 1;
            if (n + 2 <= s.len and Layout.ordinal(s[0 .. n + 2]) != null) n += 2;
            if (n < s.len and (s[n] == 'e' or s[n] == 'E')) {
                n += 1;
                if (n < s.len and (s[n] == '-' or s[n] == '+')) n += 1;
                while (n < s.len and std.ascii.isDigit(s[n])) n += 1;
            }
        } else for ([_]Str{ "<->", "->", "<-", "==", "!=", ">=", "<=", "&&", "||" }) |op| {
            if (std.mem.startsWith(u8, s, op)) {
                n = op.len;
                break;
            }
        }
        l.rest = s[n..];
        return if (ch == '\n') ";" else s[0..n];
    }
    pub fn peek(l: Lexer) Str {
        var copy = l;
        return copy.take();
    }
    pub fn accept(l: *Lexer, w: Str) bool {
        var copy = l.*;
        if (!eq(copy.take(), w)) return false;
        l.* = copy;
        return true;
    }
    pub fn expect(l: *Lexer, w: Str) !void {
        if (!l.accept(w)) return error.Syntax;
    }
};
const Default = struct { Str, f64 };
const scalable = [_]Default{
    .{ "lineht", 0.5 }, .{ "linewid", 0.5 }, .{ "moveht", 0.5 }, .{ "movewid", 0.5 }, .{ "dashwid", 0.05 }, .{ "boxht", 0.5 }, .{ "boxwid", 0.75 }, .{ "circlerad", 0.25 }, .{ "arcrad", 0.25 }, .{ "ellipseht", 0.5 }, .{ "ellipsewid", 0.75 }, .{ "arrowht", 0.1 }, .{ "arrowwid", 0.05 }, .{ "textht", 0 }, .{ "textwid", 0 },
};
const defaults = scalable ++ [_]Default{
    .{ "scale", 1 }, .{ "fillval", 0.7 }, .{ "arrowhead", 2 }, .{ "maxpswid", 8.5 }, .{ "maxpsht", 11 },
};
const Places = std.StringHashMapUnmanaged(Object);
const Block = struct {
    first: usize,
    names: Places = .empty,
    vars: Variables = .{},
    fn translateNames(block: *Block, shift: P) void {
        // Paths share storage with the display list. Move only the independent
        // positions kept in this block’s name table.
        var it = block.names.valueIterator();
        while (it.next()) |o| {
            o.center = o.center.add(shift);
            o.exit = o.exit.add(shift);
        }
    }
};
const Outer = struct {
    names: Places,
    parent: ?*const Outer,
};
pub const Variables = struct {
    parent: ?*Variables = null,
    map: std.StringHashMapUnmanaged(f64) = .empty,
    pub fn get(v: *const Variables, key: Str) f64 {
        return v.lookup(key) orelse 0;
    }
    fn lookup(v: *const Variables, key: Str) ?f64 {
        if (v.map.get(key)) |n| return n;
        if (v.parent) |parent| return parent.lookup(key);
        for (defaults) |d| if (eq(key, d[0])) return d[1];
        return null;
    }
    // setfval updates the closest existing definition. Implicit
    // defaults live at the outermost scope until shadowed by a block.
    fn setDefault(v: *Variables, a: Alloc, key: Str, n: f64) !void {
        var scope = v;
        while (scope.parent) |parent| {
            if (scope.map.contains(key)) break;
            scope = parent;
        }
        try scope.map.put(a, key, n);
    }
    fn assign(v: *Variables, a: Alloc, key: Str, n: f64) !void {
        try v.map.put(a, key, n);
        if (eq(key, "scale")) {
            // Scale is applied at assignment time. A later "reset scale"
            // changes only scale, leaving the other dimensions alone.
            for (scalable) |d| try v.setDefault(a, d[0], d[1] * n);
        }
    }
    fn reset(v: *Variables, a: Alloc, l: *Lexer) !void {
        if (ends(l.peek())) {
            for (defaults) |d| try v.map.put(a, d[0], d[1]);
            return;
        }
        while (!ends(l.peek())) {
            const name = l.take();
            for (defaults) |d| if (eq(name, d[0])) {
                try v.setDefault(a, d[0], d[1]);
                break;
            };
        }
    }
};
fn ends(w: Str) bool {
    return w.len == 0 or eq(w, ";") or eq(w, "]") or eq(w, "}");
}
fn precedence(w: Str) u8 {
    if (eq(w, "||")) return 1;
    if (eq(w, "&&")) return 2;
    for ([_]Str{ "<", ">", "<=", ">=", "==", "!=" }) |op| if (eq(w, op)) return 3;
    if (eq(w, "+") or eq(w, "-")) return 4;
    if (eq(w, "*") or eq(w, "/") or eq(w, "%")) return 5;
    if (eq(w, "^")) return 7;
    return 0;
}
fn quoted(w: Str) bool {
    return w.len >= 2 and w[0] == '"' and w[w.len - 1] == '"';
}
// Pic materializes corners and interpolated positions as float-valued places.
fn asPlace(p: P) P {
    return .{ .x = @as(f32, @floatCast(p.x)), .y = @as(f32, @floatCast(p.y)) };
}
fn dist(d: P) f64 {
    return @sqrt(d.x * d.x + d.y * d.y);
}
// Pic's primitive generators keep independent static dimensions across
// pictures. Line, arrow and spline share the last segment vector.
pub const Previous = struct {
    line: P = .{ .x = 0.5 },
    move: P = .{},
    box: P = .{ .x = 0.75, .y = 0.5 },
    circle: P = .{ .x = 0.5, .y = 0.5 },
    ellipse: P = .{ .x = 0.75, .y = 0.5 },
};
pub const Layout = struct {
    previous: Previous = .{},
    format_args: [5]f64 = @splat(0),
    warning: ?Str = null,
    recovering: bool = false,
    warning_input: ?Lexer = null,
    warning_lookahead: enum { token, character, none } = .token,
    out: ?*std.Io.Writer = null,
    source_trace: ?*@import("trace.zig").Trace = null,
    expanded: Str = "",
    macros: ?*@import("expand.zig").Definitions = null,
    part_source: Str = "",
    part_offset: usize = 0,
    failure_tail: ?Str = null,
    pushed_offset: ?usize = null,
    copied_warning: ?struct { file: Str, line: usize, rest: Str, context: Str, newline: bool } = null,
    io: ?std.Io = null,
    grap: bool = false,
    tex: bool = false,
    allow_nonfinite: bool = false,
    grap_fallback: ?f64 = null,
    a: Alloc,
    vars: *Variables,
    objects: std.ArrayList(Object) = .empty,
    // The display list closes blocks after their children. Forward
    // ordinals instead count BLOCK nodes when the scanner opens them.
    block_order: std.ArrayList(?usize) = .empty,
    places: Places = .empty,
    outer: ?*const Outer = null,
    pos: P = .{},
    dir: P = .{ .x = 1 },
    bounds: Bounds = .{},
    depth: usize = 0,
    fn get(self: *Layout, key: Str) f64 {
        return self.vars.get(key);
    }
    fn ordinal(word: Str) ?usize {
        if (eq(word, "first")) return 1;
        if (word.len < 3 or !std.ascii.isDigit(word[0])) return null;
        for ([_]Str{ "st", "nd", "rd", "th" }) |suffix| {
            if (std.mem.endsWith(u8, word, suffix)) return std.fmt.parseInt(usize, word[0 .. word.len - 2], 10) catch null;
        }
        return null;
    }
    fn prefix(l: *Lexer) ?Str {
        var ahead = l.*;
        const word = ahead.take();
        // Corner phrases consume their own "of" before the lexer can
        // discard it. A fraction followed by "of the way" is a value.
        if ((!l.pic_words or !dimension(word)) and eq(ahead.raw(), "of")) {
            l.* = ahead;
            return word;
        }
        return null;
    }
    fn lookup(self: *Layout, key: Str) ?Object {
        if (self.places.get(key)) |o| return o;
        var scope = self.outer;
        while (scope) |parent| : (scope = parent.parent) {
            if (parent.names.get(key)) |o| return o;
        }
        return null;
    }
    fn placeWarning(self: *Layout, l: Lexer, message: Str) error{PictureWarning} {
        self.warning = message;
        self.warning_input = l;
        return error.PictureWarning;
    }
    fn place(self: *Layout, l: *Lexer) !Object {
        var o = try self.basePlace(l);
        while (o.block) |block| {
            var ahead = l.*;
            if (!ahead.accept(".")) break;
            const name = ahead.take();
            o = block.names.get(name) orelse {
                if (name.len == 0 or !std.ascii.isUpper(name[0])) break;
                self.warning_lookahead = .character;
                return self.placeWarning(ahead, try std.fmt.allocPrint(self.a, "there is no .{s} in that []", .{name}));
            };
            l.* = ahead;
        }
        return o;
    }
    fn basePlace(self: *Layout, l: *Lexer) !Object {
        const word = l.take();
        if (eq(word, "Here") or eq(word, "here")) return .{ .kind = .move, .center = self.pos };
        if (eq(word, "last") or ordinal(word) != null) {
            var n = ordinal(word) orelse 1;
            const reverse = eq(word, "last") or l.accept("last");
            if (reverse) while (l.accept("last")) {
                n +|= 1;
            };
            const token = l.take();
            const kind: Kind = if (eq(token, "[")) blk: {
                if (!std.mem.startsWith(u8, l.rest, "]")) {
                    self.warning_lookahead = .none;
                    return self.placeWarning(l.*, "syntax error");
                }
                _ = l.take();
                break :blk .block;
            } else blk: {
                if (std.meta.stringToEnum(Kind, token)) |kind| switch (kind) {
                    .box, .circle, .ellipse, .arc, .line, .arrow, .spline => break :blk kind,
                    else => {},
                };
                self.warning_lookahead = .character;
                return self.placeWarning(l.*, "syntax error");
            };
            const requested = n;
            const objects = self.objects.items;
            if (kind == .block and !reverse) {
                const index = n -| 1;
                if (index < self.block_order.items.len) {
                    if (self.block_order.items[index]) |i| return objects[i];
                }
            } else {
                // getlast jumps from BLOCKEND to BLOCK, hiding its
                // contents. Forward searches for shapes also skip blocks.
                for (0..objects.len) |i| {
                    const o = objects[if (reverse) objects.len - 1 - i else i];
                    if (o.inside_block or o.kind != kind) continue;
                    if (n <= 1) return o;
                    n -= 1;
                }
            }
            return self.placeWarning(l.*, try std.fmt.allocPrint(self.a, "there is no {d}th {s}", .{ requested, if (reverse) "last" else "" }));
        }
        return self.lookup(word) orelse self.placeWarning(l.*, try std.fmt.allocPrint(self.a, "no such place as {s}", .{word}));
    }
    fn named(self: *Layout, w: Str) bool {
        return (!self.grap and w.len != 0 and std.ascii.isUpper(w[0])) or ordinal(w) != null or eq(w, "last") or eq(w, "Here") or eq(w, "here") or self.lookup(w) != null;
    }
    fn textOperand(self: *Layout, l: *Lexer) !Str {
        if (l.accept("sprintf")) return self.sprintf(l, false);
        const text = l.take();
        if (!quoted(text)) return error.MissingLabel;
        return text[1 .. text.len - 1];
    }
    fn isFunction(name: Str) bool {
        for ([_]Str{ "sin", "cos", "sqrt", "atan2", "log", "exp", "int", "max", "min" }) |builtin| if (eq(name, builtin)) return true;
        return false;
    }
    fn boolean(condition: bool) f64 {
        return if (condition) 1 else 0;
    }
    // yacc has already scanned one token when it reduces an expression.
    // eprint consumes the rest of the line. A completed expression can
    // still reach print or assignment with the replacement value.
    fn expressionWarning(self: *Layout, l: *Lexer, message: Str) !void {
        // A substituted zero may itself be a divisor. Keep the initial warning.
        if (self.warning_input != null or self.recovering) return;
        self.warning = message;
        self.warning_input = l.*;
        var look = l.*;
        const token = look.take();
        if (!ends(token) and !eq(token, ")")) return error.PictureWarning;
        l.rest = l.rest[0 .. l.rest.len - look.rest.len];
    }
    // getcomp and getblk reduce immediately, before yacc requests a
    // new token. The scanner itself looks ahead for longer spellings
    // of .wid and .rad and for the end of a variable name.
    fn component(self: *Layout, l: *Lexer, obj: Object, key: Str, point: bool) !f64 {
        const width = eq(key, "wid") or eq(key, "width");
        const height = eq(key, "ht") or eq(key, "height");
        const radius = eq(key, "rad") or eq(key, "radius");
        const variable = !width and !height and !radius;
        if (width or height) {
            if (point or (obj.kind == .move and obj.path.len == 0)) return 0;
            switch (obj.kind) {
                .box, .block, .text, .circle, .ellipse, .line, .arrow => return if (width) obj.size.x else obj.size.y,
                else => {},
            }
        } else if (radius) {
            if (!point and (obj.kind == .circle or obj.kind == .ellipse)) return obj.size.x / 2;
        } else if (obj.block) |block| {
            if (block.vars.map.get(key)) |n| return n;
        }
        if (self.warning_input == null) {
            // A leading single-letter corner wins over the dot that
            // would start a block variable (e.g. .bad scans as .b ad).
            if (variable and key.len > 1 and std.mem.findScalar(u8, "erwlntsbc", key[0]) != null) {
                self.warning_lookahead = .character;
                return self.placeWarning(l.*, "syntax error");
            }
            self.warning = if (!variable) "you asked for a weird dimension or position" else if (obj.block == null)
                try std.fmt.allocPrint(self.a, ".{s} is not in that block", .{key})
            else
                try std.fmt.allocPrint(self.a, "there is no .{s} in that []", .{key});
            self.warning_input = l.*;
            self.warning_lookahead = if (variable or eq(key, "wid") or eq(key, "rad")) .character else .none;
            l.rest = l.rest[0..0];
        }
        return 0;
    }
    pub fn value(self: *Layout, l: *Lexer, min: u8) anyerror!f64 {
        if (self.depth >= 100) return error.TooDeep;
        self.depth += 1;
        defer self.depth -= 1;
        var v: f64 = undefined;
        const corner = prefix(l);
        if (l.accept("-")) v = -try self.value(l, 6) else if (l.accept("+")) v = try self.value(l, 6) else if (l.accept("!")) v = boolean(try self.value(l, 6) == 0) else if (quoted(l.peek()) or eq(l.peek(), "sprintf")) {
            const lhs = try self.textOperand(l);
            const op = l.take();
            if (!eq(op, "==") and !eq(op, "!=")) return error.InvalidComparison;
            v = boolean(eq(lhs, try self.textOperand(l)) == eq(op, "=="));
        } else if (l.accept("(")) {
            v = try self.value(l, 1);
            try l.expect(")");
        } else if (self.named(l.peek())) {
            const obj = try self.place(l);
            try l.expect(".");
            var key = l.take();
            const has_corner = l.accept(".");
            const p = if (corner) |side| obj.anchor(side) else if (has_corner) obj.anchor(key) else obj.anchor("");
            if (has_corner) key = l.take();
            v = if (eq(key, "x")) p.x else if (eq(key, "y")) p.y else try self.component(l, obj, key, corner != null or has_corner);
        } else {
            const w = l.take();
            if (w.len == 0) return error.Syntax;
            if (std.ascii.isDigit(w[0]) or w[0] == '.') v = try std.fmt.parseFloat(f64, w) else if ((!self.grap or min == 1) and l.accept("=")) {
                // pic's asgn production is an operand at any precedence.
                // Its right side is a complete expression, even in 2*x=3+4.
                v = try self.value(l, 1);
                if (self.grap) try self.vars.map.put(self.a, w, v) else try self.vars.assign(self.a, w, v);
            } else if (eq(w, "rand") and l.accept("(")) {
                try l.expect(")");
                const io = self.io orelse return error.MissingRandomSource;
                var bits: u32 = undefined;
                io.random(std.mem.asBytes(&bits));
                bits &= 0x7fffffff;
                // grap normalizes by RAND_MAX. pic retains the original
                // 15-bit divisor and casts the host rand() result to float.
                v = if (self.grap) @as(f64, @floatFromInt(bits)) / 2147483647.0 else @as(f32, @floatFromInt(bits)) / 32767.0;
            } else if (self.grap and !self.vars.map.contains(w) and !isFunction(w)) {
                if (eq(w, "x") or eq(w, "y")) return error.AxisAsNumber;
                return error.UndefinedVariable;
            } else if (l.accept("(")) {
                const x = try self.value(l, 1);
                const y = if (l.accept(",")) try self.value(l, 1) else 0;
                try l.expect(")");
                v = if (eq(w, "sin")) @sin(x) else if (eq(w, "cos")) @cos(x) else if (eq(w, "sqrt")) @sqrt(x) else if (eq(w, "atan2")) std.math.atan2(x, y) else if (eq(w, "log")) @log10(x) else if (eq(w, "exp")) std.math.pow(f64, 10, x) else if (eq(w, "int")) @trunc(x) else if (eq(w, "max")) @max(x, y) else if (eq(w, "min")) @min(x, y) else return error.UnknownFunction;
            } else if (self.recovering and (eq(w, "print") or std.meta.stringToEnum(Kind, w) != null or direction(w) != null)) {
                // Statement keywords cannot be substituted as an undefined
                // scalar when a skipped sentinel leaves thru mode active.
                return error.Syntax;
            } else if (self.vars.lookup(w)) |n| {
                v = n;
            } else {
                try self.expressionWarning(l, try std.fmt.allocPrint(self.a, "no such variable as {s}", .{w}));
                v = 0;
            }
        }
        var previous_prec: u8 = 0;
        while (true) {
            const prec = precedence(l.peek());
            if (prec < min) break;
            const op = l.take();
            // pic's comparison tokens are nonassociative. Parentheses
            // and the right operand of a logical operator have their own
            // expression context.
            if (!self.grap and prec == 3 and previous_prec == 3) {
                self.warning_input = l.*;
                self.warning_lookahead = .none;
                self.warning = "syntax error";
                return error.PictureWarning;
            }
            previous_prec = prec;
            var rhs = try self.value(l, if (op[0] == '^') prec else prec + 1);
            if ((op[0] == '/' and rhs == 0) or (op[0] == '%' and @trunc(rhs) == 0)) {
                if (self.grap) {
                    self.grap_fallback = if (op[0] == '/') v else 0;
                    return if (op[0] == '/') error.DivisionByZero else error.ModuloByZero;
                }
                try self.expressionWarning(l, if (op[0] == '/') "division by 0" else "mod division by 0");
                rhs = 1;
            }
            v = switch (op[0]) {
                '|' => boolean(v != 0 or rhs != 0),
                '&' => boolean(v != 0 and rhs != 0),
                '=' => boolean(v == rhs),
                '!' => boolean(v != rhs),
                '<' => boolean(if (op.len == 1) v < rhs else v <= rhs),
                '>' => boolean(if (op.len == 1) v > rhs else v >= rhs),
                '+' => v + rhs,
                '-' => v - rhs,
                '*' => v * rhs,
                '/' => v / rhs,
                // The C grammar takes a signed integer remainder. Its
                // zero is positive even when the dividend was negative.
                '%' => @rem(@trunc(v), @trunc(rhs)) + 0.0,
                '^' => std.math.pow(f64, v, rhs),
                else => unreachable,
            };
        }
        if (!self.allow_nonfinite and !std.math.isFinite(v)) return error.BadNumber;
        return v;
    }
    pub fn sprintf(self: *Layout, l: *Lexer, raw_without_args: bool) !Str {
        var count: usize = 0;
        return self.sprintfCount(l, raw_without_args, &count);
    }
    pub fn sprintfCount(self: *Layout, l: *Lexer, raw_without_args: bool, count: *usize) anyerror!Str {
        if (self.depth >= 100) return error.TooDeep;
        self.depth += 1;
        defer self.depth -= 1;
        count.* = 0;
        try l.expect("(");
        const fmt = if (!self.grap and l.accept("sprintf")) try self.sprintf(l, false) else blk: {
            const token = l.take();
            if (!quoted(token)) return error.InvalidFormat;
            break :blk token[1 .. token.len - 1];
        };
        if (raw_without_args and l.accept(")")) return fmt;

        // pic's sprintgen always passes the first five exprlist slots to
        // sprintf. It resets the insertion index but leaves values intact.
        // Surplus expressions still run, including any assignments.
        const saved_nonfinite = self.allow_nonfinite;
        defer self.allow_nonfinite = saved_nonfinite;
        if (!self.grap) self.allow_nonfinite = true;
        while (l.accept(",")) {
            const v = try self.value(l, 1);
            if (count.* < self.format_args.len) self.format_args[count.*] = v;
            count.* += 1;
        }
        try l.expect(")");

        var out = std.Io.Writer.Allocating.init(self.a);
        var i: usize = 0;
        var arg: usize = 0;
        while (i < fmt.len) {
            if (fmt[i] != '%' or (i + 1 < fmt.len and fmt[i + 1] == '%')) {
                try out.writer.writeByte(fmt[i]);
                i += if (fmt[i] == '%') @as(usize, 2) else 1;
                continue;
            }
            const start = i;
            i += 1;
            while (i < fmt.len and std.mem.findScalar(u8, "-+ #0123456789.", fmt[i]) != null) i += 1;
            const fields = fmt[start..i];
            if (i < fmt.len and fmt[i] == 'l') i += 1;
            if (i == fmt.len or arg == self.format_args.len or (self.grap and arg >= count.*)) return error.InvalidFormat;
            const verb = fmt[i];
            const spec = if (fields.len != i - start or verb == 'F')
                try std.mem.concat(self.a, u8, &.{ fields, if (verb == 'F') "f" else fmt[i..][0..1] })
            else
                fmt[start .. i + 1];
            const v = self.format_args[arg];
            if (std.math.isFinite(v)) {
                try out.writer.writeAll(try self.formatted(spec, v));
            } else {
                // These commands use libc's spelling, sign and space
                // padding for infinities and NaNs, including %E and %G.
                const flags = try @import("../floatfmt.zig").Format.parse(spec);
                const sign = if (std.math.signbit(v)) @as(?u8, '-') else flags.sign;
                const pad = flags.width -| (3 + @as(usize, @intFromBool(sign != null)));
                if (!flags.left) try out.writer.splatByteAll(' ', pad);
                if (sign) |ch| try out.writer.writeByte(ch);
                const upper = std.ascii.isUpper(verb);
                if (std.math.isNan(v)) try out.writer.writeAll(if (upper) "NAN" else "nan") else try out.writer.writeAll(if (upper) "INF" else "inf");
                if (flags.left) try out.writer.splatByteAll(' ', pad);
            }
            arg += 1;
            i += 1;
        }
        const text = out.written();
        return if (self.tex and text.len > 999) text[0..999] else text;
    }
    pub fn formatted(self: *Layout, format: Str, v: f64) !Str {
        var buffer = std.Io.Writer.Allocating.init(self.a);
        var fmt = try @import("../floatfmt.zig").Format.parse(format);
        fmt.printf = true;
        if (v == 0 and std.math.signbit(v)) fmt.sign = '-';
        try fmt.print(&buffer.writer, v, false);
        return std.mem.trimEnd(u8, buffer.written(), "\n");
    }
    fn defaultLength(self: *Layout, kind: Kind, d: P) f64 {
        if (kind == .move) return self.get(if (d.x != 0) "movewid" else "moveht");
        return self.get(if (d.x != 0) "linewid" else "lineht");
    }
    fn beginsValue(self: *Layout, word: Str) bool {
        if (word.len == 0) return false;
        if (std.ascii.isDigit(word[0]) or word[0] == '.' or eq(word, "(") or eq(word, "+") or eq(word, "-") or eq(word, "!")) return true;
        return isFunction(word) or eq(word, "rand") or self.named(word) or self.vars.lookup(word) != null;
    }
    fn optional(self: *Layout, l: *Lexer, fallback: f64) !f64 {
        if (self.beginsValue(l.peek())) return self.value(l, 1);
        return fallback;
    }
    fn position(self: *Layout, l: *Lexer) anyerror!P {
        if (self.depth >= 100) return error.TooDeep;
        self.depth += 1;
        defer self.depth -= 1;
        var p = try self.positionTerm(l);
        while (eq(l.peek(), "+") or eq(l.peek(), "-")) {
            const sign: f64 = if (l.take()[0] == '+') 1 else -1;
            p = asPlace(p.add((try self.positionTerm(l)).mul(sign)));
        }
        return p;
    }

    // Disambiguate a grouped position from a parenthesized coordinate
    // or interpolation fraction without executing assignments or rand().
    fn groupedPosition(self: *Layout, input: Lexer) !bool {
        var l = input;
        if (!l.accept("(")) return false;
        const body = l.rest;
        var nesting: usize = 1;
        while (true) {
            const word = l.take();
            if (word.len == 0 or eq(word, ";")) return error.Syntax;
            if (eq(word, "(")) nesting += 1;
            if (eq(word, ")")) {
                nesting -= 1;
                if (nesting == 0) return self.printsPosition(.{ .rest = body[0 .. body.len - l.rest.len - 1], .pic_words = input.pic_words });
            }
        }
    }
    fn dimension(key: Str) bool {
        if (key.len == 0) return false;
        for ([_]Str{ "e", "east", "r", "right", "w", "west", "l", "left", "n", "north", "t", "top", "s", "south", "b", "bot", "bottom", "c", "center", "start", "end", "ne", "se", "nw", "sw" }) |side| {
            if (eq(key, side)) return false;
        }
        return true;
    }
    fn positionTerm(self: *Layout, l: *Lexer) anyerror!P {
        if (try self.groupedPosition(l.*)) {
            try l.expect("(");
            var p = try self.position(l);
            if (l.accept(",")) p.y = (try self.position(l)).y;
            try l.expect(")");
            return p;
        }
        var trial = l.*;
        const corner = prefix(&trial);
        if (self.named(trial.peek())) {
            const o = try self.place(&trial);
            const side = corner orelse if (trial.accept(".")) trial.take() else "";
            if (!dimension(side) and !eq(trial.peek(), ".")) {
                l.* = trial;
                return o.anchor(side);
            }
        }
        const x = try self.value(l, 4);
        const angled = l.accept("<");
        if (angled or l.accept("between")) {
            const a = try self.position(l);
            try l.expect(if (angled) "," else "and");
            const b = try self.position(l);
            if (angled) try l.expect(">");
            return asPlace(a.add(b.sub(a).mul(x)));
        }
        try l.expect(",");
        return .{ .x = x, .y = try self.value(l, 4) };
    }
    // Decide which grammar production follows print without evaluating
    // expressions twice. Commas in function argument lists are not pairs.
    fn printsPosition(self: *Layout, input: Lexer) !bool {
        var l = input;
        while (!ends(l.peek())) {
            if (l.accept(",") or l.accept("between")) return true;
            if (self.named(l.peek())) {
                _ = try self.place(&l);
                if (!l.accept(".")) return true;
                const key = l.take();
                if (l.accept(".")) {
                    _ = l.take();
                    continue;
                }
                if (!dimension(key)) return true;
                continue;
            }
            const word = l.take();
            if (isFunction(word) and l.accept("(")) {
                var depth: usize = 1;
                while (depth > 0) {
                    const arg = l.take();
                    if (ends(arg)) return error.Syntax;
                    if (eq(arg, "(")) depth += 1;
                    if (eq(arg, ")")) depth -= 1;
                }
            }
        }
        return false;
    }

    // A warning in a copied macro can splice two statements together.
    // yacc requires a terminator before reducing PRINT or assignment.
    fn checkTerminator(self: *Layout, l: *Lexer) !void {
        if (self.recovering and !ends(l.peek())) return error.Syntax;
    }

    fn printStatement(self: *Layout, l: *Lexer) !void {
        const out = self.out orelse return error.MissingOutput;
        if (quoted(l.peek()) or eq(l.peek(), "sprintf")) {
            const text = try self.textOperand(l);
            try self.checkTerminator(l);
            try out.writeAll(text);
        } else if (try self.printsPosition(l.*)) {
            const p = try self.position(l);
            try self.checkTerminator(l);
            try out.print("{s}, {s}", .{ try self.formatted("%g", p.x), try self.formatted("%g", p.y) });
        } else {
            self.allow_nonfinite = true;
            defer self.allow_nonfinite = false;
            const v = try self.value(l, 1);
            try self.checkTerminator(l);
            if (std.math.isFinite(v)) {
                try out.writeAll(try self.formatted("%g", v));
            } else {
                if (std.math.signbit(v)) try out.writeByte('-');
                try out.writeAll(if (std.math.isNan(v)) "nan" else "inf");
            }
        }
        try out.writeByte('\n');
    }

    // A bare place (including a parenthesized place) aliases the object.
    // A corner, coordinate pair or offset instead creates a new point.
    fn assignedPlace(self: *Layout, l: *Lexer) !Object {
        var trial = l.*;
        var nesting: usize = 0;
        while (trial.accept("(")) nesting += 1;
        if (self.named(trial.peek())) {
            const o = try self.place(&trial);
            while (nesting != 0 and trial.accept(")")) nesting -= 1;
            if (nesting == 0 and ends(trial.peek())) {
                l.* = trial;
                return o;
            }
        }
        return .{ .kind = .move, .center = try self.position(l) };
    }
    fn finish(self: *Layout, o: Object, names: []const Str) !void {
        if (o.path.len != 0) {
            for (o.path) |pt| self.bounds.include(pt);
            if (o.kind == .arc) self.bounds.arcExtrema(o);
        } else if (o.kind != .troff) {
            self.bounds.include(o.center.sub(o.size.mul(0.5)));
            self.bounds.include(o.center.add(o.size.mul(0.5)));
        }
        for (names) |name| try self.places.put(self.a, name, o);
        try self.objects.append(self.a, o);
    }
    // Standalone text replaces the last string's modifiers. On shapes
    // the same isolated modifier reserves a row without a label.
    fn isolatedModifier(self: *Layout, labels: *std.ArrayList(Text), kind: Kind, word: Str) !bool {
        var text = Text{ .value = "" };
        if (!text.modify(word)) return false;
        if (kind == .text) {
            if (labels.items.len == 0) return error.MissingLabel;
            const last = &labels.items[labels.items.len - 1];
            text.value = last.value;
            last.* = text;
        } else {
            text.missing = true;
            try labels.append(self.a, text);
        }
        return true;
    }
    fn primitive(self: *Layout, l: *Lexer, names: []const Str, kind: Kind, group: ?*Block) !void {
        var o = Object{ .kind = kind, .head_size = .{ .x = self.get("arrowwid"), .y = self.get("arrowht") }, .head_count = @intFromFloat(@max(2, @min(100, self.get("arrowhead")))) };
        const linear = kind == .line or kind == .arrow or kind == .spline or kind == .move;
        var radius = self.get(if (kind == .arc) "arcrad" else "circlerad");
        o.size = switch (kind) {
            .box => .{ .x = self.get("boxwid"), .y = self.get("boxht") },
            .ellipse => .{ .x = self.get("ellipsewid"), .y = self.get("ellipseht") },
            .text => .{ .x = self.get("textwid"), .y = self.get("textht") },
            .block => self.bounds.hi.sub(self.bounds.lo),
            else => .{},
        };
        var start = self.pos;
        var at: ?P = null;
        var with: Str = "";
        var reference: ?P = null;
        var steps: std.ArrayList(P) = .empty;
        var labels: std.ArrayList(Text) = .empty;
        var delta = P{};
        var has = false;
        var cw = false;
        var height_set = false;
        // An unqualified length uses curdir() while collecting attributes,
        // before linegen applies any explicit directions on this primitive.
        const initial_dir = self.dir;
        while (!ends(l.peek())) {
            const before = l.*;
            const w = l.take();
            if (quoted(w) or eq(w, "sprintf")) {
                const label = if (quoted(w)) w[1 .. w.len - 1] else try self.sprintf(l, false);
                var text = Text{ .value = label };
                while (text.modify(l.peek())) _ = l.take();
                try labels.append(self.a, text);
            } else if (try self.isolatedModifier(&labels, kind, w)) {
                continue;
            } else if (eq(w, "ht") or eq(w, "height") or eq(w, "wid") or eq(w, "width")) {
                const num = try self.optional(l, 0);
                const size = if (linear or kind == .arc) &o.head_size else &o.size;
                if (w[0] == 'h') {
                    size.y = num;
                    height_set = true;
                } else if (kind == .circle) radius = num / 2 else size.x = num;
            } else if (eq(w, "rad") or eq(w, "radius") or eq(w, "diam") or eq(w, "diameter")) {
                radius = try self.optional(l, 0);
                if (w[0] == 'd') radius /= 2;
                if (kind == .ellipse) o.size.x = radius * 2;
            } else if (eq(w, "at") or eq(w, "from")) {
                const p = try self.position(l);
                if (linear or (kind != .block and eq(w, "from"))) start = p else at = p;
            } else if (eq(w, "with")) {
                if (l.accept(".")) {
                    with = l.take();
                    reference = null;
                    if (group) |block| {
                        if (block.names.get(with)) |member| {
                            reference = member.anchor(if (l.accept(".")) l.take() else "");
                            with = "";
                        }
                    }
                } else {
                    const p = try self.position(l);
                    if (group != null) {
                        reference = p;
                        with = "";
                    }
                }
            } else if (eq(w, "same")) {
                switch (kind) {
                    .line, .arrow, .spline, .move => {
                        delta = if (kind == .move) self.previous.move else self.previous.line;
                        has = true;
                    },
                    .box => o.size = self.previous.box,
                    .ellipse => o.size = self.previous.ellipse,
                    .circle => radius = self.previous.circle.x / 2,
                    else => {},
                }
            } else if (eq(w, "dotted") or eq(w, "dashed") or eq(w, "dot") or eq(w, "dash")) {
                o.dot = w[1] == 'o';
                o.dash = @as(f32, @floatCast(try self.optional(l, self.get("dashwid"))));
            } else if (eq(w, "fill")) {
                o.fill = try self.optional(l, self.get("fillval"));
            } else if (eq(w, "invis") or eq(w, "invisible") or (!self.tex and eq(w, "noedge"))) {
                if (!self.tex or kind != .text) o.invis = true;
                _ = try self.optional(l, 0);
            } else if (eq(w, "->")) {
                o.heads |= 2;
            } else if (eq(w, "<-")) {
                o.heads |= 1;
            } else if (eq(w, "<->")) {
                o.heads = 3;
            } else if (eq(w, "cw") or eq(w, "clockwise") or eq(w, "ccw") or eq(w, "size")) {
                if (eq(w, "cw") or eq(w, "clockwise")) cw = true;
                _ = try self.optional(l, 0);
            } else if (eq(w, "chop")) {
                // The pinned linegen reads chop amounts but leaves its chop counter zero.
                var trial = l.*;
                const name = trial.take();
                if (!self.tex and self.lookup(name) != null and !eq(trial.peek(), ".")) {
                    l.* = trial;
                } else _ = try self.optional(l, self.get("circlerad"));
            } else if (eq(w, "then") or eq(w, "by") or eq(w, "to")) {
                if (eq(w, "then")) _ = try self.optional(l, 0);
                if (has and kind != .move) {
                    try steps.append(self.a, delta);
                    delta = .{};
                    has = false;
                }
                if (!eq(w, "then")) {
                    delta = try self.position(l);
                    if (eq(w, "to")) {
                        delta = delta.sub(start);
                        for (steps.items) |step| delta = delta.sub(step);
                    }
                    has = true;
                }
            } else {
                const explicit = direction(w);
                const d = explicit orelse initial_dir;
                const amount = if (explicit != null)
                    try self.optional(l, self.defaultLength(kind, d))
                else blk: {
                    // A lowercase identifier not matched by the attribute
                    // vocabulary is a variable, even on its first use.
                    if (!self.beginsValue(w) and !std.ascii.isLower(w[0])) return error.UnknownAttribute;
                    l.* = before;
                    break :blk try self.value(l, 1);
                };
                if (linear or kind == .arc) self.dir = d;
                if (linear) {
                    delta = delta.add(d.mul(amount));
                    has = true;
                }
            }
        }
        o.labels = labels.items;
        if (kind == .text and !height_set) o.size.y *= @floatFromInt(o.labels.len);
        if (linear) {
            if (kind == .arrow and o.heads == 0) o.heads = 2;
            if (!has) {
                delta = self.dir.mul(self.defaultLength(kind, self.dir));
            }
            if (kind == .move) self.previous.move = delta else self.previous.line = delta;
            try steps.append(self.a, delta);
            o.path = try self.a.alloc(P, steps.items.len + 1);
            o.path[0] = start;
            for (steps.items, 0..) |step, i| o.path[i + 1] = o.path[i].add(step);
            const last = o.path.len - 1;
            self.pos = o.path[last];
            o.center = if (kind == .move) self.pos else o.path[0].midpoint(self.pos);
            o.size = self.pos.sub(o.path[0]);
        } else if (kind == .arc) {
            const sign: f64 = if (cw) -1 else 1;
            const normal = P{ .x = -self.dir.y * sign, .y = self.dir.x * sign };
            o.center = at orelse start.add(normal.mul(radius));
            const end = if (has) start.add(delta) else start.add(normal.add(self.dir).mul(radius));
            if (!has) {
                self.dir = normal;
            } else if (at == null) {
                const half = delta.mul(0.5);
                const square = half.x * half.x + half.y * half.y;
                if (radius <= 0) radius = square;
                if (radius == 0 or !std.math.isFinite(square)) return error.InvalidRadius;
                // Pic doubles undersized radii until the chord fits strictly.
                while (radius * radius <= square) radius *= 2;
                const angle = std.math.atan2(half.y, half.x) + sign * std.math.pi / 2;
                const height = @sqrt(radius * radius - square);
                o.center = start.add(half).add(.{ .x = height * @cos(angle), .y = height * @sin(angle) });
            }
            o.clockwise = cw;
            o.arc_radius = radius;
            if (cw) o.heads = @bitReverse(o.heads);
            o.path = try self.a.dupe(P, if (cw) &.{ end, start } else &.{ start, end });
            const diameter = 2 * dist(o.path[0].sub(o.center));
            o.size = .{ .x = diameter, .y = diameter };
            self.pos = end;
        } else {
            if (kind == .circle) o.size = .{ .x = radius * 2, .y = radius * 2 };
            switch (kind) {
                .box => self.previous.box = o.size,
                .circle => self.previous.circle = o.size,
                .ellipse => self.previous.ellipse = o.size,
                else => {},
            }
            if (!self.recovering and (kind == .circle or kind == .ellipse) and (o.size.x <= 0 or o.size.y <= 0)) {
                const r = @min(o.size.x, o.size.y) / 2;
                if (self.warning_input != null) return error.PictureWarning;
                self.warning = try std.fmt.allocPrint(self.a, "{s} has invalid radius {s}\n", .{ @tagName(kind), try self.formatted("%g", r) });
                return error.PictureWarning;
            }
            const half = P{ .x = o.size.x * self.dir.x / 2, .y = o.size.y * self.dir.y / 2 };
            o.center = at orelse self.pos.add(half);
            if (with.len != 0) o.center = o.center.add(o.center.sub(o.anchor(with)));
            if (reference) |p| o.center = o.center.add(self.bounds.lo.midpoint(self.bounds.hi).sub(p));
            self.pos = o.center.add(half);
            if (group) |block| {
                o.block = block;
                const shift = o.center.sub(self.bounds.lo.midpoint(self.bounds.hi));
                block.translateNames(shift);
                for (self.objects.items[block.first..]) |*child| {
                    // Traverse each nested block once, regardless of how
                    // many aliases point to it in the name table.
                    if (child.block) |inner| inner.translateNames(shift);
                    child.inside_block = true;
                    child.center = child.center.add(shift);
                    for (child.path) |*pt| pt.* = pt.add(shift);
                }
            }
        }
        o.exit = self.pos;
        try self.finish(o, names);
    }
    fn ifCondition(self: *Layout, l: *Lexer) !f64 {
        if (!self.grap or !quoted(l.peek())) return self.value(l, 1);
        // grap.y reduces bare string comparisons as a left-recursive
        // if_expr. Parenthesized comparisons enter the numeric grammar.
        var result = try self.value(l, 3);
        while (eq(l.peek(), "&&") or eq(l.peek(), "||")) {
            const op = l.take();
            const rhs = try self.value(l, 3);
            result = if (op[0] == '&') boolean(result != 0 and rhs != 0) else boolean(result != 0 or rhs != 0);
        }
        return result;
    }
    fn expandPart(self: *Layout, input: Str) !Lexer {
        const defs = self.macros.?;
        const trace = defs.trace.?;
        trace.* = .{ .history = trace.history };
        self.part_source = input;
        self.expanded = try defs.expand(self.io.?, self.a, input, 0);
        return .{ .rest = self.expanded, .pic_words = true };
    }

    // A selected arm or iteration is a pushed input string. Its definitions
    // survive the return, but the enclosing scanner resumes at its delimiter.
    fn pushed(self: *Layout, text: Str, level: usize, lookahead: bool) !void {
        const defs = self.macros.?;
        var saved = defs.pause.?;
        const trace = defs.trace.?;
        if (self.source_trace != null) try trace.emit(self.out.?, self.expanded.len);
        const parent = trace.*;
        const loc = defs.source;
        const source = self.part_source;
        const expanded = self.expanded;
        const offset = self.part_offset;
        const physical = self.pushed_offset;
        if (physical == null and saved.stream == null) {
            var next = Lexer{ .rest = saved.tail };
            if (lookahead) _ = next.take();
            self.pushed_offset = offset + source.len - next.rest.len;
        }
        if (saved.stream == null) {
            if (defs.source) |*src| {
                src.line += std.mem.countScalar(u8, source[0 .. source.len - saved.tail.len], '\n');
                if (!lookahead) src.line -|= 1;
            }
            if (trace.history) |history| history.add("\n");
        }
        var inner = try self.expandPart(text);
        self.parse(&inner, level) catch |err| {
            // A copy ignores the injected .PE. Skip the physical line
            // read by eprint and continue the remaining iterations.
            if (err != error.PictureWarning or saved.stream != null or physical != null or loc.?.resume_at == null or self.recovering) return err;
            var pending = self.warning_input orelse inner;
            const newline = self.warning_lookahead == .character and std.mem.startsWith(u8, pending.rest, "\n");
            if (self.warning_lookahead == .token and !pending.accept(";")) return err;
            const end = self.expanded.len - pending.rest.len;
            const terminated = end > 0 and self.expanded[end - 1] == '\n';
            const rest = source[self.pushed_offset.? - offset ..];
            self.copied_warning = .{
                .file = loc.?.file,
                .line = loc.?.line + std.mem.countScalar(u8, source[0 .. source.len - rest.len], '\n'),
                .rest = rest,
                .context = try trace.context(self.a, self.expanded, end - @as(usize, @intFromBool(terminated))),
                .newline = newline,
            };
            saved.tail = rest[@min(std.mem.sliceTo(rest, '\n').len + 1, rest.len, 199)..];
            self.warning_input = null;
            self.recovering = true;
        };
        if (self.source_trace != null) try trace.emit(self.out.?, self.expanded.len);
        if (trace.failure != null) {
            if (saved.stream != null) return error.CopyFailed;
            var tail = saved.tail;
            if (lookahead and std.mem.startsWith(u8, tail, "\n")) tail = tail[1..];
            self.failure_tail = tail;
            return error.CopyFailed;
        }
        self.pushed_offset = physical;
        self.part_source = source;
        self.part_offset = offset;
        self.expanded = expanded;
        defs.source = loc;
        trace.* = parent;
        defs.pause = saved;
    }

    fn controlBody(self: *Layout, text: Str, level: usize, lookahead: bool) !void {
        if (self.macros) |defs| if (defs.pause) |pause| {
            const pos = @intFromPtr(text.ptr) -% @intFromPtr(self.expanded.ptr);
            if (pos >= pause.offset and pos < self.expanded.len) {
                return self.pushed(try std.mem.concat(self.a, u8, &.{ text, "\n" }), level, lookahead);
            }
        };
        var inner = Lexer{ .rest = text };
        try self.parse(&inner, level);
    }

    // Continue inside the current block, retaining its local variables,
    // coordinates and object list while expanding the following statements.
    fn resumeInput(self: *Layout, l: *Lexer, level: usize) !bool {
        const defs = self.macros orelse return false;
        var pause = defs.pause orelse return false;
        if (@intFromPtr(l.rest.ptr) + l.rest.len != @intFromPtr(self.expanded.ptr) + self.expanded.len) return false;
        if (self.source_trace) |trace| try trace.emit(self.out.?, self.expanded.len);
        if (pause.stream) |stream| {
            const loc = defs.source;
            for (stream.rows) |row| {
                defs.source = .{ .file = stream.row_source.file, .line = row.line, .out = self.out.? };
                try self.pushed(row.text, level + 1, true);
            }
            if (stream.origin.input.len != 0) {
                defs.source = .{ .file = stream.origin.file, .line = stream.origin.first, .resume_at = stream.origin.resume_at, .out = self.out.? };
                try self.pushed(stream.origin.input, level + 1, true);
            }
            defs.source = loc;
            if (self.source_trace != null) if (stream.return_line) |line|
                try self.out.?.print(".lf {d} {s}\n", .{ line, loc.?.file });
        }
        if (pause.calls.items.len != 0) {
            const frame = try pause.resumeCalls(self.a);
            if (frame.rest.len != 0) try self.pushed(frame.rest, level + 1, true);
        }
        defs.pause = null;
        if (pause.tail.len == 0) return false;
        const consumed = self.part_source.len - pause.tail.len;
        self.part_offset += consumed;
        if (defs.source) |*src| src.line += std.mem.countScalar(u8, self.part_source[0..consumed], '\n');
        l.* = try self.expandPart(pause.tail);
        return true;
    }

    pub fn control(self: *Layout, ctx: anytype, l: *Lexer, word: Str, level: usize, consumed: bool) anyerror!bool {
        if (!consumed and (eq(word, "for") or eq(word, "if"))) _ = l.take();
        if (eq(word, "for")) {
            const index = l.take();
            if (!l.accept("=")) try l.expect("from");
            var n = try self.value(l, 1);
            try l.expect("to");
            const stop = try self.value(l, 1);
            var op: u8 = '+';
            var by: f64 = 1;
            if (l.accept("by") or (self.grap and l.accept("step"))) {
                if (precedence(l.peek()) != 0) op = l.take()[0] else if (self.grap) op = ' ';
                by = try self.value(l, 1);
            }
            try l.expect("do");
            const body = try @import("expand.zig").body(l);
            if (comptime @TypeOf(ctx) != *Layout) try ctx.forHeader(index, n, stop, op, by, body);
            var count: usize = 0;
            while (n <= stop * 1.001) : (count += 1) {
                if (count >= 100000) return error.IterationLimit;
                try self.vars.map.put(self.a, index, n);
                if (comptime @TypeOf(ctx) == *Layout) try ctx.controlBody(body, level + 1, false) else try ctx.parseBody(body, level + 1, count);
                // The loop body may assign the control variable.
                const current = self.vars.get(index);
                const next = switch (op) {
                    '-' => current - by,
                    '*' => current * by,
                    '/' => current / by,
                    else => current + by,
                };
                // grap endfor applies the step to the value left by the
                // body, which may deliberately revisit earlier indices.
                if (next <= n and (!self.grap or next <= current)) return error.BadIncrement;
                n = next;
            }
            try self.vars.map.put(self.a, index, n);
            return true;
        }
        if (eq(word, "if")) {
            const condition = try self.ifCondition(l);
            const cond = condition != 0;
            try l.expect("then");
            const yes = try @import("expand.zig").body(l);
            const no = if (l.accept("else")) try @import("expand.zig").body(l) else null;
            if (comptime @TypeOf(ctx) != *Layout) {
                try ctx.branch(condition, yes, no, level + 1);
                return true;
            }
            try ctx.controlBody(if (cond) yes else no orelse return true, level + 1, no == null);
            return true;
        }
        return false;
    }
    pub fn parse(self: *Layout, l: *Lexer, level: usize) anyerror!void {
        if (level > 40) return error.TooDeep;
        l.pic_words = !self.grap;
        while (true) {
            if (self.warning_input != null) return error.PictureWarning;
            while (l.accept(";")) {}
            if (l.peek().len == 0) {
                if (try self.resumeInput(l, level)) continue;
                break;
            }
            if (l.accept("]") or l.accept("}")) break;
            var saved = l.*;
            var word = l.take();
            if (self.source_trace) |trace| {
                // Nested blocks and control bodies are slices of the
                // expanded source. Emit transitions after leading spaces.
                const end = @intFromPtr(word.ptr) + word.len;
                const start = @intFromPtr(self.expanded.ptr);
                if (end >= start and end <= start + self.expanded.len) try trace.emit(self.out.?, end - start);
            }
            var names: std.ArrayList(Str) = .empty;
            while (l.accept(":")) {
                try names.append(self.a, word);
                while (l.accept(";")) {}
                saved = l.*;
                word = l.take();
            }
            if (eq(word, ".")) {
                const end = std.mem.findScalar(u8, l.rest, '\n') orelse l.rest.len;
                const text = try std.mem.concat(self.a, u8, &.{ ".", l.rest[0..end] });
                try self.finish(.{ .kind = .troff, .labels = try self.a.dupe(Text, &.{.{ .value = text }}) }, names.items);
                l.rest = l.rest[end..];
                continue;
            }
            if (try self.control(self, l, word, level, true)) continue;
            if (l.accept("=")) {
                const n = try self.value(l, 1);
                try self.checkTerminator(l);
                try self.vars.assign(self.a, word, n);
                continue;
            }
            if (direction(word)) |d| {
                self.dir = d;
                continue;
            }
            if (eq(word, "print")) {
                try self.printStatement(l);
                continue;
            }
            if (eq(word, "reset")) {
                try self.vars.reset(self.a, l);
                continue;
            }
            // Adjacent brackets are the BLOCK token used by "last []",
            // not a block statement. Whitespace separates the delimiters.
            if (eq(word, "[") and std.mem.startsWith(u8, l.rest, "]")) {
                _ = l.take();
                self.warning_lookahead = .none;
                return self.placeWarning(l.*, "syntax error");
            }
            if (eq(word, "{") or eq(word, "[")) {
                const pos = self.pos;
                const dir = self.dir;
                const bounds = self.bounds;
                if (word[0] == '[') {
                    const ordinal_index = self.block_order.items.len;
                    try self.block_order.append(self.a, null);
                    const block = try self.a.create(Block);
                    block.* = .{ .first = self.objects.items.len, .vars = .{ .parent = self.vars } };
                    self.bounds = .{};
                    self.pos = .{};
                    {
                        const outer = Outer{ .names = self.places, .parent = self.outer };
                        const vars = self.vars;
                        self.vars = &block.vars;
                        self.outer = &outer;
                        self.places = .empty;
                        defer {
                            self.vars = vars;
                            self.outer = outer.parent;
                            self.places = outer.names;
                        }
                        try self.parse(l, level + 1);
                        block.names = self.places;
                    }
                    self.pos = pos;
                    self.dir = dir;
                    // pic collapses untouched bounds at their upper limit.
                    // The resulting origin also translates named points.
                    // tpic keeps both sentinels, so the span is negative.
                    if (!self.tex) {
                        if (self.bounds.lo.x > self.bounds.hi.x) self.bounds.lo.x = self.bounds.hi.x;
                        if (self.bounds.lo.y > self.bounds.hi.y) self.bounds.lo.y = self.bounds.hi.y;
                    }
                    try self.primitive(l, names.items, .block, block);
                    self.block_order.items[ordinal_index] = self.objects.items.len - 1;
                    self.bounds = bounds;
                    const group = self.objects.items[self.objects.items.len - 1];
                    self.bounds.include(group.center.sub(group.size.mul(0.5)));
                    self.bounds.include(group.center.add(group.size.mul(0.5)));
                } else {
                    try self.parse(l, level + 1);
                    self.pos = pos;
                    self.dir = dir;
                }
                continue;
            }
            if (quoted(word) or eq(word, "sprintf")) {
                l.* = saved;
                try self.primitive(l, names.items, .text, null);
                continue;
            }
            if (std.meta.stringToEnum(Kind, word)) |kind| {
                try self.primitive(l, names.items, kind, null);
                continue;
            }
            if (names.items.len != 0) {
                l.* = saved;
                const o = try self.assignedPlace(l);
                for (names.items) |name| try self.places.put(self.a, name, o);
                continue;
            }
            return error.UnknownStatement;
        }
    }
};
test "named corners, relative positions, directed segments and chop" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var vars = Variables{};
    var layout = Layout{ .a = arena.allocator(), .vars = &vars };
    var l = Lexer{ .rest = "A: box; B: box at A+(1,1); arrow from A.e to B.s; line right 1 then down 1 chop .2" };
    try layout.parse(&l, 0);
    try std.testing.expectEqual(P{ .x = 0.75 }, layout.objects.items[2].path[0]);
    try std.testing.expectEqual(P{ .x = 1.375, .y = 0.75 }, layout.objects.items[2].path[1]);
    try std.testing.expectEqual(3, layout.objects.items[3].path.len);
}

test "clockwise arcs preserve logical anchors and move the arrowhead to the reversed path start" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var vars = Variables{};
    var layout = Layout{ .a = arena.allocator(), .vars = &vars };
    var l = Lexer{ .rest = "A: arc cw -> from 1,0 to 0,1 at 0,0" };
    try layout.parse(&l, 0);
    const arc = layout.objects.items[0];
    try std.testing.expectEqual(1, arc.heads);
    try std.testing.expectEqual(P{ .x = 1 }, arc.anchor("start"));
    try std.testing.expectEqual(P{ .y = 1 }, arc.anchor("end"));
    try std.testing.expectEqual(arc.anchor("end"), layout.pos);
    try std.testing.expectEqual(P{ .x = -1, .y = -1 }, layout.bounds.lo);
    try std.testing.expectEqual(P{ .x = 1, .y = 1 }, layout.bounds.hi);
}

test "arcs double undersized radii until the chord fits strictly" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var vars = Variables{};
    var layout = Layout{ .a = arena.allocator(), .vars = &vars };
    var l = Lexer{ .rest = "arc from 0,0 to 2,0 rad 0.25" };
    try layout.parse(&l, 0);
    const arc = layout.objects.items[0];
    try std.testing.expectEqual(2, arc.arc_radius);
    try std.testing.expectApproxEqAbs(@sqrt(@as(f64, 3)) - 2, layout.bounds.lo.y, 1e-12);
}

test "pic addresses numbered objects, corners, mixed coordinates and interpolated places" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var vars = Variables{};
    var layout = Layout{ .a = arena.allocator(), .vars = &vars };
    var l = Lexer{ .rest = "A: box; B: box at 2,1; line from top of 2nd last box to 2nd box.b; line from (A.e,B.n) to .5<first box,last box>" };
    try layout.parse(&l, 0);
    const path = layout.objects.items[2].path;
    try std.testing.expectEqual(P{ .x = 0.375, .y = 0.25 }, path[0]);
    try std.testing.expectEqual(P{ .x = 2, .y = 0.75 }, path[1]);
    const mixed = layout.objects.items[3].path;
    try std.testing.expectEqual(P{ .x = 0.75, .y = 1.25 }, mixed[0]);
    try std.testing.expectEqual(P{ .x = 1.1875, .y = 0.5 }, mixed[1]);
}

test "pic assignments as operands consume complete right-hand expressions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var vars = Variables{};
    var layout = Layout{ .a = arena.allocator(), .vars = &vars };
    var l = Lexer{ .rest = "a=2*x=3+4; b=3^y=2+1; c=1+z=3<4; d=0&&q=5" };
    try layout.parse(&l, 0);
    for ([_]Str{ "a", "x", "b", "y", "c", "z", "d", "q" }, [_]f64{ 14, 7, 27, 3, 2, 1, 0, 5 }) |name, want| {
        try std.testing.expectEqual(want, vars.get(name));
    }
}

test "forward block ordinals include nested blocks in opening order" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var vars = Variables{};
    var layout = Layout{ .a = arena.allocator(), .vars = &vars };
    var l = Lexer{ .rest = "[[box wid 2]; circle] at 3,4; [box] at 8,9" };
    try layout.parse(&l, 0);
    for ([_]Str{ "first []", "2nd []", "3rd []", "last []", "2nd last []" }, [_]f64{ 3, 2.75, 8, 8, 3 }) |name, x| {
        var ref = Lexer{ .rest = name };
        try std.testing.expectEqual(x, (try layout.place(&ref)).center.x);
    }
}

test "blocks containing only a place retain device-specific bounds" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_]bool{ false, true }) |tex| {
        var vars = Variables{};
        var layout = Layout{ .a = arena.allocator(), .vars = &vars, .tex = tex };
        var l = Lexer{ .rest = "A: [P: (2,3)]" };
        try layout.parse(&l, 0);
        const group = layout.places.get("A").?;
        const extent: f64 = if (tex) -60000 else 0;
        try std.testing.expectEqual(P{ .x = extent, .y = extent }, group.size);
        try std.testing.expectEqual(P{ .x = extent }, layout.pos);
        const point = group.block.?.names.get("P").?;
        try std.testing.expectEqual(if (tex) P{ .x = -29998, .y = 3 } else P{ .x = 30002, .y = 30003 }, point.center);
    }
}

test "block-local names and variables survive placement without replacing outer names" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var vars = Variables{};
    var layout = Layout{ .a = arena.allocator(), .vars = &vars };
    var l = Lexer{ .rest = "A: box; Z: [ foo=1; A: circle; B: box ht foo ] with .A.e at A.e; line from A.w to Z.A.e; line from last [].A.n to first [].B.s; box ht Z.foo" };
    try layout.parse(&l, 0);
    try std.testing.expectEqual(P{}, layout.objects.items[4].path[0]);
    try std.testing.expectEqual(P{ .x = 0.75 }, layout.objects.items[4].path[1]);
    try std.testing.expectEqual(P{ .x = 0.5, .y = 0.25 }, layout.objects.items[5].path[0]);
    try std.testing.expectEqual(P{ .x = 1.125, .y = -0.5 }, layout.objects.items[5].path[1]);
    try std.testing.expectEqual(1, layout.objects.items[6].size.y);
    try std.testing.expect(!vars.map.contains("foo"));
}

test "numeric sprintf accepts multiple expressions and literal percent signs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var vars = Variables{};
    var layout = Layout{ .a = arena.allocator(), .vars = &vars };
    var l = Lexer{ .rest = "A: box sprintf(\"load=%.1f%%\", 12.5); sprintf(\"%g x %g\", A.wid, A.ht) at A.n" };
    try layout.parse(&l, 0);
    try std.testing.expectEqualStrings("load=12.5%", layout.objects.items[0].labels[0].value);
    try std.testing.expectEqualStrings("0.75 x 0.5", layout.objects.items[1].labels[0].value);
}

test "conditional expressions, assignment and exponentiation follow pic precedence" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var vars = Variables{};
    var layout = Layout{ .a = arena.allocator(), .vars = &vars };
    var l = Lexer{ .rest =
        \\foo = bar = 2
        \\if !(foo < 2) && bar == 2 then {box} else {circle}
        \\if sprintf("%g",foo) != "1" then {circle}
        \\box sprintf("%g %g %g",2^3^2,-2^2,7.7%2.1)
    };
    try layout.parse(&l, 0);
    try std.testing.expectEqual(Kind.box, layout.objects.items[0].kind);
    try std.testing.expectEqual(Kind.circle, layout.objects.items[1].kind);
    try std.testing.expectEqualStrings("512 -4 1", layout.objects.items[2].labels[0].value);
}

test "grap and pic accept rand without arguments and use their own normalization" {
    var vars = Variables{};
    var layout = Layout{ .a = std.testing.allocator, .vars = &vars, .io = std.testing.io };
    for ([_]bool{ false, true }) |grap| {
        layout.grap = grap;
        var l = Lexer{ .rest = "rand()" };
        const x = try layout.value(&l, 1);
        try std.testing.expect(l.rest.len == 0 and x >= 0 and x <= @as(f64, if (grap) 1 else 65539));
    }
}

test "pic uses scalar dimensions for interpolation and chains place offsets from the left" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var vars = Variables{};
    var layout = Layout{ .a = arena.allocator(), .vars = &vars };
    var l = Lexer{ .rest =
        \\A: box wid 2 ht 1 at 4,5
        \\B: box at 2,1
        \\line from A-B-(1,1) to (A.wid/4)<A,B>
        \\line from A.wid,A.ht to (A.x/8) between A and B
    };
    try layout.parse(&l, 0);
    const chained = layout.objects.items[2].path;
    try std.testing.expectEqual(P{ .x = 1, .y = 3 }, chained[0]);
    try std.testing.expectEqual(P{ .x = 3, .y = 3 }, chained[1]);
    const dimensions = layout.objects.items[3].path;
    try std.testing.expectEqual(P{ .x = 2, .y = 1 }, dimensions[0]);
    try std.testing.expectEqual(chained[1], dimensions[1]);
}
