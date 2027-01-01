//! Buffer plot instructions until grap can emit the axis transforms and ticks.
const std = @import("std");
const Io = std.Io;
const Writer = Io.Writer;
const Str = []const u8;
const Alloc = std.mem.Allocator;
const pic = @import("pic/layout.zig");
const Lexer = pic.Lexer;
const eq = pic.eq;
const Format = @import("floatfmt.zig").Format;
const G = struct {
    v: f64,
    pub fn format(self: G, w: *Writer) !void {
        var buf: [600]u8 = undefined;
        if (std.math.signbit(self.v)) try w.writeByte('-');
        if (std.math.isNan(self.v)) return w.writeAll("nan");
        if (std.math.isInf(self.v)) return w.writeAll("inf");
        try w.writeAll((Format{ .printf = true }).render(&buf, @abs(self.v)) catch return error.WriteFailed);
    }
};
fn g(v: f64) G {
    return .{ .v = v };
}
fn f(n: usize) f64 {
    return @floatFromInt(n);
}
fn trim(s: Str) Str {
    return std.mem.trim(u8, s, " \t\r");
}
fn number(s: Str) bool {
    return s.len != 0 and (std.ascii.isDigit(s[0]) or s[0] == '.' or s[0] == '-' or s[0] == '+');
}
fn string(s: Str) bool {
    return s.len >= 2 and s[0] == '"' and s[s.len - 1] == '"';
}
fn side(s: Str) u8 {
    if (eq(s, "bot") or eq(s, "bottom")) return 1;
    if (eq(s, "top")) return 2;
    if (eq(s, "left")) return 4;
    if (eq(s, "right")) return 8;
    return 0;
}
fn keyword(s: Str) Str {
    for ([_]struct { Str, Str }{
        .{ "tick", "ticks" }, .{ "gridline", "grid" }, .{ "gridlines", "grid" }, .{ "grids", "grid" }, .{ "coords", "coord" }, .{ "labels", "label" },
    }) |pair| if (eq(s, pair[0])) return pair[1];
    return s;
}
fn style(s: Str) ?Str {
    if (eq(s, "solid")) return "";
    if (eq(s, "dashed") or eq(s, "dash")) return "dashed";
    if (eq(s, "dotted") or eq(s, "dot")) return "dotted";
    if (eq(s, "invis")) return "invis";
    return null;
}
const Axis = struct {
    low: f64 = 1e30,
    high: f64 = -1e30,
    explicit: bool = false,
    log: bool = false,
    min: f64 = 0,
    max: f64 = 0,
    q: f64 = 0,
    tmin: f64 = 0,
    tmax: f64 = 0,
    decades: bool = false,
    fn add(a: *Axis, v: f64) void {
        if (!a.explicit) a.extend(v);
    }
    fn extend(a: *Axis, v: f64) void {
        a.low = @min(a.low, v);
        a.high = @max(a.high, v);
    }
    fn convert(a: Axis, v: f64) !f64 {
        if (!a.log) return v;
        if (v <= 0) return error.InvalidLogarithm;
        return @log10(v);
    }
    fn calculate(a: *Axis, margin: f64, lograt: f64) !void {
        // An unused axis retains the reversed range from lookup().
        // print.c takes log10 of its negative upper sentinel, so no
        // transform or ticks are generated for this dimension.
        if (a.log and a.high < a.low) {
            const missing = -std.math.nan(f64);
            a.low = missing;
            a.high = missing;
            a.tmin = missing;
            a.tmax = missing;
            a.q = 1;
            return;
        }
        a.min = try a.convert(a.low);
        a.max = try a.convert(a.high);
        const dx = (a.max - a.min) * margin;
        if (!a.explicit) {
            a.min -= dx;
            a.max += dx;
        }
        a.low = if (a.log) std.math.pow(f64, 10, a.min) else a.min;
        a.high = if (a.log) std.math.pow(f64, 10, a.max) else a.max;
        a.tmin = a.low;
        a.tmax = a.high;
        const diff = a.high - a.low;
        if (diff <= 0) return;
        if (!std.math.isFinite(diff)) return error.InvalidRange;
        var r: f64 = 1;
        var s: f64 = 1;
        if (a.log and a.high / a.low >= lograt) {
            a.decades = true;
            while (a.low * s < 1 and s < 1e300) s *= 10;
            const lo = a.low * s;
            const hi = a.high * s;
            while (r * 10 < lo) r *= 10;
            a.q = r / s;
            if (!a.explicit and hi / lo < 100) {
                var t: f64 = 1;
                while (t < hi) t *= 10;
                if (lo >= 5 * r) r *= 5 else if (lo >= 2 * r) r *= 2;
                if (hi * 5 <= t) t /= 5 else if (hi * 2 <= t) t /= 2;
                a.tmin = r / s;
                a.tmax = t / s;
            }
        } else {
            while (diff * s < 10 and s < 1e300) s *= 10;
            const d = diff * s;
            while (10 * r < d) r *= 10;
            if (r > d / 3) r /= 2 else if (r <= d / 6) r *= 2;
            a.q = r / s;
        }
    }
    fn macro(a: Axis, out: *Writer, p: Str, width: f64) !void {
        if (a.max <= a.min) return out.print("{f}", .{g(width / 2)});
        try out.print("(({s})-({f}))*{f}", .{ p, g(a.min), g(width / (a.max - a.min)) });
    }
};
const Tick = struct { v: f64, label: ?Str = null, shift: pic.P = .{} };
const Coordinate = struct {
    name: Str,
    x: Axis = .{},
    y: Axis = .{},
    series: ?Str = null,
    marker: ?Str = null,
    started: bool = false,
};
// grap/input.c collects graph input across pictures in a 200-byte
// buffer. At EOF fgets leaves that buffer intact for the error context.
const History = struct {
    const capacity = 200;
    data: [capacity]u8 = @splat(0),
    pos: usize = 0,

    fn add(h: *History, source: Str) void {
        var rest = source;
        while (rest.len > 0) {
            if (h.pos == h.data.len) h.pos = 0;
            const n = @min(rest.len, h.data.len - h.pos);
            @memcpy(h.data[h.pos..][0..n], rest[0..n]);
            h.pos += n;
            rest = rest[n..];
        }
    }

    fn context(h: *const History) void {
        const prefix = h.data[0..h.pos];
        const end = prefix.len - @as(usize, @intFromBool(std.mem.endsWith(u8, prefix, "\n")));
        const start = if (std.mem.findScalarLast(u8, prefix[0..end], '\n')) |i| i + 1 else 0;
        const line = prefix[start..];
        const split = std.mem.findLastAny(u8, line, " \t\n") orelse 0;
        var text: [200]u8 = undefined;
        var n: usize = 0;
        var mark: usize = 0;
        for (line, 0..) |ch, i| {
            if (i == split) mark = n;
            if (std.ascii.isPrint(ch)) {
                text[n] = ch;
                n += 1;
            }
        }
        std.debug.print(" context is\n\t{s} >>> {s} <<< {s}", .{ text[0..mark], text[mark..n], std.mem.sliceTo(&h.data, 0) });
    }
};

// The parser consumes a lookahead token before reporting an error. A
// newline advances the line number and puts the next physical line into
// the diagnostic. Resume the surrounding roff input after that line.
const Fault = struct {
    source: Str = "",
    offset: usize = 0,
    message: Str = "syntax error",
    printed: ?f64 = null,
    printed_text: ?Str = null,
    expanded_line: ?Str = null,
    loop_context: ?Str = null,
    newline_lookahead: bool = false,
    at_terminator: bool = false,
    quoted_lookahead: bool = false,
    body_without_lookahead: bool = false,
    from_file: bool = false,

    fn mark(fault: *Fault, rest: Str) void {
        if (@intFromPtr(rest.ptr) < @intFromPtr(fault.source.ptr)) return;
        const pos = @intFromPtr(rest.ptr) - @intFromPtr(fault.source.ptr);
        if (pos <= fault.source.len) fault.offset = pos;
    }
    fn report(fault: Fault, history_pos: usize, program: Str, file: Str, first: usize, original: Str, eof: ?*const History) struct { line: usize, rest: Str } {
        const prefix = fault.source[0..fault.offset];
        const line_count = std.mem.countScalar(u8, prefix, '\n');
        var input = original;
        for (0..line_count) |_| {
            if (std.mem.cutScalar(u8, input, '\n')) |pair| input = pair[1] else break;
        }
        const line = std.mem.sliceTo(input, '\n');
        var stop = if (std.mem.findScalarLast(u8, prefix, '\n')) |i| prefix.len - i - 1 else prefix.len;
        stop = @min(line.len, stop);
        var rest = input[@min(line.len + 1, input.len)..];
        const next = stop == line.len and !fault.quoted_lookahead and !fault.body_without_lookahead;
        const at = first + line_count + @as(usize, @intFromBool(next));
        const at_eof = next and rest.len == 0 and eof != null;
        const tail = if (fault.loop_context != null) "" else if (next) std.mem.sliceTo(rest, '\n') else line[stop..];
        if (next) rest = rest[@min(tail.len + 1, rest.len)..];
        // eprint scans backward only to the beginning of the current
        // 200-byte buffer, even when a long tick list spans several wraps.
        const position = history_pos + fault.offset;
        const available = if (next and !fault.newline_lookahead)
            position % History.capacity
        else
            (position -| 1) % History.capacity + 1;
        const text = fault.loop_context orelse fault.expanded_line orelse line[stop -| available..stop];
        var split = text.len;
        if ((!next or fault.newline_lookahead) and !fault.body_without_lookahead) while (split > 0) {
            split -= 1;
            if (text[split] == ' ' or text[split] == '\t') break;
        };
        std.debug.print("{s}: {s} near {s}:{d}\n", .{ program, fault.message, file, at });
        if (at_eof and fault.at_terminator) {
            std.debug.print(" context is\n\t{s} >>> {s} <<< \n{s}", .{ text[0..split], text[split..], std.mem.sliceTo(&eof.?.data, 0) });
        } else if (at_eof) eof.?.context() else std.debug.print(" context is\n\t{s} >>> {s} <<< {s}{s}\n", .{ text[0..split], text[split..], if (next and fault.newline_lookahead) "\n" else "", tail });
        if (fault.printed_text) |value| std.debug.print("\t{s}\n", .{value});
        if (fault.printed) |value| std.debug.print("\t{f}\n", .{g(value)});
        return .{ .line = at, .rest = rest };
    }
};
const Debug = @import("grapdebug.zig");
// grap's lexer captures the whole physical line after "graph ".
// The placement is pic source, including semicolons, comments and spaces.
fn graphLine(input: Lexer) ?struct { raw: Str, rest: Str } {
    var l = input;
    if (!l.accept("graph") or l.rest.len == 0 or (l.rest[0] != ' ' and l.rest[0] != '\t')) return null;
    const raw = std.mem.sliceTo(l.rest, '\n');
    return .{ .raw = raw, .rest = l.rest[raw.len..] };
}
const Graph = struct {
    context: *Context,
    for_depth: usize = 0,
    debug: ?*Debug = null,
    fault: *Fault,
    alloc: Alloc,
    expr: pic.Layout,
    body: *Writer,
    width: f64 = -1,
    height: f64 = -1,
    previous_quantum: *pic.P,
    margin: f64 = 0.07,
    code: bool = false,
    auto: u8 = 5,
    inside: u8 = 0,
    index: usize = 0,
    spot: Str = "\\(bu",
    label_width: *f64,
    frame: [4]?Str = @splat(null),
    name: Str = "Graph",
    placement: Str = "",
    // Initially curr_coord points at the literal gg. After reset it
    // follows the generated default name until an explicit coord switch.
    current: ?Str,
    default: *Str,
    declarations: usize = 0,
    coords: std.ArrayList(*Coordinate) = .empty,
    fn named(graph: *Graph, name: Str) !*Coordinate {
        for (graph.coords.items) |c| if (eq(c.name, name)) return c;
        const c = try graph.alloc.create(Coordinate);
        c.* = .{ .name = name };
        try graph.coords.append(graph.alloc, c);
        return c;
    }
    fn lookupCoord(graph: *Graph, name: Str) !*Coordinate {
        if (graph.debug) |d| {
            var found = false;
            for (graph.coords.items) |coord| if (eq(coord.name, name)) {
                found = true;
                break;
            };
            try d.lookup(name, true, found);
        }
        return graph.named(name);
    }
    fn optionalName(graph: *Graph, l: *Lexer) !*Coordinate {
        if (graph.debug) |d| try d.advance(l.*, true);
        return graph.lookupCoord(if (l.peek().len > 0 and std.ascii.isUpper(l.peek()[0])) l.take() else graph.current orelse graph.default.*);
    }
    fn tracePoint(graph: *Graph, l: Lexer, paren: bool, c: *Coordinate, x: f64, y: f64) !void {
        if (graph.debug) |d| {
            try d.advance(l, !paren);
            try d.out.print("makepoint: {s}, {f},{f}\n", .{ c.name, g(x), g(y) });
        }
    }

    fn val(graph: *Graph, l: *Lexer) !f64 {
        return graph.expr.value(l, 1);
    }
    fn point(graph: *Graph, c: *Coordinate, x: f64, y: f64) !Str {
        if ((c.x.log and x <= 0) or (c.y.log and y <= 0)) {
            const is_x = c.x.log and x <= 0;
            graph.fault.message = try std.fmt.allocPrint(graph.alloc, "can't take log of {c} coord {f}", .{ if (is_x) @as(u8, 'x') else 'y', g(if (is_x) x else y) });
            return error.InvalidLogarithm;
        }
        c.x.add(x);
        c.y.add(y);
        return std.fmt.allocPrint(graph.alloc, "xy_{s}({f},{f})", .{ c.name, g(try c.x.convert(x)), g(try c.y.convert(y)) });
    }
    // Distinguish (x,y) from a parenthesized x expression followed by
    // a comma. Ignore commas belonging to nested function calls.
    fn pairParen(l: *Lexer) bool {
        var look = l.*;
        if (!look.accept("(")) return false;
        var nesting: usize = 1;
        while (look.peek().len > 0) {
            const token = look.take();
            if (eq(token, "(")) nesting += 1 else if (eq(token, ")")) {
                nesting -= 1;
                if (nesting == 0) return false;
            } else if (nesting == 1 and eq(token, ",")) return l.accept("(");
        }
        return false;
    }
    fn pair(graph: *Graph, l: *Lexer) !Str {
        const c = try graph.optionalName(l);
        const paren = pairParen(l);
        const x = try graph.val(l);
        if (!l.accept(",")) return error.InvalidPoint;
        const y = try graph.val(l);
        if (paren) try l.expect(")");
        try graph.tracePoint(l.*, paren, c, x, y);
        return graph.point(c, x, y);
    }
    fn next(graph: *Graph, c: *Coordinate, xy: Str, desc: Str) !void {
        if (!c.started) {
            try graph.body.print("L{s}: {s}\n", .{ c.name, xy });
            c.started = true;
        } else try graph.body.print("line {s} from L{s} to {s}; L{s}: Here\n", .{ desc, c.name, xy, c.name });
        if (c.marker) |mark| try graph.body.print("\"{s}\" at {s}\n", .{ mark, xy });
    }
    fn column(values: *Lexer) !f64 {
        const negative = values.accept("-");
        if (!negative) _ = values.accept("+");
        // grapl.lx accepts a trailing i and starts a new number at
        // a second decimal point. Neither belongs to the first value.
        const token = values.peek();
        if (token.len == 0 or (!std.ascii.isDigit(token[0]) and token[0] != '.')) return error.InvalidRow;
        var end: usize = 0;
        while (end < token.len and std.ascii.isDigit(token[end])) end += 1;
        if (end < token.len and token[end] == '.') {
            end += 1;
            while (end < token.len and std.ascii.isDigit(token[end])) end += 1;
        }
        if (end < token.len and (token[end] == 'e' or token[end] == 'E')) {
            var exponent = end + 1;
            if (exponent < token.len and (token[exponent] == '+' or token[exponent] == '-')) exponent += 1;
            const first = exponent;
            while (exponent < token.len and std.ascii.isDigit(token[exponent])) exponent += 1;
            if (exponent > first) end = exponent;
        }
        const v = std.fmt.parseFloat(f64, token[0..end]) catch return error.InvalidRow;
        const before = values.rest;
        _ = values.take();
        const start = before.len - values.rest.len - token.len;
        values.rest = before[start + end ..];
        if (std.mem.startsWith(u8, values.rest, "i")) values.rest = values.rest[1..];
        return if (negative) -v else v;
    }
    fn row(graph: *Graph, values: *Lexer) !void {
        // savenum warns when the 200th column is stored. Do not start
        // the series or increment auto_x until the row has been parsed.
        var columns: [200]f64 = undefined;
        var n: usize = 0;
        while (true) {
            columns[n] = try column(values);
            n += 1;
            if (n == columns.len) {
                graph.fault.message = "too many numbers";
                graph.fault.mark(values.rest);
                graph.fault.newline_lookahead = true;
                return error.TooManyNumbers;
            }
            if (values.peek().len == 0) break;
            _ = values.accept(",");
        }
        const c = try graph.lookupCoord(graph.current orelse graph.default.*);
        if (n == 1) {
            graph.index += 1;
            columns[1] = columns[0];
            columns[0] = f(graph.index);
            n = 2;
        }
        if (c.marker) |mark| graph.spot = mark;
        const x = columns[0];
        for (columns[1..n]) |y| {
            if (!std.math.isFinite(x) or !std.math.isFinite(y)) return error.InvalidNumber;
            const xy = try graph.point(c, x, y);
            if (c.series) |desc| {
                try graph.next(c, xy, desc);
            } else {
                // numlist routes standalone markers through slprint.
                // Markers on connected paths come directly from next.
                try graph.body.writeAll("box invis wid 0 ht 1*textht \"");
                try graph.writeSized(graph.body, graph.spot, 0, 0);
                try graph.body.print("\" at {s}\n", .{xy});
            }
        }
    }
    fn tick(c: *Coordinate, out: *Writer, sides: u8, inward: u8, grid: bool, desc: Str, t: Tick, inside: bool, labels: u8) !void {
        // sidelog() treats a list without a side as x for validation,
        // even though maketick() will not draw any lines for that list.
        const use_log = ((sides & 3 != 0 or sides == 0) and c.x.log) or (sides & 12 != 0 and c.y.log);
        const v = if (use_log) try (if (c.x.log) c.x else c.y).convert(t.v) else t.v;
        var buf: [1000]u8 = undefined;
        const label = if (t.label) |str| str else try std.fmt.bufPrint(&buf, "{s}{f}", .{ if (t.v < 0) "\\" else "", g(t.v) });
        for ([_]u8{ 1, 2, 4, 8 }, 0..) |bit, i| {
            if (sides & bit == 0) continue;
            const horizontal = i < 2;
            const reverse = grid or inward & bit != 0;
            const dirs = [_]Str{ "down", "up", "left", "right" };
            const dir = dirs[if (reverse) i ^ 1 else i];
            const len: Str = if (!grid) "ticklen" else if (sides & 3 != 0) "frameht" else "framewid";
            try out.print("\tline {s} {s} {s} from ", .{ desc, dir, len });
            if (horizontal) try out.print("(x_{s}({f}),{s})\n", .{ c.name, g(v), if (i == 0) "0" else "frameht" }) else try out.print("({s},y_{s}({f}))\n", .{ if (i == 2) "0" else "framewid", c.name, g(v) });
            if (labels & bit == 0 or (t.label == null and grid)) continue;
            const end: Str = if (inside) "start" else "end";
            const width = f(label.len) / 7.5 + @as(f64, if (inside) 0 else 0.1);
            switch (i) {
                0, 1 => try out.print("\tbox invis \"{s}\" ht {s} wid 0 with .{s} at last line.{s}", .{ label, if (i == 0) ".25" else ".2", if (i == 0) "n" else "s", end }),
                2 => try out.print("\t\"{s} \" wid {d:.2} rjust at last line.{s}", .{ label, width, end }),
                else => try out.print("\t\" {s}\" wid {d:.2} ljust at last line.{s}", .{ label, width, end }),
            }
            if (t.shift.x != 0 or t.shift.y != 0) try out.print(" + ({f},{f})", .{ g(t.shift.x), g(t.shift.y) });
            try out.writeByte('\n');
        }
    }
    fn automatic(graph: *Graph, c: *Coordinate, out: *Writer, a: Axis, mask: u8) !void {
        const sides = graph.auto & mask;
        if (sides == 0 or !(a.high >= a.low)) return;
        try out.print("Ticks_{s}:\n\tticklen = {f}\n", .{ c.name, g(0.1) });
        if (a.high == a.low or a.q <= 0) return tick(c, out, sides, graph.inside, false, "", .{ .v = a.low }, false, sides);
        if (a.decades) {
            var x = a.q;
            while (x < a.high) : (x *= 10) for ([_]f64{ 1, 2, 5 }) |factor| {
                if (factor > 1 and a.high / a.low > 100) continue;
                if (x * factor >= a.low and x * factor <= a.high) try tick(c, out, sides, graph.inside, false, "", .{ .v = x * factor }, false, sides);
            };
        } else {
            var x = @ceil((a.tmin - a.q / 100) / a.q) * a.q;
            const end = @floor((a.tmax + a.q / 100) / a.q) * a.q + a.q / 2;
            while (x <= end) : (x += a.q) {
                try tick(c, out, sides, graph.inside, false, "", .{ .v = x }, false, sides);
                if (x + a.q == x) break;
            }
        }
    }
    fn render(graph: *Graph, out: *Writer, text: Str) !void {
        if (!graph.code) return;
        const vars = graph.expr.vars.map;
        try out.print("{s}: [\n", .{graph.name});
        if (graph.debug) |d| {
            try d.lookup("margin", false, vars.contains("margin"));
            if (graph.height < 0) try d.lookup("frameht", false, true);
            if (graph.width < 0) try d.lookup("framewid", false, true);
        }
        if (graph.width < 0) graph.width = vars.get("framewid") orelse 3;
        if (graph.height < 0) graph.height = vars.get("frameht") orelse 2;
        const margin = vars.get("margin") orelse graph.margin;
        const lograt = vars.get("lograt") orelse 5;
        var automatic_coord: ?*Coordinate = null;
        var index = graph.coords.items.len;
        while (index > 0) {
            index -= 1;
            const c = graph.coords.items[index];
            const coord = c.name;
            if (graph.debug) |d| try d.symbol(coord, .coord);
            if (eq(coord, graph.default.*)) automatic_coord = c;
            try out.print("\t# {s} {f} .. {f}, {f} .. {f}\n", .{ coord, g(c.x.low), g(c.x.high), g(c.y.low), g(c.y.high) });
            if (graph.debug) |d| {
                if (graph.auto != 0 and eq(coord, graph.default.*)) try d.lookup("lograt", false, vars.contains("lograt"));
            }
            // A later declaration can enable log scaling on an axis
            // that already contains data. print.c checks it at output.
            for ([_]Axis{ c.x, c.y }, "xy") |axis, letter| {
                if (axis.log and axis.low <= 0) {
                    graph.fault.message = try std.fmt.allocPrint(graph.alloc, "can't take log of {c} coord {f}", .{ letter, g(axis.low) });
                    graph.fault.newline_lookahead = true;
                    return error.InvalidLogarithm;
                }
            }
            try c.x.calculate(margin, lograt);
            try c.y.calculate(margin, lograt);
            try out.print("define xy_{s} @ \t", .{coord});
            try c.x.macro(out, "$1", graph.width);
            try out.writeAll(", ");
            try c.y.macro(out, "$2", graph.height);
            try out.print(" @\ndefine x_{s} @ \t", .{coord});
            try c.x.macro(out, "$1", graph.width);
            try out.print(" @\ndefine y_{s} @ \t", .{coord});
            try c.y.macro(out, "$1", graph.height);
            try out.writeAll(" @\n");
        }
        if (graph.debug) |d| try d.printSymbols();
        try out.print("\tframeht = {f}\n\tframewid = {f}\nFrame:\tbox ht frameht wid framewid with .sw at 0,0 ", .{ g(graph.height), g(graph.width) });
        if (graph.frame[0] == null and graph.frame[1] == null and graph.frame[2] == null and graph.frame[3] == null) try out.writeByte('\n') else {
            try out.writeAll("invis\n");
            for ([_]Str{ "nw to Frame.ne", "sw to Frame.se", "sw to Frame.nw", "se to Frame.ne" }, graph.frame) |edge, desc| {
                try out.print("\tline from Frame.{s}", .{edge});
                if (desc) |style_str| try out.print(" {s}", .{style_str});
                try out.writeByte('\n');
            }
        }
        if (graph.auto != 0 and automatic_coord != null) {
            const c = automatic_coord.?;
            // The reference leaves the last step in its diagnostic line
            // when a later graph has only one point on an axis.
            if (c.x.high <= c.x.low) c.x.q = graph.previous_quantum.x;
            if (c.y.high <= c.y.low) c.y.q = graph.previous_quantum.y;
            graph.previous_quantum.* = .{ .x = c.x.q, .y = c.y.q };
            const x = c.x;
            const y = c.y;
            try out.print("Autoticks:\t# x {f}..{f}, y {f}..{f};   xt {f},{f}, yt {f},{f}, xq,xm = {f},0, yq,ym = {f},0\n", .{ g(x.low), g(x.high), g(y.low), g(y.high), g(x.tmin), g(x.tmax), g(y.tmin), g(y.tmax), g(x.q), g(y.q) });
            try graph.automatic(c, out, x, 3);
            try graph.automatic(c, out, y, 12);
        }
        try out.print("{s}\n] {s}\n", .{ text, graph.placement });
    }
    fn beginsValue(graph: *Graph, word: Str) bool {
        for ([_]Str{ "rand", "min", "max", "sin", "cos", "atan2", "int", "sqrt", "exp", "log" }) |function| if (eq(word, function)) return true;
        return number(word) or eq(word, "(") or graph.expr.vars.map.contains(word);
    }
    fn description(graph: *Graph, l: *Lexer) !Str {
        const s = style(l.peek()) orelse return "";
        _ = l.take();
        if (graph.beginsValue(l.peek())) {
            const spacing = try graph.val(l);
            if (spacing != 0) return std.fmt.allocPrint(graph.alloc, "{s} {f}", .{ s, g(spacing) });
        }
        return s;
    }
    const Text = struct { content: Str, count: usize, width: usize };
    const text_styles = [_]Str{ "rjust", "ljust", "above", "below" };
    const TextStyle = struct { op: u8 = 0, size: i32 = 0, just: u8 = 0 };

    // slprint inherits size and justification independently within a
    // string list. Markers, tick labels and print discard attributes.
    fn readString(graph: *Graph, l: *Lexer, attrs: *TextStyle) !?Str {
        var argc: usize = 0;
        const raw = if (l.accept("sprintf")) try graph.expr.sprintfCount(l, true, &argc) else if (string(l.peek())) unquote(l.take()) else return null;
        var current: u8 = 0;
        while (true) {
            if (l.accept("size")) {
                attrs.op = operator(l, ' ');
                attrs.size = try textSize(try graph.val(l));
                continue;
            }
            for (text_styles, 0..) |name, i| {
                if (l.accept(name)) {
                    current |= @as(u8, 1) << @intCast(i);
                    break;
                }
            } else break;
        }
        if (current != 0) attrs.just = current;
        if (argc > 4) {
            graph.fault.message = "too many expressions in sprintf";
            graph.fault.printed_text = raw;
            return error.TooManyExpressions;
        }
        return raw;
    }
    fn stringValue(graph: *Graph, l: *Lexer) !?Str {
        var attrs = TextStyle{};
        return graph.readString(l, &attrs);
    }
    fn writeSized(graph: *Graph, w: *Writer, raw: Str, size_op: u8, size: i32) !void {
        const base = if (graph.expr.vars.map.get("pointsize")) |v| try textSize(v) else null;
        if ((size_op == '+' or size_op == '-') and base == null) {
            try w.print("\\s{c}{d}{s}\\s{c}{d}", .{ size_op, size, raw, if (size_op == '+') @as(u8, '-') else '+', size });
        } else if (size_op == ' ' or (base != null and size_op != '*' and size_op != '/')) {
            const n = switch (size_op) {
                '+' => base.? + size,
                '-' => base.? - size,
                ' ' => size,
                else => base.?,
            };
            try w.print("\\s{d}{s}\\s0", .{ n, raw });
        } else try w.writeAll(raw);
    }
    fn textList(graph: *Graph, l: *Lexer) !Text {
        var out = Writer.Allocating.init(graph.alloc);
        var count: usize = 0;
        var width: usize = 0;
        var attrs = TextStyle{};
        while (try graph.readString(l, &attrs)) |raw| {
            count += 1;
            width = @max(width, raw.len);
            const w = &out.writer;
            try w.writeAll(" \"");
            try graph.writeSized(w, raw, attrs.op, attrs.size);
            try w.writeByte('"');
            for (text_styles, 0..) |name, i| if ((attrs.just >> @intCast(i)) & 1 != 0) try w.print(" {s}", .{name});
        }
        if (count == 0) return error.MissingLabel;
        return .{ .content = out.written(), .count = count, .width = width };
    }
    fn textSize(v: f64) !i32 {
        if (!std.math.isFinite(v) or @abs(v) > 1e9) return error.InvalidSize;
        return @intFromFloat(v);
    }
    fn operator(l: *Lexer, fallback: u8) u8 {
        const op = l.peek();
        return if (op.len == 1 and std.mem.findScalar(u8, "+-*/", op[0]) != null) l.take()[0] else fallback;
    }
    fn unquote(s: Str) Str {
        return s[1 .. s.len - 1];
    }
    fn axisLabel(graph: *Graph, l: *Lexer) !void {
        const bit = side(l.peek());
        if (bit != 0) _ = l.take();
        const text = try graph.textList(l);
        var shift = pic.P{};

        while (l.peek().len != 0) {
            if (l.accept("width") or l.accept("wid")) {
                graph.label_width.* = try graph.val(l) + 0.00001;
            } else try graph.adjust(l, &shift);
        }
        try graph.body.writeAll("\ttextht = 0.166667\n");
        const width = graph.label_width.*;
        graph.label_width.* = 0;
        if (bit >= 4 or width != 0) try graph.body.print("\ttextwid = {f}\n", .{g(if (width != 0) width else f(text.width) / 15)});
        try graph.body.print("Label:\tbox invis wid 0 ht {d}*textht{s}", .{ text.count, text.content });
        try graph.body.writeAll(switch (bit) {
            4 => " wid textwid with .e at Frame.w - (0.2,0)",
            8 => " wid textwid with .w at Frame.e + (0.2,0)",
            2 => " with .s at Frame.n + (0,2 * textht)",
            else => " with .n at Frame.s - (0,2 * textht)",
        });
        if (shift.x != 0 or shift.y != 0) try graph.body.print(" + ({f},{f})", .{ g(shift.x), g(shift.y) });
        try graph.body.writeByte('\n');
    }
    fn adjust(graph: *Graph, l: *Lexer, shift: *pic.P) !void {
        if (side(l.peek()) == 0 and !eq(l.peek(), "up") and !eq(l.peek(), "down")) return error.MissingLabel;
        const d = l.take();
        const amount = try graph.val(l);
        if (eq(d, "left")) shift.x -= amount else if (eq(d, "right")) shift.x += amount else if (eq(d, "up")) shift.y += amount else if (eq(d, "down")) shift.y -= amount;
    }
    fn ticks(graph: *Graph, l: *Lexer, grid: bool) !void {
        var sides: u8 = 0;
        var inward = false;
        var shift = pic.P{};
        var suppress: u8 = 0;
        var off: u8 = 0;
        var tick_length: f64 = 0.1;
        var line_style: Str = "";
        var has_list = false;
        var list: std.ArrayList(Tick) = .empty;
        while (l.peek().len != 0) {
            const word = l.peek();
            if (grid and (eq(word, "x") or eq(word, "y"))) {
                sides |= if (l.take()[0] == 'x') @as(u8, 1) else 4;
                continue;
            }
            if (eq(word, "up") or eq(word, "down")) {
                try graph.adjust(l, &shift);
                continue;
            }
            if (side(word) != 0) {
                var ahead = l.*;
                _ = ahead.take();
                if (graph.beginsValue(ahead.peek())) {
                    try graph.adjust(l, &shift);
                    continue;
                }
                const bit = side(l.take());
                if (!grid and l.accept("off")) off |= bit else sides |= bit;
                continue;
            }
            if (l.accept("width") or l.accept("wid")) {
                graph.label_width.* = try graph.val(l) + 0.00001;
                continue;
            }
            if (style(word) != null) {
                line_style = try graph.description(l);
                continue;
            }
            if (eq(word, "off") or (grid and eq(keyword(word), "ticks"))) {
                if (grid and !eq(word, "off")) _ = l.take();
                try l.expect("off");
                if (grid) suppress = sides else off = 15;
                continue;
            }
            if (eq(word, "in") or eq(word, "out")) {
                inward = eq(l.take(), "in");
                if (graph.beginsValue(l.peek())) tick_length = try graph.val(l);
                continue;
            }
            // A statement may interleave lists, iterators and changes of
            // side, direction or grid style. Emit each list at its position.
            const iterator = l.accept("from");
            if (!iterator and !l.accept("at")) return error.InvalidTicks;
            const c = try graph.optionalName(l);
            has_list = true;
            list.clearRetainingCapacity();
            if (iterator) {
                var x = try graph.val(l);
                try l.expect("to");
                _ = try graph.optionalName(l);
                const end = try graph.val(l);
                const has_by = l.accept("by") or l.accept("step");
                const op = if (has_by) operator(l, ' ') else '+';
                const step = if (has_by) try graph.val(l) else 1;
                const format = try graph.stringValue(l);
                if (graph.debug) |d| {
                    try d.advance(l.*, true);
                    try d.out.print("iterate from {f} to {f} by {f}, op = {c}, fmt={s}\n", .{ g(x), g(end), g(step), op, format orelse "" });
                }
                const descending = op == '-' or op == '/';
                const limit = if (op == '*') 1.001 * end else end + 0.001 * step;
                while (if (descending) x >= end else x <= limit) {
                    if (list.items.len >= 200) return error.TooManyTicks;
                    const label = if (format) |fmt| try graph.expr.formatted(fmt, x) else try std.fmt.allocPrint(graph.alloc, "{s}{f}", .{ if (x < 0) "\\" else "", g(x) });
                    try list.append(graph.alloc, .{ .v = x, .label = label, .shift = shift });
                    const next_x = switch (op) {
                        '*' => x * step,
                        '/' => x / step,
                        '-' => x - step,
                        else => x + step,
                    };
                    // Non-progressing iterators reach the same 200-tick
                    // limit as a long explicit list in savetick().
                    if (!std.math.isFinite(next_x)) break;
                    x = next_x;
                }
            } else {
                while (l.peek().len != 0) {
                    const v = try graph.val(l);
                    if (list.items.len >= 200) return error.TooManyTicks;
                    const tag = try graph.stringValue(l);
                    try list.append(graph.alloc, .{ .v = v, .shift = shift, .label = if (tag) |fmt| try graph.expr.formatted(fmt, v) else null });
                    if (!l.accept(",")) break;
                }
            }
            if (!iterator) {
                if (graph.debug) |d| try d.advance(l.*, true);
            }
            if (grid) {
                inward = true;
                try graph.body.print("Grid_{s}:\n", .{c.name});
            } else try graph.body.print("Ticks_{s}:\n\tticklen = {f}\n", .{ c.name, g(tick_length) });
            const explicit = for (list.items) |t| {
                if (t.label != null) break true;
            } else false;
            for (list.items) |t| {
                // halfrange in the pinned grap gates each tick list on
                // the opposite axis and ignores lists spanning several sides.
                if ((sides == 1 or sides == 2) and !c.y.explicit) c.x.extend(t.v);
                if ((sides == 4 or sides == 8) and !c.x.explicit) c.y.extend(t.v);
                const labels = if (explicit and t.label == null) 0 else sides & ~suppress;
                tick(c, graph.body, sides, if (inward) sides else 0, grid, line_style, t, inward, labels) catch |err| {
                    if (err == error.InvalidLogarithm) {
                        graph.fault.message = try std.fmt.allocPrint(graph.alloc, "can't take log of tick value {f}", .{g(t.v)});
                    }
                    return err;
                };
            }
            line_style = "";
        }
        graph.auto &= ~off;
        if (sides & 3 != 0) graph.auto &= ~@as(u8, 3);
        if (sides & 12 != 0) graph.auto &= ~@as(u8, 12);
        if (!has_list) {
            graph.auto |= sides;
            if (inward) graph.inside |= sides;
        }
    }
    pub fn forHeader(graph: *Graph, key: Str, from: f64, to: f64, op: u8, by: f64, body: Str) !void {
        if (graph.debug) |d| _ = try d.delimited(body, "loop body");
        try graph.body.print("# for {s} from {f} to {f} by {c} {f} \n", .{ key, g(from), g(to), op, g(by) });
        // grap/for.c reserves the first slot of its ten-entry stack.
        if (graph.for_depth >= 9) {
            graph.fault.mark(body[body.len..]);
            graph.fault.message = "for loop nested too deep";
            return error.TooManyLoops;
        }
        if (from > to * 1.001) {
            if (graph.debug) |d| try d.newline();
        }
    }
    pub fn branch(graph: *Graph, value: f64, yes: Str, no: ?Str, depth: usize) anyerror!void {
        if (graph.debug) |d| {
            const then_part = try d.delimited(yes, "then part");
            var else_part: Str = "";
            if (no) |other| {
                else_part = try d.delimited(other, "else part");
            } else {
                // The parser has already looked for an optional else.
                var ahead = Lexer{ .rest = d.rest };
                if (ahead.accept(";")) {
                    try d.through(ahead.rest.len);
                } else if (d.rest.len == 0) {
                    try graph.context.debugLookahead(d);
                }
            }
            try d.out.print("if {f} then <{s}> else <{s}>\n", .{ g(value), then_part, else_part });
        }
        graph.parseBody(if (value != 0) yes else no orelse return, depth, null) catch |err| {
            // With no else, yacc has already pulled the following token to
            // decide where the conditional ends.
            graph.fault.body_without_lookahead = no != null;
            return err;
        };
    }
    pub fn parseBody(graph: *Graph, body: Str, depth: usize, iteration: ?usize) anyerror!void {
        graph.runBody(body, depth, iteration) catch |err| {
            const fault = graph.fault;
            const first = @intFromPtr(body.ptr) -% @intFromPtr(fault.source.ptr);
            if (first < fault.source.len and fault.loop_context == null) {
                if (fault.expanded_line == null) {
                    const end = if (fault.offset > first and fault.offset <= first + body.len) fault.offset else first + body.len;
                    if (end < first + body.len) fault.newline_lookahead = true;
                    fault.expanded_line = try graph.context.trace.contextFrom(graph.alloc, fault.source, first, end);
                }
                fault.body_without_lookahead = iteration != null;
            }
            return err;
        };
    }
    fn runBody(graph: *Graph, body: Str, depth: usize, iteration: ?usize) anyerror!void {
        const saved_depth = graph.for_depth;
        if (iteration != null) graph.for_depth += 1;
        defer graph.for_depth = saved_depth;
        var inner = Lexer{ .rest = body };
        const raw = graph.context.raw;
        const deferred = @intFromPtr(body.ptr) -% @intFromPtr(raw.ptr) < raw.len;
        const d = graph.debug orelse {
            if (deferred) return graph.context.runParts(graph, body, depth, null);
            return graph.parse(&inner, depth);
        };
        const saved = d.rest;
        const previous = d.body_end;
        const base = d.base;
        const events = d.events;
        const part = d.bodies.get(@intFromPtr(body.ptr)).?;
        defer {
            d.rest = saved;
            d.body_end = previous;
            d.base = base;
            d.events = events;
        }
        if (iteration != null) {
            try d.push("string", "\nEndfor\n");
        } else {
            try d.push("char", "\n");
            try d.push("free", part.source);
        }
        try d.push("string", part.source);
        if ((iteration orelse 0) == 0) try d.newline();
        // Both the synthetic Endfor and a selected if arm supply a final
        // newline, which can be consumed as lookahead by the last token.
        inner.rest = part.expanded;
        d.rest = inner.rest;
        d.base = @intFromPtr(inner.rest.ptr) - part.offset;
        d.events = part.events;
        d.body_end = .{ .newline = @intFromPtr(inner.rest.ptr) + body.len, .loop = iteration != null, .last = part.last };
        if (deferred) {
            try graph.context.runParts(graph, inner.rest, depth, null);
        } else {
            try graph.parse(&inner, depth);
            try d.through(0);
        }
        if (iteration != null) {
            try d.chars("Endfor");
            try d.pop("string");
            try d.chars("\n");
        }
    }
    pub fn parse(graph: *Graph, l: *Lexer, depth: usize) anyerror!void {
        if (depth > 40) return error.TooDeep;
        while (l.peek().len != 0) {
            if (l.accept(";")) continue;
            if (depth == 0 and graphLine(l.*) != null) return;
            if (eq(l.peek(), ".") or eq(l.peek(), "pic")) {
                const raw = if (l.accept("pic")) std.mem.trimStart(u8, l.rest, " ") else std.mem.trimStart(u8, l.rest, " \t\r");
                const end = std.mem.findScalar(u8, raw, '\n') orelse raw.len;
                try graph.body.print("{s}\n", .{raw[0..end]});
                l.rest = raw[end..];
                graph.code = true;
                continue;
            }
            const control = l.rest;
            const handled = graph.expr.control(graph, l, l.peek(), depth, false) catch |err| {
                if (graph.fault.expanded_line != null) {
                    // Diagnostics show the pushed text, but recovery advances
                    // in the caller after the closing delimiter.
                    var after = std.mem.trimStart(u8, l.rest, " \t\r");
                    if (!graph.fault.body_without_lookahead and std.mem.startsWith(u8, after, ";")) {
                        after = after[1..];
                        graph.fault.body_without_lookahead = true;
                    }
                    graph.fault.mark(after);
                }
                // The active loop runs from a pushed string. Its diagnostic
                // stops at the body delimiter, before returning to the caller.
                if (err == error.TooManyLoops and graph.fault.loop_context == null) {
                    const command = control[0 .. control.len - l.rest.len];
                    const offset = if (std.mem.findScalarLast(u8, command, '\n')) |i| i + 1 else 0;
                    graph.fault.loop_context = command[offset..];
                }
                return err;
            };
            if (handled) continue;
            const start = l.rest;
            while (l.peek().len != 0 and !eq(l.peek(), ";")) _ = l.take();
            graph.fault.mark(std.mem.trimStart(u8, l.rest, " \t\r"));
            if (graph.debug) |d| {
                var copy = l.*;
                _ = copy.accept(";");
                const first = keyword((Lexer{ .rest = start }).peek());
                const op = if (string(first) or eq(first, "sprintf")) "plot" else first;
                // Coordinate lookups and point construction happen
                // between tokens, before the end of the statement.
                for ([_]Str{ "coord", "draw", "new", "next", "line", "arrow", "circle", "plot", "ticks", "grid" }) |name| {
                    if (eq(name, op)) {
                        d.statement_end = copy.rest.len;
                        break;
                    }
                } else try d.through(copy.rest.len);
            }
            try graph.statement(trim(start[0 .. start.len - l.rest.len]));
            if (graph.debug) |d| try d.endStatement();
        }
    }
    fn statement(graph: *Graph, s: Str) !void {
        var l = Lexer{ .rest = s };
        const op = keyword(l.take());
        if (op.len == 0) return;
        graph.parseStatement(s, &l, op) catch |err| {
            if (err == error.DivisionByZero or err == error.ModuloByZero) {
                graph.fault.message = if (err == error.DivisionByZero) "division by 0" else "mod division by 0";
                if (eq(op, "print") and l.rest.len == 0) graph.fault.printed = graph.expr.grap_fallback;
            }
            if (err == error.TooManyNumbers) return error.Syntax;
            if (err == error.TooManyExpressions and !eq(op, "print")) graph.fault.printed_text = null;
            if (err == error.TooManyTicks) graph.fault.message = "too many ticks (200)";
            const tick_statement = eq(op, "ticks") or eq(op, "grid");
            if (l.rest.len != 0 and (err != error.InvalidLogarithm or tick_statement)) {
                const unexpected = l.take();
                graph.fault.mark(l.rest);
                if (err == error.InvalidRow or err == error.InvalidPoint) {
                    // Quoted strings stop at the closing quote. Numbers
                    // and identifiers read one character beyond the token.
                    graph.fault.quoted_lookahead = string(unexpected);
                    graph.fault.newline_lookahead = unexpected.len != 0 and std.ascii.isAlphanumeric(unexpected[0]);
                } else {
                    graph.fault.newline_lookahead = err == error.InvalidStyle or err == error.InvalidCoordinate or err == error.InvalidTicks or err == error.MissingLabel;
                }
            } else if (err == error.AxisAsNumber) graph.fault.newline_lookahead = true;
            const at = graph.fault.offset;
            if (at < graph.fault.source.len and graph.fault.source[at] == ';') graph.fault.offset += 1;
            if (err == error.InvalidPoint or err == error.InvalidRow or err == error.TooManyExpressions) return error.Syntax;
            return err;
        };
    }
    fn parseStatement(graph: *Graph, s: Str, l: *Lexer, op: Str) !void {
        if (l.accept("=")) {
            const v = try graph.val(l);
            try graph.expr.vars.map.put(graph.alloc, op, v);
            return;
        }
        if (eq(op, "print")) {
            if (try graph.stringValue(l)) |text| {
                std.debug.print("\t{s}\n", .{text});
            } else {
                graph.expr.allow_nonfinite = true;
                defer graph.expr.allow_nonfinite = false;
                std.debug.print("\t{f}\n", .{g(try graph.val(l))});
            }
            return;
        }
        if (!eq(op, "coord") and !eq(op, "draw") and !eq(op, "new")) graph.code = true;
        if (number(op)) {
            l.rest = s;
            return graph.row(l);
        }
        if (eq(op, "frame")) {
            while (l.peek().len != 0) {
                if (l.accept("ht") or l.accept("height")) graph.height = try graph.val(l) else if (l.accept("wid") or l.accept("width")) graph.width = try graph.val(l) else {
                    const bit = side(l.peek());
                    if (bit != 0) _ = l.take();
                    if (style(l.peek()) == null) return error.InvalidStyle;
                    const line_style = try graph.description(l);
                    if (bit == 0) graph.frame = @splat(line_style) else graph.frame[
                        switch (bit) {
                            2 => @as(usize, 0),
                            1 => 1,
                            4 => 2,
                            else => 3,
                        }
                    ] = line_style;
                }
            }
        } else if (eq(op, "coord")) {
            var c = try graph.optionalName(l);
            if (l.peek().len == 0) {
                graph.current = c.name;
                return;
            }
            graph.declarations += 1;
            // coord.c applies the declaration only after its points
            // have been read using the preceding coordinate system.
            var x_range: ?Axis = null;
            var y_range: ?Axis = null;
            var log_x = false;
            var log_y = false;
            graph.index = 0;
            while (l.peek().len != 0) {
                const word = l.take();
                if (eq(word, "x") or eq(word, "y")) {
                    const axis = if (word[0] == 'x') &x_range else &y_range;
                    _ = l.accept("from");
                    const point_coord = try graph.optionalName(l);
                    const paren = pairParen(l);
                    const a = try graph.val(l);
                    if (!l.accept("to")) _ = l.accept(",");
                    const b = try graph.val(l);
                    if (paren) try l.expect(")");
                    try graph.tracePoint(l.*, paren, point_coord, a, b);
                    axis.* = .{ .low = @min(a, b), .high = @max(a, b), .explicit = true };
                    graph.margin = 0;
                } else if (eq(word, "log")) {
                    // Adjacent log x log y is one grammar production.
                    // A later, separate log item replaces the earlier one.
                    const which = l.take();
                    log_x = eq(which, "x") or eq(which, "log");
                    log_y = eq(which, "y") or eq(which, "log");
                    if (!log_x and !log_y) return error.InvalidCoordinate;
                    if (log_x != log_y and l.accept("log")) {
                        if (!l.accept(if (log_x) "y" else "x")) return error.InvalidCoordinate;
                        log_x = true;
                        log_y = true;
                    }
                } else if (!eq(word, ",")) return error.InvalidCoordinate;
            }
            if (graph.debug) |d| try d.endStatement();
            if (graph.declarations > 1 and eq(c.name, graph.default.*)) {
                graph.default.* = try std.fmt.allocPrint(graph.alloc, "gg{d}", .{graph.declarations});
                c = try graph.lookupCoord(graph.default.*);
            }
            if (x_range) |axis| c.x = axis;
            if (y_range) |axis| c.y = axis;
            c.x.log = log_x;
            c.y.log = log_y;
            for ([_]Axis{ c.x, c.y }, "xy", [_]bool{ x_range != null, y_range != null }) |axis, letter, assigned| {
                if (assigned and axis.log and axis.low <= 0) {
                    graph.fault.message = try std.fmt.allocPrint(graph.alloc, "can't have log of {c} coord {f},{f}", .{ letter, g(axis.low), g(axis.high) });
                    return error.InvalidLogarithm;
                }
            }
        } else if (eq(op, "draw") or eq(op, "new")) {
            const c = try graph.optionalName(l);
            if (eq(op, "new")) {
                graph.index = 0;
                c.started = false;
            }
            c.marker = try graph.stringValue(l);
            c.series = if (style(l.peek()) != null) try graph.description(l) else null;
            if (c.marker == null) c.marker = try graph.stringValue(l);
            if ((c.marker == null and c.series == null) or l.peek().len != 0) return error.InvalidRow;
        } else if (eq(op, "next")) {
            const c = try graph.optionalName(l);
            if (!l.accept("at")) return error.InvalidPoint;
            const xy = try graph.pair(l);
            const desc = if (style(l.peek()) != null) try graph.description(l) else c.series orelse "";
            if (l.peek().len != 0) return error.InvalidPoint;
            if (graph.debug) |d| try d.endStatement();
            try graph.next(c, xy, desc);
        } else if (eq(op, "label")) return graph.axisLabel(l) else if (eq(op, "ticks") or eq(op, "grid")) return graph.ticks(l, eq(op, "grid")) else if (eq(op, "line") or eq(op, "arrow")) {
            var line_style = try graph.description(l);
            _ = l.accept("from");
            const a = try graph.pair(l);
            try l.expect("to");
            const b = try graph.pair(l);
            if (style(l.peek()) != null) line_style = try graph.description(l);
            if (graph.debug) |d| try d.endStatement();
            try graph.body.print("{s} {s} from {s} to {s}\n", .{ op, line_style, a, b });
        } else if (eq(op, "circle")) {
            var radius: f64 = 0;
            if (l.accept("rad") or l.accept("radius")) radius = try graph.val(l);
            _ = l.accept("at");
            const xy = try graph.pair(l);
            if (l.accept("rad") or l.accept("radius")) radius = try graph.val(l);
            if (graph.debug) |d| try d.endStatement();
            if (radius > 0) try graph.body.print("circle rad {f} at {s}\n", .{ g(radius), xy }) else try graph.body.print("\"\\s-3\\(ob\\s0\" at {s}\n", .{xy});
        } else if (eq(op, "plot") or string(op) or eq(op, "sprintf")) {
            if (!eq(op, "plot")) l.rest = s;
            if (string(l.peek()) or eq(l.peek(), "sprintf")) {
                const text = try graph.textList(l);
                try l.expect("at");
                const xy = try graph.pair(l);
                try graph.body.print("box invis wid 0 ht {d}*textht{s} at {s}\n", .{ text.count, text.content, xy });
            } else {
                const v = try graph.val(l);
                const format = try graph.stringValue(l);
                try l.expect("at");
                const xy = try graph.pair(l);
                if (format) |fmt| {
                    return graph.body.print("\"{s}\" at {s}\n", .{ try graph.expr.formatted(fmt, v), xy });
                }
                try graph.body.print("\"{s}{f}\" at {s}\n", .{ if (v < 0) "\\" else "", g(v), xy });
            }
        } else return error.UnknownStatement;
    }
};
const Context = struct {
    debug: ?*Debug = null,
    program: Str = "grap",
    fault: Fault = .{},
    trace: @import("pic/trace.zig").Trace = .{},
    history: History = .{},
    initialized: bool = false,
    io: Io,
    alloc: Alloc,
    out: *Writer,
    lib: ?Str,
    vars: pic.Variables = .{},
    quantum: pic.P = .{},
    label_width: f64 = 0,
    default_coord: Str = "gg",
    defs: @import("pic/expand.zig").Definitions = .{ .grap = true },
    raw: Str = "",
    part_offset: usize = 0,
    input_depth: usize = 0,
    fn picture(c: *Context, source: Str, complete: bool) !void {
        const a = c.alloc;
        var body = Writer.Allocating.init(a);
        inline for (.{ .{ "frameht", 2.0 }, .{ "framewid", 3.0 }, .{ "ticklen", 0.1 }, .{ "slop", 1.001 } }) |default| {
            if (!c.vars.map.contains(default[0])) try c.vars.map.put(a, default[0], default[1]);
        }
        const template = Graph{ .context = c, .label_width = &c.label_width, .current = if (eq(c.default_coord, "gg")) "gg" else null, .default = &c.default_coord, .debug = c.debug, .fault = &c.fault, .previous_quantum = &c.quantum, .alloc = a, .body = if (c.debug != null and !c.debug.?.buffer_body) c.out else &body.writer, .expr = .{ .a = a, .vars = &c.vars, .io = c.io, .grap = true } };
        var graph = template;
        try c.runParts(&graph, source, 0, .{ .template = &template, .body = &body });
        if (c.debug) |d| try d.finish();
        if (complete) {
            graph.render(c.out, body.written()) catch |err| {
                c.fault.at_terminator = true;
                return err;
            };
            // print.c closes its initial stdout body stream on the first
            // rendered picture. Later pictures use a temporary file.
            if (c.debug) |d| if (graph.code) {
                d.buffer_body = true;
            };
        }
    }
    // An if without else reads one token ahead. That token can come
    // from a suspended caller, after one or more completed macro calls.
    fn debugLookahead(c: *Context, d: *Debug) !void {
        const p = if (c.defs.pause) |*pause| pause else return;
        while (p.calls.items.len != 0) {
            const call = p.calls.items[0];
            if (call.rest.len != 0) break;
            try d.resumeEvents(call.events);
            _ = p.calls.orderedRemove(0);
        }
        const tail = if (p.calls.items.len != 0) &p.calls.items[0].rest else &p.tail;
        var ahead = Lexer{ .rest = tail.* };
        if (ahead.accept(";")) {
            const consumed = tail.*[0 .. tail.len - ahead.rest.len];
            try d.scan(consumed);
            if (p.calls.items.len == 0) p.lookahead_lines = std.mem.countScalar(u8, consumed, '\n');
            const events = if (p.calls.items.len != 0) p.calls.items[0].events else p.pending;
            for (events) |*event| event.offset -|= consumed.len;
            tail.* = ahead.rest;
        }
    }
    const Picture = struct { template: *const Graph, body: *Writer.Allocating };
    fn runParts(c: *Context, graph: *Graph, source: Str, depth: usize, picture_state: ?Picture) anyerror!void {
        // A copied file can start a new graph, resetting the parser nesting
        // level. Bound the active input stack independently of that level.
        if (c.input_depth >= 40) return error.RecursionLimit;
        c.input_depth += 1;
        defer c.input_depth -= 1;
        const a = c.alloc;
        const saved_trace = c.trace;
        const saved_events = c.defs.events;
        const saved_pause = c.defs.pause;
        const parent_trace = c.defs.trace;
        const saved_fault = c.fault;
        const saved_source = c.defs.source;
        const saved_raw = c.raw;
        var failed = false;
        defer {
            c.defs.events = saved_events;
            c.defs.pause = saved_pause;
            c.defs.trace = parent_trace;
            c.raw = saved_raw;
            c.defs.source = saved_source;
            const in_file = if (saved_source) |src| src.resume_at != null else false;
            const replaying_body = @intFromPtr(source.ptr) -% @intFromPtr(saved_raw.ptr) < saved_raw.len;
            // Unwind a pushed body to its caller's physical line. Once an
            // included file owns the diagnostic, preserve that file's trace
            // through all enclosing bodies and files.
            if (failed and in_file and !replaying_body) c.fault.from_file = true;
            if (depth != 0 and !(failed and c.fault.from_file)) {
                c.trace = saved_trace;
                if (failed) {
                    c.fault.source = saved_fault.source;
                    c.fault.offset = saved_fault.offset;
                    c.fault.mark(saved_raw[saved_raw.len..]);
                } else c.fault = saved_fault;
            }
        }
        errdefer failed = true;
        var remaining = source;
        while (true) {
            if (depth == 0) c.part_offset = source.len - remaining.len;
            c.trace = .{};
            c.defs.trace = &c.trace;
            var events: @import("pic/expand.zig").Events = .empty;
            if (c.debug != null) c.defs.events = &events;
            const data = try c.defs.expand(c.io, a, remaining, 0);
            const pause = c.defs.pause;
            c.raw = if (pause) |p| data[p.offset..] else "";
            if (c.defs.source) |*src| {
                if (pause) |p| src.line += std.mem.countScalar(u8, remaining[0 .. remaining.len - p.tail.len], '\n');
            }
            if (c.debug) |d| {
                d.begin(data, events.items);
                // The copy header is replayed from the original input, not
                // the parser buffer. Its final character closes a pushed body.
                const consumed = if (pause) |p| remaining.len - p.tail.len else remaining.len;
                const header = if (pause) |p| if (p.stream) |stream| stream.header else "" else "";
                if (@intFromPtr(header.ptr) -% @intFromPtr(remaining.ptr) >= consumed)
                    d.mapBodyEnd(remaining, consumed);
                d.statement_end = null;
            }
            c.fault = .{ .source = data };
            var input = Lexer{ .rest = data };
            while (input.peek().len != 0) {
                if (input.accept(";")) continue;
                if (picture_state != null) if (graphLine(input)) |line| {
                    const body = picture_state.?.body;
                    input.rest = line.rest;
                    try c.trace.emit(c.out, data.len - input.rest.len);
                    if (c.debug) |d| try d.graphLine(line.rest);
                    if (graph.code) {
                        c.fault.mark(line.rest);
                        try graph.render(c.out, body.written());
                        body.clearRetainingCapacity();
                        const height = graph.height;
                        const width = graph.width;
                        graph.* = picture_state.?.template.*;
                        if (!eq(c.default_coord, "gg")) graph.current = null;
                        graph.height = height;
                        graph.width = width;
                        if (c.debug) |d| {
                            d.buffer_body = true;
                            graph.body = &body.writer;
                        }
                    }
                    const fields = std.mem.trimStart(u8, line.raw, " \t");
                    if (c.debug) |d| try d.out.print("into graph with <{s}>\n", .{line.raw});
                    if (fields.len == 0 or !std.ascii.isUpper(fields[0])) {
                        c.fault.mark(line.rest);
                        c.fault.newline_lookahead = true;
                        c.fault.message = if (fields.len == 0) "no name on graph statement" else try std.fmt.allocPrint(a, "graph name {s} must be capitalized", .{fields});
                        return error.Syntax;
                    }
                    const end = std.mem.findAny(u8, fields, " \t") orelse fields.len;
                    graph.name = fields[0..end];
                    graph.placement = fields[end..];
                    if (c.debug) |d| try d.out.print("graphname = <{s}>, graphpos = <{s}>\n", .{ graph.name, graph.placement });
                    continue;
                };
                try graph.parse(&input, if (picture_state != null) 0 else depth);
            }
            if (c.debug) |d| if (pause) |p| if (p.stream) |stream| {
                try d.through(0);
                try d.copyHeader(stream.header, stream.template);
            };
            try c.trace.emit(c.out, data.len);
            if (c.trace.failure) |failure| {
                if (c.debug) |d| if (c.defs.failed_copy) |failed_copy| {
                    try d.through(0);
                    try d.copyHeader(failed_copy.header, failed_copy.template);
                    try d.push("string", "\n.G2\n");
                };
                c.fault.offset = data.len;
                c.fault.message = try std.fmt.allocPrint(a, "can't open file {s}???: {s}\n", .{ failure.path, @import("metadata.zig").errorText(failure.err) });
                return error.CopyFailed;
            }
            if (c.debug) |d| try d.through(0);
            var p = c.defs.pause orelse break;
            if (p.stream) |stream| {
                const parent = c.defs.source.?;
                defer c.defs.source = parent;
                const child = stream.origin;
                c.defs.source = .{ .out = c.out, .file = child.file, .line = child.first, .resume_at = child.resume_at };
                if (c.debug) |d| if (stream.return_line != null) try d.push("file", child.file);
                for (stream.rows) |row| {
                    if (c.debug) |d| {
                        try d.thruRow(stream.template.?, row.args);
                        if (row.args.len == 0) {
                            try d.thruReturn(true);
                            continue;
                        }
                        c.defs.input_events = row.events;
                    }
                    c.defs.source.?.line = row.line;
                    c.runParts(graph, row.text, depth + 1, picture_state) catch |err| {
                        // do_thru has already read the entire input row when
                        // it pushes the template onto the scanner stack.
                        c.trace = .{};
                        try c.trace.record(a, 0, stream.row_source, row.offset, null);
                        c.fault.offset = 0;
                        c.fault.body_without_lookahead = false;
                        if (c.fault.expanded_line == null) {
                            const last = if (std.mem.findScalarLast(u8, row.text, '\n')) |i| i + 1 else 0;
                            c.fault.expanded_line = row.text[last..];
                        }
                        return err;
                    };
                    if (c.debug) |d| try d.thruReturn(false);
                }
                if (c.debug) |d| try d.thruArgs(stream.stop);
                if (child.input.len != 0) {
                    c.defs.source.?.line = child.first;
                    try c.runParts(graph, child.input, depth + 1, picture_state);
                }
                if (stream.return_line) |line| try c.out.print(".lf {d} {s}\n", .{ line, parent.file });
                if (c.debug) |d| try d.copyEnd(stream.return_line != null, stream.template != null, stream.stop, p.tail);
            }
            if (p.calls.items.len != 0) {
                const frame = try p.resumeCalls(a);
                if (frame.rest.len == 0) {
                    if (c.debug) |d| try d.resumeEvents(frame.events);
                } else {
                    c.defs.input_events = frame.events;
                    try c.runParts(graph, frame.rest, depth + 1, null);
                }
            }
            if (p.tail.len == 0) {
                if (c.debug) |d| try d.resumeEvents(p.pending);
                break;
            }
            c.defs.input_events = p.pending;
            if (c.defs.source) |*src| src.line += p.lookahead_lines;
            remaining = p.tail;
        }
    }
    fn process(c: *Context, data: Str, path_name: Str) !void {
        if (c.debug) |d| try d.push("file", path_name);
        var name = path_name;
        try c.out.print(".lf 1 {s}\n", .{name});
        var rest = data;
        var n: usize = 0;
        var drawing: ?Str = null;
        var first: usize = 0;
        while (rest.len != 0 or drawing != null) {
            const before = rest;
            const end = std.mem.findScalar(u8, rest, '\n') orelse rest.len;
            const line = rest[0..end];
            rest = rest[@min(end + 1, rest.len)..];
            n += 1;
            if (drawing) |source| {
                const eof = before.len == 0;
                if (!eof and (!std.mem.startsWith(u8, line, ".G2") or end == before.len)) continue;
                const history_pos = c.history.pos;
                c.history.add(source[0 .. source.len - rest.len]);
                // At EOF only statements terminated by a newline have been parsed.
                const size = if (!eof) source.len - before.len else if (std.mem.findScalarLast(u8, source, '\n')) |idx| idx + 1 else 0;
                if (c.debug) |d| d.terminator = line;
                c.picture(source[0..size], !eof) catch |err| switch (err) {
                    error.CopyFailed, error.TooManyLoops, error.TooManyTicks, error.InvalidLogarithm, error.DivisionByZero, error.ModuloByZero, error.UndefinedVariable, error.AxisAsNumber, error.UnknownStatement, error.Syntax, error.InvalidCoordinate, error.InvalidTicks, error.MissingLabel, error.InvalidStyle, error.UnknownFunction => {
                        try c.trace.emit(c.out, c.fault.offset);
                        try c.out.flush();
                        var report_file = name;
                        const start = if (c.fault.at_terminator) 0 else c.part_offset;
                        var report_first = first + std.mem.countScalar(u8, source[0..start], '\n');
                        var report_source = source[start..];
                        var resume_outer: ?usize = null;
                        const expanded_offset = c.fault.offset;
                        if (c.fault.at_terminator) {
                            c.fault.offset = size + line.len;
                            c.fault.source = source;
                        } else if (c.trace.locate(&c.fault.offset)) |change| {
                            const origin = change.origin;
                            if (change.replacement_end) |finish| if (c.fault.expanded_line == null) {
                                c.fault.expanded_line = try c.trace.context(c.alloc, c.fault.source, expanded_offset);
                                if (expanded_offset < finish) c.fault.newline_lookahead = true;
                            };
                            if (origin.resume_at) |pos| {
                                report_file = origin.file;
                                report_first = origin.first;
                                report_source = origin.input;
                                resume_outer = start + pos;
                            }
                            c.fault.source = report_source;
                        }
                        const resume_at = c.fault.report(history_pos, c.program, report_file, report_first, report_source, if ((eof or c.fault.at_terminator) and resume_outer == null) &c.history else null);
                        c.history = .{};
                        if (err == error.InvalidLogarithm or err == error.TooManyTicks or err == error.TooManyLoops or err == error.CopyFailed) return error.GraphFailed;
                        try c.out.print(".PE\n.lf {d}\n", .{resume_at.line});
                        n = resume_at.line - 1;
                        rest = if (resume_outer) |pos| source[@min(pos, source.len)..] else resume_at.rest;
                        drawing = null;
                        continue;
                    },
                    error.OutOfMemory, error.Canceled, error.WriteFailed => return err,
                    else => if (!eof) return err,
                };
                if (eof) {
                    try c.out.flush();
                    const physical_line = first + std.mem.countScalar(u8, source, '\n');
                    std.debug.print("{s}: end of file inside .G1/.G2 near {s}:{d}\n", .{ c.program, name, physical_line });
                    c.history.context();
                    return error.GraphFailed;
                }
                try c.out.print(".PE\n.lf {d}\n", .{n + 1});
                drawing = null;
            } else if (std.mem.startsWith(u8, line, ".G1")) {
                const definition = if (!c.initialized) blk: {
                    const pid = switch (@import("builtin").os.tag) {
                        .windows => std.os.windows.GetCurrentProcessId(),
                        .linux => std.os.linux.getpid(),
                        else => std.c.getpid(),
                    };
                    break :blk try std.fmt.allocPrint(c.alloc, "define pid /{d}/\n", .{pid});
                } else null;
                const copy = if (c.lib) |lib| try std.fmt.allocPrint(c.alloc, "copy \"{s}\"\n", .{lib}) else null;
                if (c.debug) |d| {
                    d.resetSymbols();
                    try d.lookup("ticklen", false, true);
                    if (definition) |def| try d.push("string", def);
                    if (copy) |request| try d.push("string", request);
                }
                try c.out.print(".PS{s}scale = 1\n.lf {d}\n", .{ before[3 .. before.len - rest.len], n + 1 });
                if (c.lib) |lib| {
                    const source = Io.Dir.cwd().readFileAlloc(c.io, lib, c.alloc, .unlimited) catch @embedFile("data/grap.defines");
                    c.history.add(copy.?);
                    c.history.add(source);
                    _ = try c.defs.expand(c.io, c.alloc, source, 0);
                    if (c.debug) |d| try d.string(copy.?);
                    try c.out.print(".lf 1 {s}\n", .{lib});
                    if (c.debug) |d| {
                        try d.push("file", lib);
                        try d.scan(source);
                    }
                    try c.out.print(".lf {d} {s}\n", .{ n, name });
                    if (c.debug) |d| try d.pop("file");
                    c.lib = null;
                }
                if (definition) |def| {
                    if (c.debug) |d| try d.string(def);
                    c.history.add(def);
                    _ = try c.defs.expand(c.io, c.alloc, def, 0);
                    c.initialized = true;
                } else if (c.debug) |d| try d.resumeGraph();
                c.defs.source = .{ .out = c.out, .file = name, .line = n + 1 };
                first = n + 1;
                drawing = rest;
            } else if (!try @import("pic/expand.zig").lineDirective(line, &n, &name, c.out)) try c.out.writeAll(before[0 .. before.len - rest.len]);
        }
    }
};
pub fn run(io: Io, gpa: Alloc, root: ?Str, program: Str, args: []const [:0]const u8, out: *Writer) !u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var c = Context{ .program = program, .io = io, .alloc = a, .out = out, .lib = try std.fs.path.join(a, &.{ root orelse ".", "lib", "grap.defines" }) };
    var debug = Debug{ .out = out, .alloc = a };
    var files = args;
    while (files.len != 0 and std.mem.startsWith(u8, files[0], "-")) : (files = files[1..]) {
        if (std.mem.startsWith(u8, files[0], "-d")) {
            c.debug = &debug;
            std.debug.print("version Dec 30, 1995\n", .{});
        }
        if (std.mem.startsWith(u8, files[0], "-l")) c.lib = null;
    }
    if (c.debug) |d| try d.initDefaults();
    if (files.len != 0) {
        for (files) |path| {
            const source = Io.Dir.cwd().readFileAlloc(io, path, a, .unlimited) catch |err| switch (err) {
                error.OutOfMemory, error.Canceled => return err,
                else => {
                    std.debug.print("grap: can't open {s}\n", .{path});
                    return 1;
                },
            };
            c.process(source, path) catch |err| return if (err == error.GraphFailed) 1 else err;
        }
    } else {
        var buf: [8192]u8 = undefined;
        var input = Io.File.stdin().readerStreaming(io, &buf);
        c.process(try input.interface.allocRemaining(a, .unlimited), "-") catch |err| return if (err == error.GraphFailed) 1 else err;
    }
    return 0;
}
test "grap numeric series and ticks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out = Writer.Allocating.init(a);
    var c = Context{ .io = std.testing.io, .alloc = a, .out = &out.writer, .lib = null };
    try c.process(".G1\n1 2\n2 4\n.G2\n", "-");
    try std.testing.expect(std.mem.find(u8, out.written(), "define xy_gg @ \t(($1)-(0.93))*2.63158, (($2)-(1.86))*0.877193 @") != null);
    try std.testing.expect(std.mem.endsWith(u8, out.written(), "box invis wid 0 ht 1*textht \"\\(bu\" at xy_gg(2,4)\n\n] \n.PE\n.lf 5\n"));
}

test "grap keeps series and coordinate names independent" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out = Writer.Allocating.init(a);
    var c = Context{ .io = std.testing.io, .alloc = a, .out = &out.writer, .lib = null };
    try c.picture(
        \\coord A x 1,100 y 0,20 log x
        \\coord B x from 0 to 100 y from 0 to 200
        \\draw A dashed
        \\draw B dotted
        \\next A at A 1,2
        \\next B at B 30,40
        \\next A at A 10,4
        \\next B at B 40,50
        \\line from A 100,1 to B 80,20
        \\ticks bottom at A 10,100
        \\coord B
        \\50 60
    , true);
    for ([_]Str{
        "define xy_B @ \t(($1)-(0))*0.03, (($2)-(0))*0.01 @",
        "define xy_A @ \t(($1)-(0))*1.5, (($2)-(0))*0.1 @",
        "LA: xy_A(0,2)\nLB: xy_B(30,40)",
        "line dashed from LA to xy_A(1,4); LA: Here",
        "line dotted from LB to xy_B(40,50); LB: Here",
        "line  from xy_A(2,1) to xy_B(80,20)",
        "Ticks_A:\n\tticklen = 0.1\n\tline  down ticklen from (x_A(1),0)",
        "line dotted from LB to xy_B(50,60); LB: Here",
    }) |needle| try std.testing.expect(std.mem.find(u8, out.written(), needle) != null);
}

test "grap formats descending tick iterators and omits unlabelled mixed-list ticks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out = Writer.Allocating.init(a);
    var c = Context{ .io = std.testing.io, .alloc = a, .out = &out.writer, .lib = null };
    try c.picture(
        \\coord x 0,100 y 0,100
        \\ticks bottom from 10 to 2 by - 2 "%.1f"
        \\ticks right from 64 to 1 by / 2 "r=%g"
        \\ticks left at 5 "first", 10, 15 "X=%.2f"
        \\grid x ticks off dashed from 0 to 20 by 5
    , true);
    const result = out.written();
    try std.testing.expectEqual(5, std.mem.count(u8, result, "box invis"));
    try std.testing.expectEqual(7, std.mem.count(u8, result, "r="));
    try std.testing.expectEqual(5, std.mem.count(u8, result, "line dashed up frameht"));
    try std.testing.expect(std.mem.find(u8, result, "\"X=15.00 \"") != null);
    try std.testing.expect(std.mem.find(u8, result, "\"10 \"") == null);
}

test "grap label style inheritance, formatted values and tick shifts" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out = Writer.Allocating.init(a);
    var c = Context{ .io = std.testing.io, .alloc = a, .out = &out.writer, .lib = null };
    try c.picture(
        \\coord x 0,100 y 0,100
        \\label top "a" above size + 2 "b" down 0.4
        \\plot sprintf("x=%.1f, y=%g",1.2,3) at 5,10
        \\ticks top left 0.4 up 0.1 from 0 to 2
    , true);
    const result = out.written();
    try std.testing.expect(std.mem.find(u8, result, "\"\\s+2a\\s-2\" above \"\\s+2b\\s-2\" above") != null);
    try std.testing.expect(std.mem.find(u8, result, "\"x=1.2, y=3\" at xy_gg(5,10)") != null);
    try std.testing.expectEqual(3, std.mem.count(u8, result, " + (-0.4,0.1)"));
}

test "grap applies each tick or grid list with its active attributes" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out = Writer.Allocating.init(a);
    var context = Context{ .io = t.io, .alloc = a, .out = &out.writer, .lib = null };
    try context.picture(
        \\coord x 0,100 y 0,100
        \\ticks bottom in .2 at 1,2 out .3 at 4,5
        \\grid left dotted at 2 "here" ticks off dashed from 4 to 6
    , true);
    const result = out.written();
    try t.expectEqual(2, std.mem.count(u8, result, "Ticks_gg:"));
    try t.expectEqual(2, std.mem.count(u8, result, "Grid_gg:"));
    try t.expect(std.mem.find(u8, result, "ticklen = 0.2\n\tline  up ticklen from (x_gg(1),0)") != null);
    try t.expect(std.mem.find(u8, result, "ticklen = 0.3\n\tline  down ticklen from (x_gg(4),0)") != null);
    try t.expectEqual(1, std.mem.count(u8, result, "rjust"));
    try t.expectEqual(3, std.mem.count(u8, result, "line dashed right framewid"));
}

test "grap log log leaves explicit ranges for both axes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out = Writer.Allocating.init(a);
    var c = Context{ .io = std.testing.io, .alloc = a, .out = &out.writer, .lib = null };
    try c.process(".G1\ncoord log log x 1,100 y 1,100\n1 1\n10 10\n.G2\n", "-");
    try std.testing.expect(std.mem.find(u8, out.written(), "at xy_gg(0,0)") != null);
    try std.testing.expect(std.mem.find(u8, out.written(), "at xy_gg(1,1)") != null);
}

test "grap limits each explicit tick list to 200 entries" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out = Writer.Allocating.init(a);
    var context = Context{ .io = t.io, .alloc = a, .out = &out.writer, .lib = null };
    const full = comptime blk: {
        var list: Str = "ticks bottom at 1";
        for (1..200) |_| list = list ++ ",1";
        break :blk list;
    };
    try context.picture(full ++ " at 2\n", true);
    try t.expectError(error.TooManyTicks, context.picture(full ++ ",1\n", true));
    try t.expectEqualStrings("too many ticks (200)", context.fault.message);
}

test "grap bare definitions and forwarded argument lists use the input stack" {
    const source =
        \\.G1
        \\define marker @"<$1>|<$2>" at (1,2)@
        \\define apply @$1@
        \\marker
        \\marker(a\,b)
        \\apply(marker)(left,right)
        \\.G2
        \\
    ;
    for ([_]bool{ false, true }) |trace| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var out = Writer.Allocating.init(a);
        var debug = Debug{ .alloc = a, .out = &out.writer };
        if (trace) try debug.initDefaults();
        var c = Context{ .io = std.testing.io, .alloc = a, .out = &out.writer, .lib = null, .debug = if (trace) &debug else null };
        try c.process(source, "-");
        if (trace) {
            try std.testing.expect(std.mem.find(u8, out.written(), "arg 1.1 = <left>\narg 1.2 = <right>\n") != null);
            try std.testing.expect(std.mem.find(u8, out.written(), " <\\> <>>\n  3 push char <>>\n  3 pop char <>>\n <>> <|>") != null);
            try std.testing.expectEqual(0, debug.macro_depth);
        } else {
            const markers =
                \\box invis wid 0 ht 1*textht "<$1>|<$2>" at xy_gg(1,2)
                \\box invis wid 0 ht 1*textht "<a\>|<b>" at xy_gg(1,2)
                \\box invis wid 0 ht 1*textht "<left>|<right>" at xy_gg(1,2)
                \\
            ;
            try std.testing.expect(std.mem.find(u8, out.written(), markers) != null);
        }
    }
}

test "grap loops step from a reassigned index and bound active for frames" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out = Writer.Allocating.init(a);
    var c = Context{ .io = t.io, .alloc = a, .out = &out.writer, .lib = null };
    try c.picture(
        \\flag=0
        \\for i=1 to 3 do {plot i at i,1; if i == 2 && flag == 0 then {i=0; flag=1}}
        \\plot i at 4,2
        \\
    , true);
    const points =
        \\"1" at xy_gg(1,1)
        \\"2" at xy_gg(2,1)
        \\"1" at xy_gg(1,1)
        \\"2" at xy_gg(2,1)
        \\"3" at xy_gg(3,1)
        \\"4" at xy_gg(4,2)
        \\
    ;
    try t.expect(std.mem.find(u8, out.written(), points) != null);
    var nested: Str = "plot 1 at 1,1";
    for (0..9) |_| nested = try std.mem.concat(a, u8, &.{ "for j=1 to 1 do {", nested, "}" });
    try c.picture(try std.mem.concat(a, u8, &.{ "if 1 then {", nested, "}\n" }), true);
    try t.expectError(error.TooManyLoops, c.picture(try std.mem.concat(a, u8, &.{ "for k=1 to 1 do {", nested, "}\n" }), true));
    try t.expectEqualStrings("for loop nested too deep", c.fault.message);
    try t.expectEqualStrings("for j=1 to 1 do {plot 1 at 1,1}", c.fault.loop_context.?);
}

test "grap evaluates bare string conditions left to right across macro and loop bodies" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var out = Writer.Allocating.init(arena.allocator());
    var c = Context{ .io = t.io, .alloc = arena.allocator(), .out = &out.writer, .lib = null };
    try c.process(
        \\.G1
        \\define cond @"a"=="a" || "b"=="c" && "d"!="d"@
        \\for i=1 to 2 do {for j=1 to 2 do {if cond then {plot 1 at i,j} else {plot 0 at i,j}}}
        \\if 1 || 0 && 0 then {plot 1 at 1,3} else {plot 0 at 1,3}
        \\if ("a"=="a") || ("b"=="c") && ("d"!="d") then {plot 1 at 1,4} else {plot 0 at 1,4}
        \\.G2
        \\
    , "-");
    const text = out.written();
    try t.expectEqual(4, std.mem.count(u8, text, "\"0\" at xy_gg("));
    try t.expect(std.mem.find(u8, text, "\"1\" at xy_gg(1,3)\n\"1\" at xy_gg(1,4)\n") != null);
}

test "grap expands definitions only inside executed branches and loop iterations" {
    const t = std.testing;
    for ([_]bool{ false, true }) |trace| {
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var out = Writer.Allocating.init(a);
        var debug = Debug{ .alloc = a, .out = &out.writer };
        if (trace) try debug.initDefaults();
        var c = Context{ .io = t.io, .alloc = a, .out = &out.writer, .lib = null, .debug = if (trace) &debug else null };
        try c.process(
            \\.G1
            \\define mark @"before" at 1,1@
            \\if 0 then {define mark @"after" at 2,2@}
            \\if 1 then {mark} else {copy "missing-grap-branch"}
            \\for i=1 to 2 do {if i==2 then {define mark @"after" at 2,2@} else {define mark @"mid" at 3,3@}
            \\mark}
            \\mark
            \\.G2
            \\
        , "-");
        const text = out.written();
        try t.expectEqual(1, std.mem.count(u8, text, "\"before\" at xy_gg(1,1)"));
        try t.expectEqual(1, std.mem.count(u8, text, "\"mid\" at xy_gg(3,3)"));
        try t.expectEqual(2, std.mem.count(u8, text, "\"after\" at xy_gg(2,2)"));
        if (!trace) {
            try t.expectError(error.CopyFailed, c.picture("if 1 then {copy \"missing-grap-branch\"}\n", true));
            try t.expect(std.mem.startsWith(u8, c.fault.message, "can't open file missing-grap-branch"));
        }
    }
}

test "grap resumes nested macros after the selected arm has updated definitions" {
    const t = std.testing;
    for ([_]bool{ false, true }) |trace| {
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var out = Writer.Allocating.init(a);
        var debug = Debug{ .alloc = a, .out = &out.writer };
        if (trace) try debug.initDefaults();
        var c = Context{ .io = t.io, .alloc = a, .out = &out.writer, .lib = null, .debug = if (trace) &debug else null };
        try c.process(
            \\.G1
            \\define mark @"before" at 1,1@
            \\define choose {if $1 then {define mark @"after" at 2,2@} else {define mark @"mid" at 3,3@}
            \\mark}
            \\define outer {choose($1)
            \\mark}
            \\define skip {if 0 then {copy "missing-grap-nested"}}
            \\skip
            \\if 0 then {outer(1)}
            \\mark
            \\for i=1 to 2 do {outer(i==2)}
            \\mark
            \\.G2
            \\
        , "-");
        const text = out.written();
        try t.expectEqual(1, std.mem.count(u8, text, "\"before\" at xy_gg(1,1)"));
        try t.expectEqual(2, std.mem.count(u8, text, "\"mid\" at xy_gg(3,3)"));
        try t.expectEqual(3, std.mem.count(u8, text, "\"after\" at xy_gg(2,2)"));
        try t.expectEqual(0, debug.macro_depth);
    }
}

test "grap nested copy executes selected branches and resumes each source file" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const middle = try std.fs.path.join(a, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path, "middle" });
    const leaf = try std.fs.path.join(a, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path, "leaf" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "middle", .data = try std.fmt.allocPrint(a,
        \\if 0 then {{copy "missing-grap-nested"}}
        \\mark
        \\if 1 then {{copy "{s}"}}
        \\mark
        \\
    , .{leaf}) });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "leaf", .data =
        \\if 1 then {define mark @"after" at 2,2@} else {define mark @"wrong" at 3,3@}
        \\mark
        \\
    });
    var out = Writer.Allocating.init(a);
    var c = Context{ .io = t.io, .alloc = a, .out = &out.writer, .lib = null };
    try c.process(try std.fmt.allocPrint(a,
        \\.G1
        \\define mark @"before" at 1,1@
        \\copy "{s}"
        \\mark
        \\.G2
        \\
    , .{middle}), "-");
    const text = out.written();
    const lines = try std.fmt.allocPrint(a, ".lf 1 {s}\n.lf 1 {s}\n.lf 3 {s}\n.lf 3 -\n", .{ middle, leaf, middle });
    try t.expect(std.mem.find(u8, text, lines) != null);
    try t.expectEqual(1, std.mem.count(u8, text, "\"before\" at xy_gg(1,1)"));
    try t.expectEqual(3, std.mem.count(u8, text, "\"after\" at xy_gg(2,2)"));

    try tmp.dir.writeFile(t.io, .{ .sub_path = "leaf", .data = "if 1 then {copy \"missing-grap-nested\"}\n" });
    const caller = try std.fmt.allocPrint(a, "copy \"{s}\"\n", .{middle});
    try t.expectError(error.CopyFailed, c.picture(caller, true));
    var position = c.fault.offset;
    const change = c.trace.locate(&position) orelse return error.TestUnexpectedResult;
    try t.expectEqualStrings(leaf, change.origin.file);
    try t.expectEqual(caller.len, change.origin.resume_at.?);
}

test "grap copy thru executes each conditional row before resuming the caller" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rows = try std.fs.path.join(a, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path, "rows" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "rows", .data = "1\n0\n" });
    var out = Writer.Allocating.init(a);
    var c = Context{ .io = t.io, .alloc = a, .out = &out.writer, .lib = null };
    try c.process(try std.fmt.allocPrint(a,
        \\.G1
        \\define mark @"before" at 1,1@
        \\define row {{if $1 then {{define mark @"after" at 2,2@}} else {{define mark @"mid" at 3,3@}}
        \\mark}}
        \\copy "{s}" thru row
        \\mark
        \\copy thru row until "STOP"
        \\1
        \\0
        \\STOP
        \\mark
        \\.G2
        \\
    , .{rows}), "-");
    const text = out.written();
    const lines = try std.fmt.allocPrint(a, ".lf 1 {s}\n.lf 5 -\n", .{rows});
    try t.expect(std.mem.find(u8, text, lines) != null);
    const sequence =
        \\box invis wid 0 ht 1*textht "after" at xy_gg(2,2)
        \\box invis wid 0 ht 1*textht "mid" at xy_gg(3,3)
        \\box invis wid 0 ht 1*textht "mid" at xy_gg(3,3)
        \\
    ;
    try t.expectEqual(2, std.mem.count(u8, text, sequence));

    try tmp.dir.writeFile(t.io, .{ .sub_path = "rows", .data = "1\nSTOP\n\"tail\" at 3,3\n" });
    out.clearRetainingCapacity();
    try c.process(try std.fmt.allocPrint(a,
        \\.G1
        \\copy "{s}" thru {{if $1 then {{"row" at 1,1}} else {{copy "missing-grap-row"}}}} until "STOP"
        \\"outer" at 2,2
        \\.G2
        \\
    , .{rows}), "-");
    const resumed =
        \\box invis wid 0 ht 1*textht "row" at xy_gg(1,1)
        \\box invis wid 0 ht 1*textht "tail" at xy_gg(3,3)
        \\box invis wid 0 ht 1*textht "outer" at xy_gg(2,2)
        \\
    ;
    try t.expect(std.mem.find(u8, out.written(), resumed) != null);
}

test "grap takes arguments for a suspended macro's final name from its caller" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var out = Writer.Allocating.init(arena.allocator());
    var c = Context{ .io = t.io, .alloc = arena.allocator(), .out = &out.writer, .lib = null };
    try c.process(
        \\.G1
        \\define show {plot $1 at 1,1}
        \\define pick {if $1 then {define mark @2@}
        \\show}
        \\pick(1)(4)
        \\pick(0)(mark)
        \\.G2
        \\
    , "-");
    const points =
        \\"4" at xy_gg(1,1)
        \\"2" at xy_gg(1,1)
        \\
    ;
    try t.expect(std.mem.find(u8, out.written(), points) != null);
}
