const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Str = []const u8;
// Character spacing classes and predefined names from Plan 9 eqn.
const spacing = [_][11]u8{
    .{ 1, 1, 1, 1, 1, 1, 1, 2, 2, 2, 0 },
    .{ 1, 0, 1, 1, 1, 1, 1, 2, 2, 2, 0 },
    .{ 1, 1, 0, 1, 1, 1, 1, 3, 2, 1, 0 },
    .{ 1, 1, 1, 0, 1, 1, 1, 2, 2, 2, 0 },
    .{ 1, 1, 1, 1, 1, 2, 1, 2, 3, 3, 0 },
    .{ 2, 2, 2, 1, 1, 1, 1, 2, 3, 3, 0 },
    .{ 1, 1, 1, 1, 1, 1, 1, 2, 2, 1, 0 },
    .{ 2, 2, 2, 2, 2, 2, 3, 2, 3, 2, 0 },
    .{ 3, 3, 1, 2, 2, 3, 2, 3, 0, 1, 1 },
    .{ 1, 1, 1, 1, 1, 1, 1, 2, 2, 0, 0 },
    .{ 4, 4, 4, 4, 4, 4, 4, 4, 5, 4, 1 },
};
const names = [_]struct { Str, Str }{
    .{ ">=", "\\(>=" },
    .{ "<=", "\\(<=" },
    .{ "==", "\\(==" },
    .{ "!=", "\\(!=" },
    .{ "+-", "\\(+-" },
    .{ "->", "\\(->" },
    .{ "<-", "\\(<-" },
    .{ "inf", "\\(if" },
    .{ "infinity", "\\(if" },
    .{ "partial", "\\(pd" },
    .{ "half", "\\f1\\(12\\fP" },
    .{ "prime", "\\f1\\v'.5m'\\s+3\\(fm\\s-3\\v'-.5m'\\fP" },
    .{ "dollar", "\\f1$\\fP" },
    .{ "nothing", "" },
    .{ "times", "\\(mu" },
    .{ "del", "\\(gr" },
    .{ "grad", "\\(gr" },
    .{ "approx", "\\v'-.2m'\\z\\(ap\\v'.25m'\\(ap\\v'-.05m'" },
    .{ "cdot", "\\v'-.3m'.\\v'.3m'" },
    .{ "...", "\\v'-.25m'\\ .\\ .\\ .\\ \\v'.25m'" },
    .{ ",...,", "\\f1,\\fP\\ .\\ .\\ .\\ \\f1,\\fP\\|" },
    .{ "alpha", "α" },
    .{ "ALPHA", "Α" },
    .{ "beta", "β" },
    .{ "BETA", "Β" },
    .{ "gamma", "γ" },
    .{ "GAMMA", "Γ" },
    .{ "delta", "δ" },
    .{ "DELTA", "Δ" },
    .{ "epsilon", "ε" },
    .{ "EPSILON", "Ε" },
    .{ "omega", "ω" },
    .{ "OMEGA", "Ω" },
    .{ "lambda", "λ" },
    .{ "LAMBDA", "Λ" },
    .{ "mu", "μ" },
    .{ "MU", "Μ" },
    .{ "nu", "ν" },
    .{ "NU", "Ν" },
    .{ "theta", "θ" },
    .{ "THETA", "Θ" },
    .{ "phi", "φ" },
    .{ "PHI", "Φ" },
    .{ "pi", "π" },
    .{ "PI", "Π" },
    .{ "sigma", "σ" },
    .{ "SIGMA", "Σ" },
    .{ "xi", "ξ" },
    .{ "XI", "Ξ" },
    .{ "zeta", "ζ" },
    .{ "ZETA", "Ζ" },
    .{ "iota", "ι" },
    .{ "IOTA", "Ι" },
    .{ "eta", "η" },
    .{ "ETA", "Η" },
    .{ "kappa", "κ" },
    .{ "KAPPA", "Κ" },
    .{ "rho", "ρ" },
    .{ "RHO", "Ρ" },
    .{ "tau", "τ" },
    .{ "TAU", "Τ" },
    .{ "omicron", "ο" },
    .{ "OMICRON", "Ο" },
    .{ "upsilon", "υ" },
    .{ "UPSILON", "Υ" },
    .{ "psi", "ψ" },
    .{ "PSI", "Ψ" },
    .{ "chi", "χ" },
    .{ "CHI", "Χ" },
    .{ "and", "\\f1and\\fP" },
    .{ "for", "\\f1for\\fP" },
    .{ "if", "\\f1if\\fP" },
    .{ "Re", "\\f1Re\\fP" },
    .{ "Im", "\\f1Im\\fP" },
    .{ "sin", "\\f1sin\\fP" },
    .{ "cos", "\\f1cos\\fP" },
    .{ "tan", "\\f1tan\\fP" },
    .{ "arc", "\\f1arc\\fP" },
    .{ "sinh", "\\f1sinh\\fP" },
    .{ "coth", "\\f1coth\\fP" },
    .{ "tanh", "\\f1tanh\\fP" },
    .{ "cosh", "\\f1cosh\\fP" },
    .{ "lim", "\\f1lim\\fP" },
    .{ "log", "\\f1log\\fP" },
    .{ "ln", "\\f1ln\\fP" },
    .{ "max", "\\f1max\\fP" },
    .{ "min", "\\f1min\\fP" },
    .{ "exp", "\\f1exp\\fP" },
    .{ "det", "\\f1det\\fP" },
};
fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}
fn starts(a: Str, b: Str) bool {
    return std.mem.startsWith(u8, a, b);
}
fn has(s: Str, c: u8) bool {
    return std.mem.findScalar(u8, s, c) != null;
}
fn pad(n: u8) Str {
    return ([_]Str{ "", "\\^", "\\|", "\\|\\^", "\\|\\|", "\\|\\|\\^" })[n];
}
fn rounded(n: f64) f64 {
    // eqn emits six significant digits for troff dimensions.
    if (@abs(n) < 0.0000005) return 0;
    var factor: f64 = 1000000;
    while (@abs(n) * factor >= 1000000) factor /= 10;
    while (@abs(n) * factor < 100000) factor *= 10;
    return @round(n * factor) / factor;
}
const Box = struct {
    id: usize,
    height: f64,
    base: f64 = 0,
    left: u8 = 0,
    right: u8 = 0,
    fn combine(b: *Box, r: Box, w: *Io.Writer) !void {
        const base = @max(b.base, r.base);
        b.height = base + @max(b.height - b.base, r.height - r.base);
        b.base = base;
        try w.print(".as {d} \"{s}\\*({d}\n", .{ b.id, pad(spacing[b.right][r.left]), r.id });
        b.right = r.right;
    }
    const Accent = enum { vec, dyad, hat, tilde, dot, dotdot, utilde, bar, highbar, lowbar, under };

    fn measured(w: *Io.Writer, id: usize, scale: f64) !void {
        const points: i32 = @intFromFloat(@round(scale * 10) - 10);
        try w.print(".nr {d} 0\\w'\\s{s}{d}\\*({d}'\n", .{ id, if (points >= 0) @as(Str, "+") else "", points, id });
    }
    fn accent(b: *Box, kind: Accent, scale: f64, p: *Parser) !void {
        const ctx = p.ctx;
        const w = ctx.out;
        const mark = try p.reserve();
        defer p.used[mark] = false;
        const offset = try p.reserve();
        defer p.used[offset] = false;
        try measured(w, b.id, scale);
        try w.print(".nr 10 {d}m\n", .{rounded(@max(0, (b.height - b.base - 1) / scale))});
        try w.writeAll(switch (kind) {
            .highbar => ".nr 10 \\n(10+0.25m\n",
            .lowbar => ".nr 10 0\n",
            else => ".if \\n(ct>1 .nr 10 \\n(10+0.25m\n",
        });
        try w.print(".nr {d} 0.025m\n.if \\n(ct>1 .nr {d} 0.05m\n.ds {d} ", .{ offset, offset, mark });
        switch (kind) {
            .under => try w.print("\\v'-0.1m'\\l'\\n({d}u-0.05m\\(ul'\\h'0.05m'\\v'0.1m'\n", .{b.id}),
            .bar, .lowbar, .highbar => try w.print("\\v'-0.68m'\\h'0.05m'\\l'\\n({d}u-0.1m'\\h'0.05m'\\v'0.68m'\n", .{b.id}),
            else => {
                const def = switch (kind) {
                    .vec => "\\f1\\v'-.5m'\\s-3\\(->\\s0\\v'.5m'\\fP",
                    .dyad => "\\f1\\v'-.5m'\\s-3\\z\\(<-\\|\\(->\\s0\\v'.5m'\\fP",
                    .hat => "\\f1\\v'-.05m'\\s+1^\\s0\\v'.05m'\\fP",
                    .tilde => "\\f1\\v'-.05m'\\s+1~\\s0\\v'.05m'\\fP",
                    .dot => "\\f1\\v'-.67m'.\\v'.67m'\\fP",
                    .dotdot => "\\f1\\v'-.67m'..\\v'.67m'\\fP",
                    .utilde => "\\f1\\v'1.0m'\\s+2~\\s-2\\v'-1.0m'\\fP",
                    else => unreachable,
                };
                const key = try std.fmt.allocPrint(ctx.a, "{s}_def", .{@tagName(kind)});
                try w.print("{s}\n", .{ctx.defs.get(key) orelse def});
            },
        }
        if (kind == .under or kind == .utilde) {
            try w.print(".nr {d} 0\n.nr 10 0-{s}{d}m\n.if \\n(ct%2=1 .nr 10 0\\n(10-{s}m\n", .{ offset, if (kind == .under) @as(Str, ".1m-") else "", rounded(b.base / scale), if (kind == .under) @as(Str, ".1") else "0.1" });
        } else b.height += 0.25 * scale;
        try measured(w, mark, scale);
        if (b.left != 2 and b.left != 8 and b.left != 9) try w.print(".nr {d} 0\n", .{offset});
        try w.print(".as {d} \\h'-\\n({d}u-\\n({d}u/2u+\\n({d}u'\\v'0-\\n(10u'\\*({d}\\v'\\n(10u'\\h'-\\n({d}u+\\n({d}u/2u-\\n({d}u'\n", .{ b.id, b.id, mark, offset, mark, mark, b.id, offset });
    }

    fn width(b: Box, w: *Io.Writer) !void {
        try w.print(".nr {d} 0\\w'\\s+0\\*({d}'\n", .{ b.id, b.id });
    }
    fn over(b: *Box, r: Box, w: *Io.Writer, tmp: usize) !void {
        try b.width(w);
        try r.width(w);
        try w.print(".nr {d} \\n({d}\n.if \\n({d}>\\n({d} .nr {d} \\n({d}\n.nr {d} \\n({d}+0.5m\n", .{ tmp, b.id, r.id, tmp, tmp, r.id, tmp, tmp });
        const down = rounded(r.height - r.base - 0.3);
        const up = rounded(0.6 + b.base);
        try w.print(".ds {d} \\v'{d}m'\\h'\\n({d}u-\\n({d}u/2u'\\*({d}\\v'{d}m'\\\n", .{ b.id, down, tmp, r.id, r.id, -down });
        try w.print("\\h'-\\n({d}u-\\n({d}u/2u'\\v'{d}m'\\*({d}\\v'{d}m'\\\n", .{ r.id, b.id, -up, b.id, up });
        try w.print("\\h'-\\n({d}u-\\n({d}u/2u+0.1m'\\v'-0.3m'\\l'\\n({d}u-0.2m'\\h'0.1m'\\v'0.3m'\n", .{ tmp, b.id, tmp });
        b.base = r.height - 0.3;
        b.height += r.height + 0.3;
    }
    fn paired(b: *Box, lower: Box, upper: Box, p: *Parser, scale: f64, small: f64) !void {
        const tmp = try p.reserve();
        defer p.used[tmp] = false;
        const w = p.ctx.out;
        const top = b.height - b.base;
        var subshift = 0.2 * scale;
        if (b.base > lower.base + subshift) subshift += b.base;
        const supshift = if (upper.height < 0.6 * top) -top + upper.height - upper.base - 0.2 * small else -0.4 * top - upper.base;
        b.base = subshift + lower.base - b.base;
        b.height += b.base + @max(0, upper.height - 0.6 * top);
        try w.print(".ds {d} \\^\\*({d}\n", .{ lower.id, lower.id });
        try measured(w, lower.id, small);
        try w.print(".ds {d} {s}\\*({d}\n", .{ upper.id, pad(if (b.right == 8) 4 else 1), upper.id });
        try measured(w, upper.id, small);
        try w.print(".nr {d} \\n({d}\n.if \\n({d}>\\n({d} .nr {d} \\n({d}\n", .{ tmp, upper.id, lower.id, tmp, tmp, lower.id });
        const delta: usize = @intFromFloat(@round((scale - small) * 10));
        const y1 = rounded(subshift / small);
        const y2 = rounded(supshift / small);
        try w.print(".as {d} \\s-{d}\\v'{d}m'\\*({d}\\v'{d}m'\\h'-\\n({d}u'\\\n", .{ b.id, delta, y1, lower.id, -y1, lower.id });
        try w.print("\\v'{d}m'\\*({d}\\v'{d}m'\\h'-\\n({d}u+\\n({d}u'\\s+{d}\\^\n", .{ y2, upper.id, -y2, upper.id, tmp, delta });
        b.right = upper.right;
    }
    fn shift(b: *Box, r: Box, sup: bool, w: *Io.Writer, scale: f64, small: f64) !void {
        const top = b.height - b.base;
        const dy = if (!sup) b.base + 0.2 * scale else if (r.height < 0.6 * top) -top + r.height - r.base - 0.2 * small else -0.4 * top - r.base;
        const shift_by = rounded(dy / scale);
        const delta: usize = @intFromFloat(@round((scale - small) * 10));
        const gap = if (sup and b.right == 8) @as(u8, 4) else if (sup and b.right != 2 and b.right != 9) @max(1, spacing[b.right][r.left]) else @max(2, spacing[b.right][r.left]);
        try w.print(".as {d} \\v'{d}m'\\s-{d}{s}\\*({d}\\s+{d}\\^\\v'{d}m'\n", .{ b.id, shift_by, delta, pad(gap), r.id, delta, -shift_by });
        if (sup) {
            b.height += @max(0, r.height - 0.6 * top);
            b.right = r.right;
        } else {
            b.base = dy + r.base;
            b.height = @max(top + b.base, r.height);
            b.right = 0;
        }
    }
};
fn class(c: u8, font: Str) u8 {
    if (std.ascii.isDigit(c)) return 3;
    if (std.ascii.isAlphabetic(c)) return if (!eq(font, "2")) 1 else switch (c) {
        'f' => 8,
        'j' => 9,
        else => 2,
    };
    return switch (c) {
        '(', '[' => 4,
        ')', ']' => 5,
        '/' => 6,
        '=', '+', '-', '>', '<' => 7,
        '|' => 10,
        else => 0,
    };
}
fn setFont(w: *Io.Writer, prev: *Str, font: Str) !void {
    if (eq(prev.*, font)) return;
    if (prev.*.len != 0) try w.writeAll("\\fP");
    try w.print("\\f{s}", .{font});
    prev.* = font;
}
fn text(w: *Io.Writer, b: *Box, token: Str, font: Str) !void {
    for ([_]Str{ "sum", "prod", "union", "inter" }, [_]Str{ "*S", "*P", "cu", "ca" }) |op, code| {
        if (eq(token, op)) {
            b.height += 0.3;
            b.base = 0.3;
            return w.print(".ds {d} \\|\\v'.3m'\\s+5\\({s}\\s-5\\v'-.3m'\\|\n", .{ b.id, code });
        }
    }
    if (eq(token, "int")) {
        b.height = 1.61;
        b.base = 0.3;
        return w.print(".ds {d} \\v'.1m'\\s+4\\(is\\s-4\\v'-.1m'\n", .{b.id});
    }
    try w.print(".ds {d} \"", .{b.id});
    if (starts(token, "\"")) {
        if (std.mem.find(u8, token, "\\f") != null) return w.print("{s}\n", .{token[1..]});
        return w.print("\\f{s}{s}\\fP\n", .{ font, token[1..] });
    }
    if (eq(token, "~")) return w.writeAll("\\ \n");
    if (eq(token, "^")) return w.writeAll("\\|\n");
    if (eq(token, "\t")) return w.writeAll("\\t\n");
    for (names) |name| if (eq(token, name[0])) return w.print("{s}\n", .{name[1]});
    var prev: Str = "";
    var i: usize = 0;
    while (i < token.len) {
        const c = token[i];
        const kind = class(c, font);
        if (i == 0) b.left = kind else if (c != '.') {
            const shim = pad(spacing[b.right][kind]);
            if (shim.len > 0) {
                try setFont(w, &prev, font);
                try w.writeAll(shim);
            }
        }
        b.right = kind;
        const roman = std.ascii.isDigit(c) or has(":;!%?()[],", c) or (c == '.' and eq(prev, "1"));
        try setFont(w, &prev, if (roman and eq(font, "2")) "1" else font);
        i += 1;
        if (i < token.len and ((has("<>", c) and token[i] == '=') or (c == '<' and token[i] == '-') or (c == '-' and token[i] == '>'))) {
            try w.print("\\({c}{c}", .{ c, token[i] });
            i += 1;
            continue;
        }
        switch (c) {
            '=' => try w.writeAll("\\(eq"),
            '+' => try w.writeAll("\\(pl"),
            '-' => try w.writeAll("\\(mi"),
            '\'' => try w.writeAll("\\(fm"),
            '|' => try w.writeAll("\\v'.17m'\\z|\\v'-.17m'\\|"),
            else => {
                const n: usize = if (c == '\\' and i < token.len and token[i] == '(') 4 else @import("utf.zig").decode(token[i - 1 ..]).?.width;
                const end = @min(token.len, i - 1 + n);
                try w.writeAll(token[i - 1 .. end]);
                i = end;
            },
        }
    }
    try w.writeAll("\\fP\n");
}
const Parser = struct {
    ctx: *Context,
    tokens: []const Str,
    // Each active subexpression owns a two-digit troff string. A limit
    // expression needs a fourth string before releasing its operands.
    used: [100]bool = @splat(false),
    fn reserve(p: *Parser) !usize {
        for (11..p.used.len) |i| if (!p.used[i]) {
            p.used[i] = true;
            return i;
        };
        return error.ExpressionTooDeep;
    }

    fn release(p: *Parser, box: Box) void {
        p.used[box.id] = false;
        p.ctx.classes[box.id] = .{ .left = box.left, .right = box.right };
    }

    const Column = struct {
        alignment: enum { left, center, right },
        gap: f64,
        cells: []Box,

        fn parse(p: *Parser, word: Str, level: u8, font: Str, scale: f64) anyerror!Column {
            if (!isColumn(word)) return error.ExpectedColumn;
            var gap: f64 = if (eq(word, "pile") or eq(word, "col")) 0 else 0.4;
            if (!eq(p.peek(), "{")) {
                const n = try std.fmt.parseInt(i32, try p.take(), 10);
                gap = @as(f64, @floatFromInt(n)) / 100;
            }
            if (!eq(try p.take(), "{")) return error.MissingBrace;
            var cells: std.ArrayList(Box) = .empty;
            while (true) {
                if (eq(p.peek(), "}") or eq(p.peek(), "above")) return error.ExpectedExpression;
                try cells.append(p.ctx.a, try p.sequence(try p.reserve(), level + 1, font, scale));
                const sep = try p.take();
                if (eq(sep, "}")) break;
                if (!eq(sep, "above")) return error.MissingBrace;
            }
            return .{ .alignment = switch (word[0]) {
                'l' => .left,
                'r' => .right,
                else => .center,
            }, .gap = gap * scale, .cells = cells.items };
        }

        fn render(col: Column, p: *Parser, scale: f64) !Box {
            const w = p.ctx.out;
            const id = try p.reserve();
            const mid = (col.cells.len - 1) / 2;
            var height: f64 = 0;
            var below: f64 = 0;
            for (col.cells, 0..) |cell, i| {
                height += cell.height;
                if (i != 0) height += col.gap;
                if (i > mid) below += cell.height + col.gap;
                try Box.measured(w, cell.id, scale);
                if (i == 0) try w.print(".nr {d} \\n({d}\n", .{ id, cell.id }) else try w.print(".if \\n({d}>\\n({d} .nr {d} \\n({d}\n", .{ cell.id, id, id, cell.id });
            }
            const base = if (col.cells.len % 2 == 1) below + col.cells[mid].base else below - 0.5 * scale - col.gap;
            try w.print(".ds {d} \\v'{d}m'\\h'{d}u*\\n({d}u'\\\n", .{ id, rounded(base / scale), @intFromBool(col.alignment == .right), id });
            var total: f64 = 0;
            var i = col.cells.len;
            while (i > 0) {
                i -= 1;
                const cell = col.cells[i];
                const dy = (total + cell.base) / scale;
                try w.print("\\v'{d}m'", .{rounded(-dy)});
                switch (col.alignment) {
                    .left => try w.print("\\*({d}\\h'-\\n({d}u'", .{ cell.id, cell.id }),
                    .right => try w.print("\\h'-\\n({d}u'\\*({d}", .{ cell.id, cell.id }),
                    .center => try w.print("\\h'\\n({d}u-\\n({d}u/2u'\\*({d}\\h'-\\n({d}u-\\n({d}u/2u'", .{ id, cell.id, cell.id, id, cell.id }),
                }
                try w.print("\\v'{d}m'\\\n", .{rounded(dy)});
                total += cell.height + col.gap;
                p.release(cell);
            }
            try w.print("\\v'{d}m'\\h'{d}u*\\n({d}u'\n", .{ rounded(-base / scale), @intFromBool(col.alignment != .right), id });
            return p.resultBox(id, height, base);
        }
    };

    fn isColumn(word: Str) bool {
        for ([_]Str{ "col", "ccol", "rcol", "lcol", "pile", "cpile", "rpile", "lpile" }) |name| if (eq(word, name)) return true;
        return false;
    }
    fn resultBox(p: *Parser, id: usize, height: f64, base: f64) Box {
        const classes = p.ctx.classes[id];
        return .{ .id = id, .height = height, .base = base, .left = classes.left, .right = classes.right };
    }
    fn matrix(p: *Parser, level: u8, font: Str, scale: f64) anyerror!Box {
        if (!eq(try p.take(), "{")) return error.MissingBrace;
        var cols: std.ArrayList(Column) = .empty;
        while (!eq(p.peek(), "}")) {
            const col = try Column.parse(p, try p.take(), level, font, scale);
            if (cols.items.len != 0 and col.cells.len != cols.items[0].cells.len) return error.UnequalRows;
            try cols.append(p.ctx.a, col);
        }
        _ = try p.take();
        if (cols.items.len == 0) return error.ExpectedColumn;
        // Use a common baseline and height across each matrix row.
        for (0..cols.items[0].cells.len) |i| {
            var up: f64 = 0;
            var down: f64 = 0;
            for (cols.items) |col| {
                const cell = col.cells[i];
                up = @max(up, cell.height - cell.base);
                down = @max(down, cell.base);
            }
            for (cols.items) |col| {
                col.cells[i].base = down;
                col.cells[i].height = up + down;
            }
        }
        const boxes = try p.ctx.a.alloc(Box, cols.items.len);
        for (cols.items, boxes) |col, *box| box.* = try col.render(p, scale);
        const id = try p.reserve();
        const w = p.ctx.out;
        try w.print(".ds {d} \"", .{id});
        for (boxes, 0..) |box, i| {
            if (i != 0) try w.writeAll("\\ \\ ");
            try w.print("\\*({d}", .{box.id});
            p.release(box);
        }
        try w.writeByte('\n');
        return p.resultBox(id, boxes[0].height, boxes[0].base);
    }

    fn limits(p: *Parser, main: Box, lower: ?Box, upper: ?Box, scale: f64, small: f64) !Box {
        const w = p.ctx.out;
        const id = try p.reserve();
        // fromto allocates a new string without resetting its spacing
        // classes. Retain them on reuse, including between equations.
        var result = p.resultBox(id, main.height, main.base);
        try Box.measured(w, main.id, scale);
        try w.print(".nr {d} \\n({d}\n", .{ id, main.id });
        for ([2]?Box{ lower, upper }) |limit| if (limit) |b| {
            try Box.measured(w, b.id, small);
            try w.print(".if \\n({d}>\\n({d} .nr {d} \\n({d}\n", .{ b.id, id, id, b.id });
            result.height += b.height;
        };
        try w.print(".ds {d} ", .{id});
        const delta: usize = @intFromFloat(@round((scale - small) * 10));
        if (lower) |b| {
            result.base += b.height;
            const dy = rounded((b.height - b.base + main.base) / scale);
            try w.print("\\v'{d}m'\\h'\\n({d}u-\\n({d}u/2u'\\s-{d}\\*({d}\\s+{d}\\h'-\\n({d}u-\\n({d}u/2u'\\v'{d}m'\\\n", .{ dy, id, b.id, delta, b.id, delta, id, b.id, -dy });
            p.release(b);
        }
        try w.print("\\h'\\n({d}u-\\n({d}u/2u'\\*({d}\\h'\\n({d}u-\\n({d}u/2u'\\\n", .{ id, main.id, main.id, id, main.id });
        p.release(main);
        if (upper) |b| {
            const dy = rounded((main.height - main.base + b.base) / scale);
            try w.print("\\v'{d}m'\\h'-\\n({d}u-\\n({d}u/2u'\\s-{d}\\*({d}\\s+{d}\\h'\\n({d}u-\\n({d}u/2u'\\v'{d}m'\\\n", .{ -dy, id, b.id, delta, b.id, delta, id, b.id, dy });
            p.release(b);
        }
        try w.writeByte('\n');
        return result;
    }
    fn peek(p: *Parser) Str {
        return if (p.tokens.len == 0) "" else p.tokens[0];
    }
    fn take(p: *Parser) !Str {
        if (p.tokens.len == 0) return error.ExpectedExpression;
        const word = p.tokens[0];
        p.tokens = p.tokens[1..];
        return word;
    }
    fn unit(p: *Parser, id: usize, level: u8, font: Str, prec: u8, scale: f64) anyerror!Box {
        if (level >= 64) return error.ExpressionTooDeep;
        const word = try p.take();
        var b = Box{ .id = id, .height = scale };
        const w = p.ctx.out;
        if (eq(word, "matrix") or isColumn(word)) {
            p.used[id] = false;
            if (eq(word, "matrix")) b = try p.matrix(level, font, scale) else {
                const col = try Column.parse(p, word, level, font, scale);
                b = try col.render(p, scale);
            }
        } else if (eq(word, "{")) {
            b = try p.sequence(id, level + 1, font, scale);
            if (!eq(try p.take(), "}")) return error.MissingBrace;
        } else if (eq(word, "fat")) {
            b = try p.unit(id, level + 1, font, 4, scale);
            try w.print(".ds {d} \\*({d}\\h'-\\w'\\*({d}'u+0.05m'\\*({d}\n", .{ b.id, b.id, b.id, b.id });
        } else if (eq(word, "up") or eq(word, "down") or eq(word, "back") or eq(word, "fwd")) {
            const n = std.fmt.parseInt(i32, try p.take(), 10) catch 0;
            b = try p.unit(id, level + 1, font, 4, scale);
            const distance = rounded(@as(f64, @floatFromInt(n)) * scale / 100);
            if (eq(word, "back") or eq(word, "fwd")) {
                try w.print(".ds {d} \\h'{s}{d}m'\\*({d}\n", .{ b.id, if (eq(word, "back")) @as(Str, "-") else "", distance, b.id });
            } else {
                const dy = if (eq(word, "up")) -distance else distance;
                try w.print(".ds {d} \\v'{d}m'\\*({d}\\v'{d}m'\n", .{ b.id, dy, b.id, -dy });
            }
        } else if (eq(word, "sqrt")) {
            b = try p.unit(id, level + 1, font, 2, scale);
            b.height = 1.15 * @floor(10.5 * b.height / scale + 0.99) * scale / 10;
            try w.print(".as {d} \\|\n", .{b.id});
            try b.width(w);
            if (!p.ctx.radical) try w.writeAll(".af 10 01\n");
            p.ctx.radical = true;
            try w.print(".nr 10 {d:.3}u*\\n(.su/10\n", .{9.2 * b.height});
            try w.print(".ds {d} \\v'{d}m'\\s(\\n(10\\(sr\\l'\\n({d}u\\(rn'\\s0\\v'{d}m'\\h'-\\n({d}u'\\^\\*({d}\n", .{ b.id, rounded(b.base), b.id, rounded(-b.base), b.id, b.id });
        } else if (eq(word, "font")) {
            const face = try p.take();
            const code: Str = if (eq(face, "R")) "1" else if (eq(face, "I")) "2" else if (eq(face, "B")) "3" else if (face.len == 1) face else try std.mem.concat(p.ctx.a, u8, &.{ "(", face });
            b = try p.unit(id, level + 1, code, 4, scale);
        } else if (eq(word, "bold") or eq(word, "roman") or eq(word, "italic")) {
            b = try p.unit(id, level + 1, if (word[0] == 'b') "3" else if (word[0] == 'r') "1" else "2", 4, scale);
        } else try text(w, &b, word, font);
        while (p.tokens.len > 0) {
            const op = p.peek();
            if (std.meta.stringToEnum(Box.Accent, op)) |mark| {
                _ = try p.take();
                try b.accent(mark, scale, p);
            } else if ((eq(op, "from") or eq(op, "to")) and prec < 1) {
                _ = try p.take();
                const small = @max(0.4, scale - 0.3);
                const lower = if (eq(op, "from")) try p.unit(try p.reserve(), level + 1, font, 1, small) else null;
                const more = lower != null and eq(p.peek(), "to");
                if (more) _ = try p.take();
                const upper = if (lower == null or more) try p.unit(try p.reserve(), level + 1, font, 1, small) else null;
                b = try p.limits(b, lower, upper, scale, small);
            } else if (eq(op, "over") and prec < 2) {
                _ = try p.take();
                const right = try p.unit(try p.reserve(), level + 1, font, 2, scale);
                const tmp = try p.reserve();
                try b.over(right, w, tmp);
                p.used[tmp] = false;
                p.release(right);
            } else if ((eq(op, "sub") and prec <= 3) or (eq(op, "sup") and prec < 3)) {
                _ = try p.take();
                const small = @max(0.4, rounded(scale - 0.3));
                const sup = eq(op, "sup");
                const right = try p.unit(try p.reserve(), level + 1, font, if (sup) 2 else 3, small);
                const upper = if (!sup and eq(p.peek(), "sup")) blk: {
                    _ = try p.take();
                    break :blk try p.unit(try p.reserve(), level + 1, font, 2, small);
                } else null;
                if (eq(word, "int")) {
                    if (!sup) try w.print(".ds {d} \\h'-0.4m'\\v'0.2m'\\*({d}\\v'-0.2m'\n", .{ right.id, right.id });
                    if (if (sup) right else upper) |hi| try w.print(".ds {d} \\v'-0.1m'\\h'0.05m'\\*({d}\\v'0.1m'\n", .{ hi.id, hi.id });
                }
                if (upper) |hi| {
                    try b.paired(right, hi, p, scale, small);
                    p.release(hi);
                } else try b.shift(right, sup, w, scale, small);
                p.release(right);
            } else break;
        }
        return b;
    }
    fn sequence(p: *Parser, id: usize, level: u8, font: Str, scale: f64) anyerror!Box {
        var b = try p.unit(id, level, font, 0, scale);
        while (p.tokens.len > 0 and !eq(p.peek(), "}") and !eq(p.peek(), "above")) {
            const right = try p.unit(try p.reserve(), level, font, 0, scale);
            try b.combine(right, p.ctx.out);
            p.release(right);
        }
        return b;
    }
};
const Classes = struct { left: u8 = 0, right: u8 = 0 };
const Context = struct {
    classes: [100]Classes = @splat(.{}),
    a: Allocator,
    out: *Io.Writer,
    radical: bool = false,
    delim: Str = "",
    suppress: bool = false,
    defs: std.StringHashMapUnmanaged(Str) = .empty,
    fn lex(ctx: *Context, input: Str, depth: u8, tokens: *std.ArrayList(Str)) anyerror!void {
        if (depth > 24 or tokens.items.len > 100000) return error.DefinitionTooDeep;
        var s = input;
        while (s.len > 0) {
            if (has(" \n\r", s[0])) {
                s = s[1..];
                continue;
            }
            if (has("{}~^\t", s[0])) {
                try tokens.append(ctx.a, s[0..1]);
                s = s[1..];
                continue;
            }
            if (s[0] == '"') {
                var i: usize = 1;
                while (i < s.len and s[i] != '"') : (i += 1) if (s[i] == '\\' and i + 1 < s.len) {
                    i += 1;
                };
                try tokens.append(ctx.a, s[0..i]);
                s = s[@min(i + 1, s.len)..];
                continue;
            }
            const end = std.mem.findAny(u8, s, "{}~^\t \n\r\"") orelse s.len;
            const token = s[0..end];
            s = s[end..];
            if (eq(token, "delim")) {
                s = std.mem.trimStart(u8, s, " \t\n");
                if (starts(s, "off")) {
                    ctx.delim = "";
                    s = s[3..];
                } else if (s.len >= 2) {
                    ctx.delim = s[0..2];
                    s = s[2..];
                } else return error.BadDelimiter;
            } else if (eq(token, "define") or eq(token, "tdefine") or eq(token, "ndefine")) {
                s = std.mem.trimStart(u8, s, " \t\n");
                const n = std.mem.findAny(u8, s, " \t\n") orelse return error.BadDefinition;
                const key = s[0..n];
                s = std.mem.trimStart(u8, s[n..], " \t\n");
                if (s.len == 0) return error.BadDefinition;
                const stop = std.mem.findScalar(u8, s[1..], s[0]) orelse return error.BadDefinition;
                if (!eq(token, "ndefine")) try ctx.defs.put(ctx.a, key, s[1 .. stop + 1]);
                s = s[stop + 2 ..];
            } else if (ctx.defs.get(token)) |definition| try ctx.lex(definition, depth + 1, tokens) else try tokens.append(ctx.a, token);
        }
    }
    fn emit(ctx: *Context, input: Str, id: usize) !?usize {
        var tokens: std.ArrayList(Str) = .empty;
        try ctx.lex(input, 0, &tokens);
        if (tokens.items.len == 0) return null;
        var parser = Parser{ .ctx = ctx, .tokens = tokens.items };
        @memset(parser.used[0 .. id + 1], true);
        const b = try parser.sequence(id, 0, "2", 1);
        if (parser.tokens.len > 0) return error.UnbalancedBraces;
        const up = rounded(b.height - b.base - 1.2);
        const down = rounded(b.base - 0.2);
        const w = ctx.out;
        if (up > 0.01 or down > 0.01) {
            try w.print(".ds {d} ", .{b.id});
            if (up > 0.01) try w.print("\\x'0-{d}m'", .{up});
            try w.print("\\*({d}", .{b.id});
            if (down > 0.01) try w.print("\\x'{d}m'", .{down});
            try w.writeByte('\n');
        }
        if (id == 11) {
            try w.print(".if {d}m>\\n(.v .ne {d}m\n.rn {d} 10\n", .{ rounded(b.height), rounded(b.height), b.id });
            if (!ctx.suppress) try w.writeAll("\\&\\*(10\n");
        }
        parser.release(b);
        return b.id;
    }
    fn inlineEnd(input: Str, delim: u8) !usize {
        var quoted = false;
        var i: usize = 0;
        while (i < input.len) : (i += 1) {
            if (input[i] == '\\' and i + 1 < input.len) {
                i += 1;
                continue;
            }
            if (!quoted and input[i] == delim) return i;
            if (input[i] == '"') quoted = !quoted;
        }
        return error.UnclosedEquation;
    }
    fn process(ctx: *Context, file: Str, input: Str) !void {
        const w = ctx.out;
        try w.print(".lf 1 {s}\n", .{file});
        var lines = std.mem.splitScalar(u8, input, '\n');
        var n: usize = 0;
        while (lines.next()) |line| {
            if (lines.index == null and line.len == 0) break;
            n += 1;
            if (starts(line, ".EQ")) {
                try w.print("{s}\n", .{line});
                var expression = Io.Writer.Allocating.init(ctx.a);
                while (lines.next()) |part| {
                    n += 1;
                    if (starts(part, ".EN")) {
                        _ = try ctx.emit(expression.written(), 11);
                        try w.print("{s}\n.lf {d}\n", .{ part, n + 1 });
                        break;
                    }
                    try expression.writer.print("{s}\n", .{part});
                } else return error.MissingEquationEnd;
            } else if (ctx.delim.len == 2 and has(line, ctx.delim[0])) {
                try w.writeAll(".rm 11 \n");
                var rest = line;
                while (std.mem.findScalar(u8, rest, ctx.delim[0])) |i| {
                    if (i != 0) try w.print(".as 11 \"{s}\n", .{rest[0..i]});
                    rest = rest[i + 1 ..];
                    const stop = try inlineEnd(rest, ctx.delim[1]);
                    if (try ctx.emit(rest[0..stop], 12)) |box| try w.print(".as 11 \\*({d}\n.lf {d}\n", .{ box, n });
                    rest = rest[stop + 1 ..];
                    if (ctx.delim.len != 2) break;
                }
                if (rest.len > 0) try w.print(".as 11 \"{s}\n", .{rest});
                try w.print("\\*(11\n.lf {d}\n", .{n + 1});
            } else {
                if (starts(line, ".lf ")) {
                    var fields = std.mem.tokenizeAny(u8, line[4..], " \t");
                    if (fields.next()) |num| n = std.fmt.parseInt(usize, num, 10) catch n;
                }
                try w.print("{s}\n", .{line});
            }
        }
    }
};
pub fn manual(a: Allocator, input: Str) !Str {
    if (!starts(input, ".EQ") and std.mem.find(u8, input, "\n.EQ") == null) return input;
    var generated = Io.Writer.Allocating.init(a);
    var ctx = Context{ .a = a, .out = &generated.writer };
    try ctx.process("-", input);
    return generated.written();
}

pub fn run(io: Io, alloc: Allocator, argv: []const [:0]const u8, out: *Io.Writer) !u8 {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var ctx = Context{ .a = a, .out = out };
    var args = argv;
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        const arg = args[0];
        args = args[1..];
        switch (arg[1]) {
            'e' => ctx.suppress = true,
            'd' => {
                if (arg.len != 4) return error.Usage;
                ctx.delim = arg[2..4];
            },
            'T' => {},
            else => return error.Usage,
        }
    }
    const paths: []const [:0]const u8 = if (args.len == 0) &.{"-"} else args;
    for (paths) |path| {
        const input = if (eq(path, "-")) blk: {
            var buf: [8192]u8 = undefined;
            var reader = Io.File.stdin().readerStreaming(io, &buf);
            break :blk try reader.interface.allocRemaining(a, .unlimited);
        } else try Io.Dir.cwd().readFileAlloc(io, path, a, .unlimited);
        try ctx.process(path, input);
    }
    return 0;
}
test "equation operators, definitions and recursion limit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var w = Io.Writer.Allocating.init(a);
    var ctx = Context{ .a = a, .out = &w.writer };
    try ctx.process("-", ".EQ\ndefine halfx / x over 2 /\nhalfx + y sup 3\n.EN\n");
    try std.testing.expect(std.mem.find(u8, w.written(), ".nr 13 \\n(11") != null);
    try std.testing.expectError(error.DefinitionTooDeep, ctx.emit("define xx /xx/ xx", 11));
}

test "inline delimiters inside quoted font text" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const source = ".EQ\ndelim $$\n.EN\n$font L \"$$\" )$.\n";
    const result = try manual(arena.allocator(), source);
    try std.testing.expect(std.mem.find(u8, result, ".ds 12 \"\\fL$$\\fP\n") != null);
}
test "matrix columns require equal row counts and bounded registers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var w = Io.Writer.Allocating.init(a);
    var ctx = Context{ .a = a, .out = &w.writer };
    try std.testing.expectError(error.UnequalRows, ctx.emit("matrix { col { x above y } col { z } }", 11));
    var data = Io.Writer.Allocating.init(a);
    try data.writer.writeAll("pile {x");
    for (0..100) |_| try data.writer.writeAll(" above y");
    try data.writer.writeAll("}");
    try std.testing.expectError(error.ExpressionTooDeep, ctx.emit(data.written(), 11));
}
