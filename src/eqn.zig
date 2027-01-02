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
// tuning.c installs these as ordinary definitions. They are visible
// to ifdef and can be replaced even when the operator itself is built in.
const glyphs = [_]struct { Str, Str }{
    .{ "vec_def", "\\f1\\v'-.5m'\\s-3\\(->\\s0\\v'.5m'\\fP" },
    .{ "dyad_def", "\\f1\\v'-.5m'\\s-3\\z\\(<-\\|\\(->\\s0\\v'.5m'\\fP" },
    .{ "hat_def", "\\f1\\v'-.05m'\\s+1^\\s0\\v'.05m'\\fP" },
    .{ "tilde_def", "\\f1\\v'-.05m'\\s+1~\\s0\\v'.05m'\\fP" },
    .{ "dot_def", "\\f1\\v'-.67m'.\\v'.67m'\\fP" },
    .{ "dotdot_def", "\\f1\\v'-.67m'..\\v'.67m'\\fP" },
    .{ "utilde_def", "\\f1\\v'1.0m'\\s+2~\\s-2\\v'-1.0m'\\fP" },
    .{ "sum_def", "\\|\\v'.3m'\\s+5\\(*S\\s-5\\v'-.3m'\\|" },
    .{ "prod_def", "\\|\\v'.3m'\\s+5\\(*P\\s-5\\v'-.3m'\\|" },
    .{ "union_def", "\\|\\v'.3m'\\s+5\\(cu\\s-5\\v'-.3m'\\|" },
    .{ "inter_def", "\\|\\v'.3m'\\s+5\\(ca\\s-5\\v'-.3m'\\|" },
    .{ "int_def", "\\v'.1m'\\s+4\\(is\\s-4\\v'-.1m'" },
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
// Debug uses printf %g without the tiny-motion suppression used by REL.
const DebugNumber = struct {
    value: f64,
    pub fn format(n: DebugNumber, out: *Io.Writer) !void {
        var buf: [600]u8 = undefined;
        if (std.math.signbit(n.value)) try out.writeByte('-');
        const fmt = @import("floatfmt.zig").Format{ .printf = true };
        try out.writeAll(fmt.render(&buf, @abs(n.value)) catch return error.WriteFailed);
    }
};
fn debugNumber(value: f64) DebugNumber {
    return .{ .value = value };
}
fn rounded(n: f64) f64 {
    if (!std.math.isFinite(n)) return n;
    // eqn emits six significant digits for troff dimensions.
    if (@abs(n) < 0.0000005) return 0;
    var factor: f64 = 1000000;
    while (@abs(n) * factor >= 1000000) factor /= 10;
    while (@abs(n) * factor < 100000) factor *= 10;
    return @round(n * factor) / factor;
}
// REL converts global ems to the local point size and suppresses
// insignificant movements, including negative zero.
fn relative(distance: f64, scale: f64) f64 {
    const value = distance / scale;
    return if (@abs(value) <= 0.001) 0 else rounded(value);
}

const Box = struct {
    id: usize,
    height: f64,
    base: f64 = 0,
    left: u8 = 0,
    right: u8 = 0,
    right_italic: bool = false,
    fn combine(b: *Box, r: Box, ctx: *Context, lineup: bool) !void {
        const base = @max(b.base, r.base);
        b.height = base + @max(b.height - b.base, r.height - r.base);
        b.base = base;
        try ctx.trace("S{d} <- {d} {d}; b={f}, h={f}", .{ b.id, b.id, r.id, debugNumber(b.base), debugNumber(b.height) });
        if (lineup) try ctx.out.print(".nr {d} \\w'\\*({d}{s}'\n.ds {d} \\h'|\\n(09u-\\n({d}u'\\*({d}\n", .{ b.id, b.id, pad(spacing[b.right][r.left]), b.id, b.id, b.id });
        try ctx.out.print(".as {d} \"{s}\\*({d}\n", .{ b.id, pad(spacing[b.right][r.left]), r.id });
        b.right = r.right;
        b.right_italic = r.right_italic;
    }
    const Accent = enum { vec, dyad, hat, tilde, dot, dotdot, utilde, bar, highbar, lowbar, under };

    fn measured(p: *Parser, id: usize, scale: f64) !void {
        try p.ctx.out.print(".nr {d} 0\\w'{s}\\*({d}'\n", .{ id, try p.dps(1, scale), id });
    }
    fn accent(b: *Box, kind: Accent, scale: f64, p: *Parser) !void {
        const ctx = p.ctx;
        const w = ctx.out;
        const mark = try p.reserve();
        defer p.ctx.used[mark] = false;
        const offset = try p.reserve();
        defer p.ctx.used[offset] = false;
        try measured(p, b.id, scale);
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
                const key = try std.fmt.allocPrint(ctx.a, "{s}_def", .{@tagName(kind)});
                try w.print("{s}\n", .{ctx.glyph_defs.get(key).?});
            },
        }
        if (kind == .under or kind == .utilde) {
            try w.print(".nr {d} 0\n.nr 10 0-{s}{d}m\n.if \\n(ct%2=1 .nr 10 0\\n(10-{s}m\n", .{ offset, if (kind == .under) @as(Str, ".1m-") else "", rounded(b.base / scale), if (kind == .under) @as(Str, ".1") else "0.1" });
        } else b.height += 0.25 * scale;
        try measured(p, mark, scale);
        if (b.left != 2 and b.left != 8 and b.left != 9) try w.print(".nr {d} 0\n", .{offset});
        try w.print(".as {d} \\h'-\\n({d}u-\\n({d}u/2u+\\n({d}u'\\v'0-\\n(10u'\\*({d}\\v'\\n(10u'\\h'-\\n({d}u+\\n({d}u/2u-\\n({d}u'\n", .{ b.id, b.id, mark, offset, mark, mark, b.id, offset });
        // Values assigned by the original yacc grammar.
        const code: u8 = switch (kind) {
            .dot => '0',
            .dotdot => '1',
            .hat => '2',
            .tilde => '3',
            .bar => '4',
            .lowbar => '5',
            .highbar => '6',
            .under => '7',
            .vec => '8',
            .dyad => '9',
            .utilde => ':',
        };
        try ctx.trace("diacrit: {c} over S{d}, lf={c}, rf={c}, h={f}, b={f}", .{ code, b.id, fontDigit(b.left), fontDigit(b.right), debugNumber(b.height), debugNumber(b.base) });
    }

    fn over(b: *Box, r: Box, p: *Parser, tmp: usize, scale: f64) !void {
        const w = p.ctx.out;
        try p.ctx.trace("S{d} <- {d} over {d}; b={f}, h={f}", .{ b.id, b.id, r.id, debugNumber(r.height - 0.3 * scale), debugNumber(b.height + r.height + 0.3 * scale) });
        try measured(p, b.id, scale);
        try measured(p, r.id, scale);
        try w.print(".nr {d} \\n({d}\n.if \\n({d}>\\n({d} .nr {d} \\n({d}\n.nr {d} \\n({d}+0.5m\n", .{ tmp, b.id, r.id, tmp, tmp, r.id, tmp, tmp });
        const gap = 0.3 * scale;
        const down = r.height - r.base - gap;
        const up = 2 * gap + b.base;
        try w.print(".ds {d} \\v'{d}m'\\h'\\n({d}u-\\n({d}u/2u'\\*({d}\\v'{d}m'\\\n", .{ b.id, relative(down, scale), tmp, r.id, r.id, relative(-down, scale) });
        try w.print("\\h'-\\n({d}u-\\n({d}u/2u'\\v'{d}m'\\*({d}\\v'{d}m'\\\n", .{ r.id, b.id, relative(-up, scale), b.id, relative(up, scale) });
        try w.print("\\h'-\\n({d}u-\\n({d}u/2u+0.1m'\\v'-0.3m'\\l'\\n({d}u-0.2m'\\h'0.1m'\\v'0.3m'\n", .{ tmp, b.id, tmp });
        b.base = r.height - gap;
        b.height += r.height + gap;
        b.right_italic = false;
    }
    fn paired(b: *Box, lower: Box, upper: Box, p: *Parser, scale: f64, small: f64) !void {
        const tmp = try p.reserve();
        defer p.ctx.used[tmp] = false;
        const w = p.ctx.out;
        const top = b.height - b.base;
        const available = (1 - p.ctx.supshift) * top;
        var subshift = p.ctx.subbase * scale;
        if (b.base > lower.base + subshift) subshift += b.base;
        const supshift = if (upper.height < available) -top + upper.height - upper.base - p.ctx.subbase * small else -p.ctx.supshift * top - upper.base;
        b.base = subshift + lower.base - b.base;
        b.height += b.base + @max(0, upper.height - available);
        try p.ctx.trace("S{d} <- {d} sub {d} sup {d}, ps={d}, subps={d}, h={f}, b={f}", .{ b.id, b.id, lower.id, upper.id, p.ps, p.points(small), debugNumber(b.height), debugNumber(b.base) });
        try w.print(".ds {d} \\^\\*({d}\n", .{ lower.id, lower.id });
        try measured(p, lower.id, small);
        try w.print(".ds {d} {s}\\*({d}\n", .{ upper.id, pad(if (b.right == 8) 4 else 1), upper.id });
        try measured(p, upper.id, small);
        try w.print(".nr {d} \\n({d}\n.if \\n({d}>\\n({d} .nr {d} \\n({d}\n", .{ tmp, upper.id, lower.id, tmp, tmp, lower.id });
        const shrink = try p.dps(scale, small);
        const grow = try p.dps(small, scale);
        try w.print(".as {d} {s}\\v'{d}m'\\*({d}\\v'{d}m'\\h'-\\n({d}u'\\\n", .{ b.id, shrink, relative(subshift, small), lower.id, relative(-subshift, small), lower.id });
        try w.print("\\v'{d}m'\\*({d}\\v'{d}m'\\h'-\\n({d}u+\\n({d}u'{s}\\^\n", .{ relative(supshift, small), upper.id, relative(-supshift, small), upper.id, tmp, grow });
        b.right = upper.right;
        if (lower.right_italic) b.right_italic = false;
    }
    fn shift(b: *Box, r: Box, sup: bool, p: *Parser, scale: f64, small: f64) !void {
        const w = p.ctx.out;
        const top = b.height - b.base;
        const rise = p.ctx.supshift * top;
        const dy = if (!sup) b.base + p.ctx.subbase * scale else if (rise + r.height < top) -top + r.height - r.base - p.ctx.subbase * small else -rise - r.base;
        const shrink = try p.dps(scale, small);
        const grow = try p.dps(small, scale);
        const gap = if (sup and b.right == 8) @as(u8, 4) else if (sup and !b.right_italic) @max(1, spacing[b.right][r.left]) else @max(2, spacing[b.right][r.left]);
        b.right_italic = false;
        if (sup) {
            b.height += @max(0, r.height - (1 - p.ctx.supshift) * top);
            b.right = r.right;
        } else {
            b.base = dy + r.base;
            b.height = @max(top + b.base, r.height);
            b.right = 0;
        }
        try p.ctx.trace("S{d} <- {d} shift {f} {d}; b={f}, h={f}, ps={d}, subps={d}", .{ b.id, b.id, debugNumber(dy), r.id, debugNumber(b.base), debugNumber(b.height), p.ps, p.points(small) });
        try w.print(".as {d} \\v'{d}m'{s}{s}\\*({d}{s}\\^\\v'{d}m'\n", .{ b.id, relative(dy, scale), shrink, pad(gap), r.id, grow, relative(-dy, scale) });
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
const conversion_check = 32;
fn text(p: *Parser, b: *Box, token: Str, font: Str) !void {
    const w = p.ctx.out;
    const scale = b.height;
    inline for (.{ "sum", "prod", "union", "inter" }) |op| {
        if (eq(token, op)) {
            b.height = p.scaled(p.points(scale) + 5) - 0.2 * scale;
            b.base = 0.3 * scale;
            const glyph = p.ctx.glyph_defs.get(op ++ "_def").?;
            try w.print(".ds {d} {s}\n", .{ b.id, glyph });
            return p.ctx.trace("S{d} <- {s}; h={f} b={f}", .{ b.id, glyph, debugNumber(b.height), debugNumber(b.base) });
        }
    }
    if (eq(token, "int")) {
        b.height = 1.15 * p.scaled(p.points(scale) + 4);
        b.base = 0.3 * scale;
        return w.print(".ds {d} {s}\n", .{ b.id, p.ctx.glyph_defs.get("int_def").? });
    }
    // Translations such as a vertical bar can expand a single input
    // byte into dozens of troff bytes. The original cs buffer is checked
    // before appending the final font restoration and newline.
    if (p.ctx.debug or token.len >= conversion_check) {
        var buf = Io.Writer.Allocating.init(p.ctx.a);
        try renderText(p, b, token, font, &buf.writer);
        const value = buf.written();
        if (token[0] != '"' and value.len > 1000 + 4)
            return p.fatalWord(try std.fmt.allocPrint(p.ctx.a, "converted token {s}... too long", .{token[0..@min(25, token.len)]}));
        const number: usize = switch (token[0]) {
            '"' => 57347,
            '~' => 57348,
            '^' => 57349,
            else => 57346,
        };
        try p.ctx.trace("{d}text: S{d} <- {s}; b=0,h={f},lf={c},rf={c},ps={d}", .{ number, b.id, value[0 .. value.len - 1], debugNumber(b.height), fontDigit(b.left), fontDigit(b.right), p.ps });
        return w.print(".ds {d} \"{s}", .{ b.id, value });
    }
    try w.print(".ds {d} \"", .{b.id});
    try renderText(p, b, token, font, w);
}
fn fontDigit(kind: u8) u8 {
    return if (kind == 2 or kind == 8 or kind == 9) '2' else '1';
}
fn renderText(p: *Parser, b: *Box, token: Str, font: Str, w: *Io.Writer) !void {
    if (starts(token, "\"")) {
        if (std.mem.find(u8, token, "\\f") != null) return w.print("{s}\n", .{token[1..]});
        return w.print("\\f{s}{s}\\fP\n", .{ p.ctx.quoted_font orelse font, token[1..] });
    }
    if (eq(token, "~")) return w.writeAll("\\ \n");
    if (eq(token, "^")) return w.writeAll("\\|\n");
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
        b.right_italic = kind == 2 or kind == 8 or kind == 9;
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
// eqn uses the system atoi, which reads a decimal prefix even when
// followed by a unit suffix or preceded by a leading zero.
fn decimal(arg: Str) i32 {
    return @bitCast(@as(u32, @truncate(@import("strtol.zig").signedDecimal(arg).value)));
}
fn sizePrefix(arg: Str) bool {
    return arg.len != 0 and (has("+-", arg[0]) or std.ascii.isDigit(arg[0]));
}
fn pointSize(arg: Str, current: i32) !i32 {
    if (arg.len == 0) return error.BadSize;
    const value: i64 = switch (arg[0]) {
        '+' => @as(i64, current) + decimal(arg[1..]),
        '-' => @as(i64, current) - decimal(arg[1..]),
        else => decimal(arg),
    };
    if (value < 1 or value > 99) return error.BadSize;
    return @intCast(value);
}

fn fontCode(a: Allocator, face: Str) !Str {
    if (eq(face, "R") or eq(face, "roman")) return "1";
    if (eq(face, "I") or eq(face, "italic")) return "2";
    if (eq(face, "B") or eq(face, "bold")) return "3";
    if (face.len == 1) return face;
    return std.mem.concat(a, u8, &.{ "(", face });
}

// globfont recognizes lower-case two-byte prefixes and stores at
// most two bytes of other face names. Local font operands are literal.
fn globalFontCode(a: Allocator, face: Str) !Str {
    if (starts(face, "ro")) return "1";
    if (starts(face, "it")) return "2";
    if (starts(face, "bo")) return "3";
    return fontCode(a, face[0..@min(face.len, 2)]);
}

// The C lexer writes .lf as soon as it switches files. Keep those
// requests in the token stream so they appear between box operations.
const Token = union(enum) {
    word: struct { text: Str, cursor: ?*const Cursor = null },
    request: Str,
    tune: struct { name: Str, value: Str },
    font: Str,
    size: Str,
    failed,
};

// input.c keeps a 200-byte error buffer shared by files and macros.
// At EOF in an included file, fgets leaves the accumulated input in
// place, so the context after the marker is that buffer.
const History = struct {
    data: [200]u8 = @splat(0),
    pos: usize = 0,

    fn add(h: *History, text_in: Str) void {
        var rest = text_in;
        while (rest.len != 0) {
            if (h.pos == h.data.len) h.pos = 0;
            const n = @min(rest.len, h.data.len - h.pos);
            @memcpy(h.data[h.pos..][0..n], rest[0..n]);
            rest = rest[n..];
            h.pos += n;
        }
    }

    fn consume(h: *History, pending: *Str, rest: Str) void {
        h.add(pending.*[0 .. pending.len - rest.len]);
        pending.* = rest;
    }

    fn report(h: *History, unread: Str, tail: Str, pushed: Str) void {
        if (h.pos == 0) return;
        const consumed = h.data[0..h.pos];
        const before = std.mem.trimEnd(u8, consumed, "\n");
        const first = if (std.mem.findScalarLast(u8, before, '\n')) |pos| pos + 1 else 0;
        const line = consumed[first..];
        const marker = std.mem.findLastAny(u8, line, " \t\n");
        // Without a preceding newline (first line or a wrapped
        // history), eprint emits a zero byte before the fragment.
        if (first == 0 and marker == null) {
            std.debug.print(" context is\n\t >>> \x00{s} <<< ", .{line});
        } else {
            const mark = marker orelse 0;
            std.debug.print(" context is\n\t{s}{s} >>> {s} <<< ", .{ if (first == 0) @as(Str, "\x00") else "", line[0..mark], line[mark..] });
        }
        std.debug.print("{s}", .{pushed});
        if (unread.len == 0 and tail.len == 0) {
            std.debug.print("{s}", .{std.mem.sliceTo(&h.data, 0)});
            return;
        }
        // fgets sees the rest of an inline equation and the text
        // following its closing delimiter as a single physical line.
        var left: usize = h.data.len - 1;
        for ([_]Str{ unread, tail }) |part| {
            const bytes = part[0..@min(left, part.len)];
            if (std.mem.findScalar(u8, bytes, '\n')) |i| {
                std.debug.print("{s}", .{bytes[0 .. i + 1]});
                return;
            }
            std.debug.print("{s}", .{bytes});
            left -= bytes.len;
        }
        if (tail.len != 0 and left != 0) std.debug.print("\n", .{});
    }
};

const Source = struct {
    file: Str = "-",
    line: usize = 0,
    tail: Str = "",
    nested: u8 = 0,
    // The diagnostic suffix comes from the pushback buffer and the
    // physical file, skipping unread text on the macro stack.
    physical: ?Str = null,
    caller_byte: ?u8 = null,
    pushed: [2 * max_depth]u8 = undefined,
    count: usize = 0,
    arg_depth: usize = 0,
    // A file EOF resumes getstr in the parent. A macro expansion,
    // in contrast, has its own terminating space.
    fragment: ?*Str = null,
    closing: ?*?usize = null,
    resumed_directive: bool = false,

    const max_depth = 24;
    fn advance(src: *Source, consumed: Str) void {
        if (src.physical == null) src.line += std.mem.countScalar(u8, consumed, '\n');
    }

    fn expansion(src: Source, consumed: Str, rest: Str) Source {
        var copy = src;
        copy.advance(consumed);
        if (copy.physical == null) {
            copy.physical = rest;
        } else if (rest.len != 0) {
            // An argument macro can end immediately before the next
            // character of its caller's expansion.
            copy.caller_byte = rest[0];
        }
        copy.fragment = null;
        copy.closing = null;
        return copy;
    }

    // getstr reads one byte ahead. A bare definition pushes a space
    // above that byte, even inside another expansion.
    fn lookahead(src: Source, rest: Str) !Source {
        var copy = src.expansion("", rest);
        if (copy.count + 2 > copy.pushed.len) return error.DefinitionTooDeep;
        if (copy.caller_byte) |ch| {
            copy.push(ch);
            copy.caller_byte = null;
        } else if (src.physical == null or copy.count == 0) {
            // A final identifier in an argument macro or ifdef body
            // can look ahead directly into the physical file.
            const file = copy.physical.?;
            if (file.len != 0) {
                copy.push(file[0]);
                copy.physical = file[1..];
                if (file[0] == '\n') copy.line += 1;
            }
        }
        return copy;
    }

    fn bare(src: Source, rest: Str) !Source {
        var copy = try src.lookahead(rest);
        copy.push(' ');
        return copy;
    }

    fn push(src: *Source, ch: u8) void {
        src.pushed[src.count] = ch;
        src.count += 1;
    }

    // cstr can finish reading the last field of a macro by taking its
    // delimiter from the caller's input.
    fn finishField(src: *Source, history: *History) void {
        const input = src.physical orelse return;
        if (src.caller_byte) |ch| {
            history.add(&.{ch});
        } else if (src.count != 0) {
            src.count -= 1;
            history.add(src.pushed[src.count..][0..1]);
        } else if (input.len != 0) {
            if (input[0] == '\n') src.line += 1;
            history.add(input[0..1]);
            src.physical = input[1..];
        }
    }

    fn report(src: *Source, history: *History, rest: Str) void {
        std.mem.reverse(u8, src.pushed[0..src.count]);
        history.report(src.physical orelse rest, src.tail, src.pushed[0..src.count]);
    }
};

// A token may outlive the macro or file that supplied it. Capture
// getstr's position before the parser starts consuming the token array.
const Cursor = struct {
    history: History,
    source: Source,

    fn capture(history: History, source: Source, rest: Str) !Cursor {
        var cursor = Cursor{ .history = history, .source = try source.lookahead(rest) };
        // unput backs up the history cursor but does not erase the
        // lookahead byte. It remains visible if fgets hits file EOF.
        if (cursor.source.count != 0) {
            const pos = history.pos % history.data.len;
            cursor.history.data[pos] = cursor.source.pushed[cursor.source.count - 1];
        }
        return cursor;
    }

    fn report(cursor: Cursor, program: Str, message: Str) void {
        var at = cursor;
        std.debug.print("{s}: {s} near {s}:{d}\n", .{ program, message, at.source.file, at.source.line + 1 });
        at.source.report(&at.history, "");
    }
};

const Parser = struct {
    absolute: bool,
    // gsize can reset the current point size even while reducing a
    // subscript. Restore scripts with the current delta, as in shift.c.
    ps: i32,
    size_depth: u8 = 0,
    font_depth: usize = 0,
    cursor: ?*const Cursor = null,
    ctx: *Context,
    tokens: []const Token,
    // Each active subexpression owns a two-digit troff string. A limit
    // expression needs a fourth string before releasing its operands.
    fn fatalWord(p: *Parser, message: Str) error{EquationFailed} {
        const at = if (p.cursor) |cursor| cursor.* else Cursor{ .history = p.ctx.history, .source = p.ctx.source };
        at.report(p.ctx.program, message);
        return error.EquationFailed;
    }

    fn points(p: *Parser, scale: f64) i32 {
        return @intFromFloat(@round(scale * @as(f64, @floatFromInt(p.ctx.base_points))));
    }
    fn scaled(p: *Parser, size: i32) f64 {
        return @as(f64, @floatFromInt(@max(size, p.ctx.min_points))) / @as(f64, @floatFromInt(p.ctx.base_points));
    }
    fn currentScale(p: *Parser) f64 {
        return p.scaled(p.ps);
    }
    fn endScript(p: *Parser) f64 {
        const small = p.currentScale();
        p.ps += p.ctx.delta;
        return small;
    }
    fn dps(p: *Parser, from: f64, to: f64) !Str {
        const n = p.points(to) - if (p.absolute) @as(i32, 0) else p.points(from);
        const sign: Str = if (p.absolute) "" else if (n < 0) "-" else "+";
        return std.fmt.allocPrint(p.ctx.a, "\\s{s}{s}{d}", .{ sign, if (@abs(n) >= 10) @as(Str, "(") else "", @abs(n) });
    }
    fn sized(p: *Parser, id: usize, level: u8, font: Str, scale: f64) !Box {
        const arg = try p.operand();
        const old = p.ps;
        defer p.ps = old;
        const valid = sizePrefix(arg);
        const value = if (valid) try pointSize(arg, old) else old;
        const w = p.ctx.out;
        p.size_depth += 1;
        defer p.size_depth -= 1;
        const reg = 99 - p.size_depth;
        const absolute = p.absolute;
        defer p.absolute = absolute;
        if (!valid) {
            p.absolute = false;
        } else if (!has("+-", arg[0])) {
            if (absolute) try w.print(".nr {d} {d}\n", .{ reg, old }) else try w.print(".nr {d} \\n(.s\n", .{reg});
            p.absolute = true;
        }
        p.ps = value;
        try p.ctx.trace("setsize {s}; ps = {d}", .{ arg, p.ps });
        const next = p.scaled(value);
        const b = try p.unit(id, level + 1, font, 4);
        try p.ctx.trace("S{d} <- \\s{d} {d} \\s{d}; b={f}, h={f}", .{ b.id, value, b.id, old, debugNumber(b.base), debugNumber(b.height) });
        if (p.absolute) {
            try w.print(".ds {d} \\s{s}{d}\\*({d}\\s\\n({d}\n", .{ b.id, if (value >= 40) @as(Str, "(") else "", value, b.id, reg });
        } else {
            try w.print(".ds {d} {s}\\*({d}{s}\n", .{ b.id, try p.dps(scale, next), b.id, try p.dps(next, scale) });
        }
        return b;
    }

    fn reserve(p: *Parser) !usize {
        return p.ctx.reserve();
    }

    fn release(p: *Parser, box: Box) void {
        p.ctx.used[box.id] = false;
        p.ctx.registers[box.id] = box;
    }

    const Column = struct {
        alignment: enum { left, center, right },
        gap: f64,
        cells: []Box,
        symbol: usize,

        fn parse(p: *Parser, word: Str, level: u8, font: Str, scale: f64) anyerror!Column {
            if (!isColumn(word)) return error.ExpectedColumn;
            const symbol: usize = switch (word[0]) {
                'l' => 57352,
                'r' => 57354,
                else => if (eq(word, "cpile") or eq(word, "ccol")) 57353 else 57355,
            };
            var sep_value: i32 = -999;
            var gap: f64 = if (eq(word, "pile") or eq(word, "col")) 0 else 0.4;
            if (!eq(try p.peek(), "{")) {
                sep_value = decimal(try p.operand());
                if (sep_value != -999) gap = @as(f64, @floatFromInt(sep_value)) / 100;
            }
            if (!eq(try p.take(), "{")) return error.MissingBrace;
            var cells: std.ArrayList(Box) = .empty;
            while (true) {
                if (eq(try p.peek(), "}") or eq(try p.peek(), "above")) {
                    if (p.tokens[0].word.cursor) |at| try p.ctx.syntaxWarning(at);
                    return error.ExpectedExpression;
                }
                try cells.append(p.ctx.a, try p.sequence(try p.reserve(), level + 1, font));
                const sep = try p.take();
                if (eq(sep, "}")) break;
                if (!eq(sep, "above")) return error.MissingBrace;
            }
            if (p.ctx.debug) {
                try p.ctx.out.print(".\t{d} column of", .{symbol});
                for (cells.items) |cell| try p.ctx.out.print(" S{d}", .{cell.id});
                try p.ctx.out.print(", rows={d}, sep={d}\n", .{ cells.items.len, sep_value });
            }
            return .{ .symbol = symbol, .alignment = switch (word[0]) {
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
            }
            const base = if (col.cells.len % 2 == 1) below + col.cells[mid].base else below - 0.5 * scale - col.gap;
            if (p.ctx.debug) {
                try w.print(".\tS{d} <- {d} pile of:", .{ id, col.symbol });
                for (col.cells) |cell| try w.print(" S{d}", .{cell.id});
                try w.print("; h={d} b={d}\n", .{ rounded(height), rounded(base) });
            }
            for (col.cells, 0..) |cell, i| {
                try Box.measured(p, cell.id, scale);
                if (i == 0) try w.print(".nr {d} \\n({d}\n", .{ id, cell.id }) else try w.print(".if \\n({d}>\\n({d} .nr {d} \\n({d}\n", .{ cell.id, id, id, cell.id });
            }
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
        const classes = p.ctx.registers[id];
        return .{ .id = id, .height = height, .base = base, .left = classes.left, .right = classes.right };
    }
    fn matrix(p: *Parser, level: u8, font: Str, scale: f64) anyerror!Box {
        if (!eq(try p.take(), "{")) return error.MissingBrace;
        var cols: std.ArrayList(Column) = .empty;
        while (!eq(try p.peek(), "}")) {
            const col = try Column.parse(p, try p.take(), level, font, scale);
            if (cols.items.len != 0 and col.cells.len != cols.items[0].cells.len) return error.UnequalRows;
            try cols.append(p.ctx.a, col);
        }
        _ = try p.take();
        if (cols.items.len == 0) return error.ExpectedColumn;
        for (cols.items) |col| try p.ctx.trace("colct={d}", .{col.cells.len});
        // Use a common baseline and height across each matrix row.
        for (0..cols.items[0].cells.len) |i| {
            var up: f64 = 0;
            var down: f64 = 0;
            for (cols.items) |col| {
                const cell = col.cells[i];
                up = @max(up, cell.height - cell.base);
                down = @max(down, cell.base);
            }
            try p.ctx.trace("row {d}: b={f}, hb={f}", .{ i + 1, debugNumber(down), debugNumber(up) });
            for (cols.items) |col| {
                col.cells[i].base = down;
                col.cells[i].height = up + down;
            }
        }
        const boxes = try p.ctx.a.alloc(Box, cols.items.len);
        for (cols.items, boxes) |col, *box| box.* = try col.render(p, scale);
        const id = try p.reserve();
        try p.ctx.trace("matrix S{d}: r={d}, c={d}, h={f}, b={f}", .{ id, cols.items[0].cells.len, cols.items.len, debugNumber(boxes[0].height), debugNumber(boxes[0].base) });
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
        try Box.measured(p, main.id, scale);
        try w.print(".nr {d} \\n({d}\n", .{ id, main.id });
        for ([2]?Box{ lower, upper }) |limit| if (limit) |b| {
            try Box.measured(p, b.id, small);
            try w.print(".if \\n({d}>\\n({d} .nr {d} \\n({d}\n", .{ b.id, id, id, b.id });
            result.height += b.height;
        };
        try w.print(".ds {d} ", .{id});
        const shrink = try p.dps(scale, small);
        const grow = try p.dps(small, scale);
        if (lower) |b| {
            result.base += b.height;
            const dy = rounded((b.height - b.base + main.base) / scale);
            try w.print("\\v'{d}m'\\h'\\n({d}u-\\n({d}u/2u'{s}\\*({d}{s}\\h'-\\n({d}u-\\n({d}u/2u'\\v'{d}m'\\\n", .{ dy, id, b.id, shrink, b.id, grow, id, b.id, -dy });
            p.release(b);
        }
        try w.print("\\h'\\n({d}u-\\n({d}u/2u'\\*({d}\\h'\\n({d}u-\\n({d}u/2u'\\\n", .{ id, main.id, main.id, id, main.id });
        p.release(main);
        if (upper) |b| {
            const dy = rounded((main.height - main.base + b.base) / scale);
            try w.print("\\v'{d}m'\\h'-\\n({d}u-\\n({d}u/2u'{s}\\*({d}{s}\\h'\\n({d}u-\\n({d}u/2u'\\v'{d}m'\\\n", .{ -dy, id, b.id, shrink, b.id, grow, id, b.id, dy });
            p.release(b);
        }
        try w.writeByte('\n');
        try p.ctx.trace("S{d} <- {d} from {d} to {d}; h={f} b={f}", .{ id, main.id, if (lower) |b| b.id else 0, if (upper) |b| b.id else 0, debugNumber(result.height), debugNumber(result.base) });
        return result;
    }
    fn peek(p: *Parser) !Str {
        while (p.tokens.len > 0) {
            switch (p.tokens[0]) {
                .word => |word| return word.text,
                .request => |text_request| try p.ctx.out.writeAll(text_request),
                .tune => |param| try p.ctx.tune(param.name, param.value),
                .font => |face| {
                    p.ctx.quoted_font = null;
                    p.ctx.global_font = try globalFontCode(p.ctx.a, face);
                },
                .size => |arg| {
                    const size = if (sizePrefix(arg)) try pointSize(arg, p.ctx.base_points) else p.ctx.base_points;
                    p.ctx.result = null;
                    if (arg.len != 0 and std.ascii.isDigit(arg[0])) {
                        p.ctx.absolute = true;
                        if (p.size_depth == 0) p.absolute = true;
                        try p.ctx.out.writeAll(".nr 99 \\n(.s\n");
                    }
                    p.ctx.base_points = size;
                    p.ps = size;
                    const divisor: i32 = if (size < 12 and !p.ctx.delta_set) 3 else if (size < 20) 4 else 5;
                    p.ctx.delta = @divTrunc(size, divisor);
                },
                .failed => {
                    const failure = p.ctx.failure.?;
                    failure.cursor.report(p.ctx.program, failure.message);
                    return error.EquationFailed;
                },
            }
            p.tokens = p.tokens[1..];
        }
        return "";
    }
    fn take(p: *Parser) !Str {
        const word = try p.peek();
        if (p.tokens.len == 0) return if (p.ctx.source.closing != null) error.MissingOperand else error.ExpectedExpression;
        p.cursor = p.tokens[0].word.cursor;
        p.tokens = p.tokens[1..];
        return word;
    }
    // eqn.y's text production returns the contents of both CONTIG
    // and QTEXT. The lexer keeps a leading quote to distinguish glyphs.
    fn operand(p: *Parser) !Str {
        const token = try p.take();
        return if (starts(token, "\"")) token[1..] else token;
    }
    fn delimiter(p: *Parser) !u8 {
        const token = try p.operand();
        return if (token.len == 0) 0 else token[0];
    }
    fn bracket(p: *Parser, delim: u8, left: bool, count: usize, middle: usize) !void {
        const w = p.ctx.out;
        if (p.ctx.min_points == 4) try w.writeAll("\\v'0.13m'");
        const edge: Str = if (left) "\\(l" else "\\(r";
        if ((delim == 0 or delim == 'n') and left) {
            // "left nothing" still applies the vertical device adjustment.
        } else if ((delim == 'c' or delim == 'f') and count == 1) {
            try w.print("{s}{c}", .{ edge, delim });
        } else {
            try w.writeAll("\\b'");
            if ((delim == '{' and left) or (delim == '}' and !left)) {
                try w.print("{s}t", .{edge});
                for (0..middle / 2) |_| try w.writeAll("\\(bv");
                try w.print("{s}k", .{edge});
                for (0..middle / 2) |_| try w.writeAll("\\(bv");
                try w.print("{s}b", .{edge});
            } else if (delim == 'c' or delim == 'f' or has(if (left) "([" else ")]", delim)) {
                const round = delim == '(' or delim == ')';
                if (delim == 'f') try w.writeAll("\\(bv") else try w.print("{s}{c}", .{ edge, if (round) @as(u8, 't') else 'c' });
                for (0..middle) |_| try w.writeAll("\\(bv");
                if (delim == 'c') try w.writeAll("\\(bv") else try w.print("{s}{c}", .{ edge, if (round) @as(u8, 'b') else 'f' });
            } else {
                try w.splatByteAll(delim, middle + 2);
            }
            try w.writeByte('\'');
        }
        if (p.ctx.min_points == 4) try w.writeAll("\\v'-0.13m'");
    }
    fn enclosed(p: *Parser, id: usize, level: u8, font: Str, scale: f64) !Box {
        const left = try p.delimiter();
        var b = try p.sequence(id, level + 1, font);
        const right = if (eq(try p.peek(), "right")) blk: {
            _ = try p.take();
            break :blk try p.delimiter();
        } else @as(u8, 0);
        const braces = left == '{' or right == '}';
        const n = @floor(b.height / scale + 0.99);
        if (!(n >= 0 and n <= 100000)) return error.ExpressionTooDeep;
        var count: usize = @intFromFloat(@max(n, 1));
        if (braces) count = @max(3, count | 1);
        const middle = count -| if (braces) @as(usize, 3) else 2;
        const shift = if (@abs(b.height / 2 - b.base) >= 0.5 * scale) rounded(0.4 + (b.base - b.height / 2) / scale) else 0;
        b.height = (@as(f64, @floatFromInt(count)) + 0.3) * scale;
        b.base = b.height / 2 - 0.4 * scale;
        const w = p.ctx.out;
        try w.print(".ds {d} \\^", .{b.id});
        try p.bracket(left, true, count, middle);
        if (shift != 0) try w.print("\\v'{d}m'", .{-shift});
        try w.print("\\*({d}", .{b.id});
        if (shift != 0) try w.print("\\v'{d}m'", .{shift});
        if (right != 0) try p.bracket(right, false, count, middle);
        try w.writeByte('\n');
        try p.ctx.trace("curly: h={f} b={f} n={d} v={d} l={c}, r={c}", .{ debugNumber(b.height), debugNumber(b.base), count, shift, left, right });
        return b;
    }
    fn script(p: *Parser, b: *Box, op: Str, level: u8, font: Str, integral: bool) anyerror!void {
        const w = p.ctx.out;
        _ = try p.take();
        p.ps -= p.ctx.delta;
        const sup = eq(op, "sup");
        const right = try p.unit(try p.reserve(), level + 1, font, if (sup) 2 else 3);
        const upper = if (!sup and eq(try p.peek(), "sup")) blk: {
            _ = try p.take();
            break :blk try p.unit(try p.reserve(), level + 1, font, 2);
        } else null;
        const small = p.endScript();
        if (integral) {
            if (!sup) try w.print(".ds {d} \\h'-0.4m'\\v'0.2m'\\*({d}\\v'-0.2m'\n", .{ right.id, right.id });
            if (if (sup) right else upper) |hi| try w.print(".ds {d} \\v'-0.1m'\\h'0.05m'\\*({d}\\v'0.1m'\n", .{ hi.id, hi.id });
        }
        if (upper) |hi| {
            try b.paired(right, hi, p, p.currentScale(), small);
            p.release(hi);
        } else try b.shift(right, sup, p, p.currentScale(), small);
        p.release(right);
    }
    // A postfix operator or a separator can end a box but cannot
    // start the next one. Quoted words retain their leading quote.
    fn needsBox(word: Str) bool {
        return eq(word, "}") or eq(word, "above") or eq(word, "right") or
            eq(word, "over") or eq(word, "sub") or eq(word, "sup") or
            eq(word, "from") or eq(word, "to") or std.meta.stringToEnum(Box.Accent, word) != null;
    }

    fn unit(p: *Parser, id: usize, level: u8, font: Str, prec: u8) anyerror!Box {
        if (level >= 64) return error.ExpressionTooDeep;
        const word = try p.take();
        const scale = p.currentScale();
        var b = Box{ .id = id, .height = scale };
        const w = p.ctx.out;
        if (needsBox(word) and p.cursor != null) {
            try p.ctx.syntaxWarning(p.cursor.?);
            return error.ExpectedExpression;
        }
        if (eq(word, "matrix") or isColumn(word)) {
            p.ctx.used[id] = false;
            if (eq(word, "matrix")) b = try p.matrix(level, font, scale) else {
                const col = try Column.parse(p, word, level, font, scale);
                b = try col.render(p, scale);
            }
        } else if (eq(word, "{")) {
            b = try p.sequence(id, level + 1, font);
            if (!eq(try p.take(), "}")) return error.MissingBrace;
        } else if (eq(word, "mark")) {
            // MARK box has no precedence in eqn.y. Shift operators
            // into that box before marking its final string register.
            b = try p.unit(id, level + 1, font, 0);
            p.ctx.markline = 1;
            try w.print(".ds {d} \\k(09\\*({d}\n", .{ b.id, b.id });
            try p.ctx.trace("mark {d}", .{b.id});
        } else if (eq(word, "lineup")) {
            p.ctx.markline = 2;
            b = p.ctx.registers[id];
            b.id = id;
            try w.print(".ds {d} \\h'|\\n(09u'\n", .{id});
            try p.ctx.trace("lineup 0", .{});
        } else if (eq(word, "left")) {
            b = try p.enclosed(id, level, font, scale);
        } else if (eq(word, "size")) {
            b = try p.sized(id, level, font, scale);
        } else if (eq(word, "fat")) {
            b = try p.unit(id, level + 1, font, 4);
            try w.print(".ds {d} \\*({d}\\h'-\\w'\\*({d}'u+0.05m'\\*({d}\n", .{ b.id, b.id, b.id, b.id });
        } else if (eq(word, "up") or eq(word, "down") or eq(word, "back") or eq(word, "fwd")) {
            const n = decimal(try p.operand());
            b = try p.unit(id, level + 1, font, 4);
            const distance = rounded(@as(f64, @floatFromInt(n)) * scale / 100);
            if (eq(word, "back") or eq(word, "fwd")) {
                try w.print(".ds {d} \\h'{s}{d}m'\\*({d}\n", .{ b.id, if (eq(word, "back")) @as(Str, "-") else "", distance, b.id });
            } else {
                // move.c prints the direction sign separately, including
                // when the amount itself is negative.
                const up = eq(word, "up");
                try w.print(".ds {d} \\v'{s}{d}m'\\*({d}\\v'{s}{d}m'\n", .{ b.id, if (up) "-" else "", distance, b.id, if (up) "" else "-", distance });
            }
            const dir: usize = if (eq(word, "up")) 57386 else if (eq(word, "down")) 57387 else if (eq(word, "back")) 57388 else 57389;
            try p.ctx.trace("move {d} dir {d} amt {d}; h={f} b={f}", .{ b.id, dir, distance, debugNumber(b.height), debugNumber(b.base) });
        } else if (eq(word, "sqrt")) {
            b = try p.unit(id, level + 1, font, 2);
            const ratio: f64 = if (p.ctx.min_points == 4) 1.05 else 0.95;
            const pts: f64 = @floatFromInt(p.points(scale));
            const nps = @max(pts, @floor(pts * ratio * b.height / scale + 0.99));
            const height: f64 = if (p.ctx.lower_radical) 1.2 else 1.15;
            b.height = height * nps / @as(f64, @floatFromInt(p.ctx.base_points));
            try p.ctx.trace("S{d} <- sqrt S{d};b={f}, h={f}, nps={d}", .{ b.id, b.id, debugNumber(b.base), debugNumber(b.height), nps });
            try w.print(".as {d} \\|\n", .{b.id});
            try Box.measured(p, b.id, scale);
            if (!p.ctx.radical) try w.writeAll(".af 10 01\n");
            p.ctx.radical = true;
            try w.print(".nr 10 {d:.3}u*\\n(.su/10\n", .{9.2 * b.height});
            try w.print(".ds {d} \\v'{d}m'\\s(\\n(10{s}\\(sr\\l'\\n({d}u\\(rn'{s}\\s0\\v'{d}m'\\h'-\\n({d}u'\\^\\*({d}\n", .{ b.id, rounded(b.base / scale), if (p.ctx.lower_radical) @as(Str, "\\v'-.2m'") else "", b.id, if (p.ctx.lower_radical) @as(Str, "\\v'.2m'") else "", rounded(-b.base / scale), b.id, b.id });
        } else if (eq(word, "font") or eq(word, "bold") or eq(word, "roman") or eq(word, "italic")) {
            const face = if (eq(word, "font")) try p.operand() else word;
            p.font_depth += 1;
            defer p.font_depth -= 1;
            if (p.font_depth >= 10) return p.fatalWord("font stack overflow (10)");
            const code = try fontCode(p.ctx.a, face);
            try p.ctx.trace("setfont {s} {c}", .{ std.mem.trimStart(u8, code, "("), if (code.len == 1 and has("123", code[0])) code[0] else @as(u8, '1') });
            const saved = p.ctx.quoted_font;
            p.ctx.quoted_font = null;
            defer p.ctx.quoted_font = saved;
            b = try p.unit(id, level + 1, code, 4);
        } else try text(p, &b, word, if (font.len == 0) p.ctx.global_font else font);
        if (eq(word, "int")) {
            // eqn.y gives an integral its own immediate scripts before
            // reducing it to a box. Later accents use ordinary scripts.
            const bound = try p.peek();
            if (eq(bound, "sub") or eq(bound, "sup")) try p.script(&b, bound, level, font, true);
            try p.ctx.trace("integral: S{d}; h={f} b={f}", .{ b.id, debugNumber(b.height), debugNumber(b.base) });
        }
        while (p.tokens.len > 0) {
            const op = try p.peek();
            if (std.meta.stringToEnum(Box.Accent, op)) |mark| {
                _ = try p.take();
                try b.accent(mark, p.currentScale(), p);
            } else if ((eq(op, "from") and prec <= 1) or (eq(op, "to") and prec < 1)) {
                // FROM and TO associate to the right. A TO immediately
                // following a lower limit pairs with its nearest FROM.
                _ = try p.take();
                p.ps -= p.ctx.delta;
                const lower = if (eq(op, "from")) try p.unit(try p.reserve(), level + 1, font, 1) else null;
                const more = lower != null and eq(try p.peek(), "to");
                if (more) _ = try p.take();
                const upper = if (lower == null or more) try p.unit(try p.reserve(), level + 1, font, 0) else null;
                const small = p.endScript();
                b = try p.limits(b, lower, upper, p.currentScale(), small);
            } else if (eq(op, "over") and prec < 2) {
                _ = try p.take();
                const right = try p.unit(try p.reserve(), level + 1, font, 2);
                const tmp = try p.reserve();
                try b.over(right, p, tmp, p.currentScale());
                p.ctx.used[tmp] = false;
                p.release(right);
            } else if ((eq(op, "sub") and prec <= 3) or (eq(op, "sup") and prec < 3)) {
                try p.script(&b, op, level, font, false);
            } else break;
        }
        return b;
    }
    fn sequence(p: *Parser, id: usize, level: u8, font: Str) anyerror!Box {
        var b = try p.unit(id, level, font, 0);
        while (p.tokens.len > 0 and !eq(try p.peek(), "}") and !eq(try p.peek(), "above") and !eq(try p.peek(), "right")) {
            const lineup = eq(try p.peek(), "lineup");
            if (lineup) _ = try p.take();
            const right = try p.unit(try p.reserve(), level, font, 0);
            if (lineup) {
                try p.ctx.trace("lineup 1", .{});
                p.ctx.markline = 2;
            }
            try b.combine(right, p.ctx, lineup);
            p.release(right);
        }
        return b;
    }
};
const Context = struct {
    io: Io,
    program: Str = "eqn",
    source: Source = .{},
    history: History = .{},
    used: [100]bool = @splat(false),
    registers: [100]Box = @splat(.{ .id = 0, .height = 0 }),
    markline: u8 = 0,
    space: ?Str = null,
    a: Allocator,
    out: *Io.Writer,
    base_points: i32 = 10,
    min_points: i32 = 4,
    lower_radical: bool = false,
    absolute: bool = false,
    delta: i32 = 3,
    delta_set: bool = false,
    global_font: Str = "2",
    quoted_font: ?Str = null,
    radical: bool = false,
    delim: Str = "",
    suppress: bool = false,
    debug: bool = false,
    font_arg: bool = false,
    size_arg: bool = false,
    failure: ?struct { cursor: Cursor, message: Str } = null,
    // yyparse clears eqnreg for an empty equation, but its error
    // production leaves the previous equation register and height.
    result: ?Box = null,
    recovery: ?struct { source: Source, message: Str } = null,
    defs: std.StringHashMapUnmanaged(Str) = .empty,
    // Macro expansion proceeds during lexing. Drawing uses the glyph
    // value current when the parser reaches each definition.
    glyph_defs: std.StringHashMapUnmanaged(Str) = .empty,
    device: Str = "post",
    expansion_left: usize = 0,
    subbase: f64 = 0.2,
    supshift: f64 = 0.4,

    fn trace(ctx: *Context, comptime fmt: Str, args: anytype) !void {
        if (ctx.debug) try ctx.out.print(".\t" ++ fmt ++ "\n", args);
    }
    fn lexTrace(ctx: *Context, tokens: *std.ArrayList(Token), comptime fmt: Str, args: anytype) !void {
        if (ctx.debug) try tokens.append(ctx.a, .{ .request = try std.fmt.allocPrint(ctx.a, fmt ++ "\n", args) });
    }
    fn tune(ctx: *Context, key: Str, body: Str) !void {
        // Numeric tuning names do not enter the macro table.
        const target = if (eq(key, "Subbase")) &ctx.subbase else if (eq(key, "Supshift")) &ctx.supshift else return ctx.glyph_defs.put(ctx.a, key, body);
        const arg = std.mem.trimStart(u8, body, " \t");
        var reader = Io.Reader.fixed(arg);
        const value = try @import("charstod.zig").read(&reader);
        const next = if (arg.len != 0 and has("+-", arg[0])) target.* + value else value;
        if (!std.math.isFinite(next)) return error.BadDefinition;
        target.* = next;
    }

    fn expand(ctx: *Context, body: Str, rest: *Str, tokens: *std.ArrayList(Token), frame: usize) !Str {
        var args: [20]Str = @splat("");
        var index: usize = 0;
        var start: usize = 1;
        var quoted = false;
        var nesting: usize = 0;
        for (rest.*[1..], 1..) |c, i| {
            if (c == '"') quoted = !quoted;
            if (quoted) continue;
            if (c == '(') nesting += 1;
            if (c != ')' and c != ',') continue;
            if (nesting != 0) {
                if (c == ')') nesting -= 1;
                continue;
            }
            if (index == args.len) return error.TooManyArguments;
            args[index] = rest.*[start..i];
            index += 1;
            start = i + 1;
            if (c == ')') {
                rest.* = rest.*[start..];
                break;
            }
        } else return error.UnclosedArguments;
        if (ctx.debug) for (args[0..index], 1..) |arg, i| try ctx.lexTrace(tokens, "arg {d}.{d} = <{s}>", .{ frame, i, arg });
        var expanded: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i < body.len) {
            const offset = i;
            i += 1;
            var part = body[offset..i];
            if (body[offset] == '$' and i < body.len and std.ascii.isDigit(body[i])) {
                while (i < body.len and std.ascii.isDigit(body[i])) i += 1;
                const n = std.fmt.parseInt(usize, body[offset + 1 .. i], 10) catch 0;
                part = if (n >= 1 and n <= args.len) args[n - 1] else "";
            }
            if (expanded.items.len + part.len > ctx.expansion_left) return error.DefinitionTooDeep;
            try expanded.appendSlice(ctx.a, part);
        }
        return expanded.items;
    }
    // Keep lexer errors in token order. An earlier parser failure
    // prevents later diagnostics from reaching the output.
    fn deferFailure(ctx: *Context, source: Source, rest: Str, message: Str) error{EquationFailed} {
        var at = source;
        if (at.physical == null) at.physical = rest;
        ctx.failure = .{ .cursor = .{ .history = ctx.history, .source = at }, .message = message };
        return error.EquationFailed;
    }
    fn fatalInput(ctx: *Context, source: Source, pending: *Str, start: Str, rest: Str, end: enum { token, field, eof }, comptime fmt: Str, args: anytype) error{ EquationFailed, OutOfMemory } {
        var at = source;
        at.advance(start[0 .. start.len - rest.len]);
        ctx.history.consume(pending, rest);
        switch (end) {
            .token => {},
            .field => at.finishField(&ctx.history),
            .eof => ctx.history.add("\xff"),
        }
        return ctx.deferFailure(at, rest, try std.fmt.allocPrint(ctx.a, fmt, args));
    }

    // Once getstr or the quoted string loop has started, EOF is a
    // byte, not a delimiter. Account for the remaining reads up to the
    // token limit in one operation, including the wrapped error history.
    fn tokenEof(ctx: *Context, source: Source, pending: *Str, start: Str, value: Str, limit: usize, quoted: bool) error{ EquationFailed, OutOfMemory } {
        var at = source;
        at.advance(start);
        ctx.history.consume(pending, "");
        const eof: [1000]u8 = @splat(0xff);
        // An escape reads two input bytes in one getstr iteration.
        var count: usize = 0;
        var i: usize = 0;
        while (i < value.len) : (i += 1) {
            if (!quoted and value[i] == '\\') i += 1;
            count += 1;
        }
        if (i > value.len) ctx.history.add("\xff");
        ctx.history.add(eof[count..limit]);
        var sample: [20]u8 = @splat(0xff);
        const n = @min(value.len, sample.len);
        @memcpy(sample[0..n], value[0..n]);
        const kind: Str = if (quoted) "quoted string" else "token";
        return ctx.deferFailure(at, "", try std.fmt.allocPrint(ctx.a, "{s} {s}... too long", .{ kind, &sample }));
    }

    // cstr reads a delimiter and then the first character before
    // checking EOF. An unquoted field stores that first EOF as data.
    fn emptyField(ctx: *Context, source: Source, pending: *Str, start: Str, quoted: bool) error{ EquationFailed, OutOfMemory } {
        ctx.history.consume(pending, "");
        ctx.history.add("\xff");
        return ctx.unexpectedEnd(source, pending, start, if (quoted) "" else "\xff");
    }

    fn unexpectedEnd(ctx: *Context, source: Source, pending: *Str, start: Str, value: Str) error{ EquationFailed, OutOfMemory } {
        return ctx.fatalInput(source, pending, start, "", .eof, "Unexpected end of input at {s}", .{value[0..@min(20, value.len)]});
    }

    fn include(ctx: *Context, source: Source, pending: *Str, rest: *Str, depth: u8, tokens: *std.ArrayList(Token)) !Str {
        var parent = source;
        const argument = rest.*;
        const name_start = std.mem.trimStart(u8, argument, " \t");
        const quoted = starts(name_start, "\"");
        const start = @as(usize, @intFromBool(quoted));
        const value = name_start[start..];
        const limit = wordLimit("include");
        const delimiter: Str = if (quoted) "\"" else " \t\n";
        const n = std.mem.findAny(u8, value[0..@min(value.len, limit)], delimiter) orelse @min(value.len, limit);
        const end = start + n;
        const name = value[0..n];
        // cstr stops at sizeof(name), leaving no room for a terminator.
        // Report only the bytes actually read into the name buffer.
        if (n == limit) return ctx.fatalInput(source, pending, argument, value[n..], .token, "can't open file {s}???: {s}\n", .{ name, @import("metadata.zig").errorText(error.FileNotFound) });
        if (quoted and n == value.len) return ctx.unexpectedEnd(source, pending, argument, value);
        if (!quoted and end == name_start.len and source.closing != null) {
            if (name.len == 0) return ctx.emptyField(source, pending, argument, false);
            return ctx.unexpectedEnd(source, pending, argument, name);
        }
        // cstr consumes the closing quote or a single whitespace byte.
        rest.* = name_start[@min(end + 1, name_start.len)..];
        parent.advance(argument[0 .. argument.len - rest.len]);
        ctx.history.consume(pending, rest.*);
        if (parent.nested >= 9) return error.IncludeTooDeep;
        const contents = (if (name.len == 0) error.FileNotFound else Io.Dir.cwd().readFileAlloc(ctx.io, name, ctx.a, .limited(ctx.expansion_left))) catch |err| {
            if (err == error.FileTooBig) return error.DefinitionTooDeep;
            if (err == error.OutOfMemory) return err;
            if (!quoted and end == name_start.len) parent.finishField(&ctx.history);
            const message = try std.fmt.allocPrint(ctx.a, "can't open file {s}???: {s}\n", .{ name, @import("metadata.zig").errorText(err) });
            return ctx.deferFailure(parent, rest.*, message);
        };
        try tokens.append(ctx.a, .{ .request = try std.fmt.allocPrint(ctx.a, ".lf 1 {s}\n", .{name}) });
        var fragment: Str = "";
        var included = Source{ .file = name, .nested = parent.nested + 1, .fragment = &fragment, .pushed = parent.pushed, .count = parent.count };
        var remaining: Str = contents;
        while (true) {
            ctx.lex(remaining, depth + 1, tokens, included) catch |err| {
                if (err != error.SizeWarning) return err;
                // yylex ignores .EN in an included file. Consume the
                // diagnostic line there and keep parsing its next line.
                const warning = ctx.recovery.?;
                const cursor = Cursor{ .history = ctx.history, .source = warning.source };
                cursor.report(ctx.program, warning.message);
                ctx.recovery = null;
                try ctx.lexTrace(tokens, ".\tlex token = |.EN|", .{});
                const offset = ctx.recoverLine(remaining, warning.source, &included.line);
                if (offset == 0) break;
                remaining = remaining[offset..];
                continue;
            };
            break;
        }
        try tokens.append(ctx.a, .{ .request = try std.fmt.allocPrint(ctx.a, ".lf {d} {s}\n", .{ parent.line, parent.file }) });
        return fragment;
    }

    fn wordLimit(word: Str) usize {
        if (eq(word, "gsize") or eq(word, "gfont")) return 20;
        if (eq(word, "ifdef") or eq(word, "include")) return 100;
        return 1000;
    }

    fn fieldEnd(args: Str, delimiters: Str, limit: usize) ?usize {
        if (std.mem.findAny(u8, args[0..@min(args.len, limit)], delimiters)) |end| return end + 1;
        return if (args.len >= limit) limit else null;
    }

    // Both getstr and cstr can fail before reaching the delimiter.
    // In that case the lexer must diagnose the error in the current
    // file, without first returning to the parent and emitting .lf.
    fn directiveEnd(word: Str, rest: Str) ?usize {
        const white = " \t\n";
        var args = std.mem.trimStart(u8, rest, white);
        if (eq(word, "define") or eq(word, "tdefine") or eq(word, "ndefine") or eq(word, "ifdef")) {
            const limit = wordLimit(word);
            const n = std.mem.findAny(u8, args[0..@min(args.len, limit)], white) orelse
                return if (args.len >= limit) rest.len - args.len + limit else null;
            args = std.mem.trimStart(u8, args[n..], " \t");
            if (args.len == 0) return null;
            return rest.len - args.len + 1 + (fieldEnd(args[1..], args[0..1], 1000) orelse return null);
        }
        if (eq(word, "include") or eq(word, "delim")) args = std.mem.trimStart(u8, rest, " \t");
        if (eq(word, "include") and starts(args, "\""))
            return rest.len - args.len + 1 + (fieldEnd(args[1..], "\"", wordLimit(word)) orelse return null);
        if (eq(word, "gsize") or eq(word, "gfont") or eq(word, "space") or eq(word, "delim") or eq(word, "include"))
            return rest.len - args.len + (fieldEnd(args, white, wordLimit(word)) orelse return null);
        return 0;
    }

    fn syntaxWarning(ctx: *Context, at: *const Cursor) !void {
        ctx.history = at.history;
        ctx.recovery = .{ .source = at.source, .message = "syntax error" };
        // eprint injects .EN for the parser to consume after recovery.
        try ctx.trace("lex token = |.EN|", .{});
    }

    // A size warning calls eprint while the argument is current. It
    // consumes the physical line and pushes a safety .EN, so later
    // directives on that line must never reach the lexer.
    fn sizeWarning(ctx: *Context, source: Source, pending: *Str, start: Str, rest: Str, arg: Str, global: bool, quoted: bool) !void {
        ctx.size_arg = false;
        var at = source;
        at.advance(start[0 .. start.len - rest.len]);
        ctx.history.consume(pending, rest);
        if (quoted) {
            if (at.physical == null) at.physical = rest;
        } else {
            const cursor = try Cursor.capture(ctx.history, at, rest);
            ctx.history = cursor.history;
            at = cursor.source;
        }
        ctx.recovery = .{ .source = at, .message = try std.fmt.allocPrint(ctx.a, "illegal {s}size {s} ignored", .{ if (global) "g" else "", arg }) };
        return error.SizeWarning;
    }

    fn lex(ctx: *Context, input: Str, depth: u8, tokens: *std.ArrayList(Token), origin: Source) anyerror!void {
        if (depth > Source.max_depth or tokens.items.len > 100000) return error.DefinitionTooDeep;
        if (depth > 0) {
            if (input.len >= ctx.expansion_left) return error.DefinitionTooDeep;
            ctx.expansion_left -= input.len + 1;
        }
        var source = origin;
        var pending = input;
        var s = input;
        var carry: Str = "";
        while (s.len > 0 or carry.len > 0) {
            const start = s;
            defer source.advance(start[0 .. start.len - s.len]);
            const prefix = carry;
            carry = "";
            if (std.mem.findAny(u8, prefix, " \t\n")) |split| {
                const name = prefix[0..split];
                if (directiveEnd(name, prefix[split..]) == null) {
                    // Limit copying to the directive. Whitespace between
                    // its fields has no token limit, so grow on demand.
                    var joined: std.ArrayList(u8) = .empty;
                    try joined.appendSlice(ctx.a, prefix);
                    var end: ?usize = null;
                    var len: usize = 0;
                    while (len < s.len) {
                        const next = @min(s.len, @max(256, len * 2));
                        if (next >= ctx.expansion_left) return error.DefinitionTooDeep;
                        try joined.appendSlice(ctx.a, s[len..next]);
                        len = next;
                        end = directiveEnd(name, joined.items[split..]);
                        if (end != null) break;
                    }
                    ctx.history.consume(&pending, s);
                    if (end == null and source.fragment != null) {
                        source.fragment.?.* = joined.items;
                        return;
                    }
                    const total = if (end) |n| split + n else joined.items.len;
                    const consumed = total - prefix.len;
                    var resume_at = source;
                    // Count only physical bytes from this file. The
                    // included prefix can itself contain newlines.
                    resume_at.advance(s[0..consumed]);
                    if (resume_at.physical == null) resume_at.physical = s[consumed..];
                    if (end != null) {
                        resume_at.fragment = &carry;
                        resume_at.closing = null;
                    }
                    resume_at.resumed_directive = true;
                    try ctx.lex(joined.items[0..total], depth + 1, tokens, resume_at);
                    s = s[consumed..];
                    pending = s;
                    continue;
                }
            }
            const first = if (prefix.len > 0) prefix[0] else s[0];
            if (has(" \t\n", first)) {
                s = s[1..];
                continue;
            }
            if (has("{}~^", first)) {
                ctx.size_arg = false;
                var cursor: ?*Cursor = null;
                if (first == '}' and source.closing != null) {
                    // Braces are single-character tokens without getstr's
                    // extra byte of lookahead.
                    ctx.history.consume(&pending, s[1..]);
                    const at = try ctx.a.create(Cursor);
                    at.* = .{ .history = ctx.history, .source = source.expansion("", s[1..]) };
                    cursor = at;
                }
                try tokens.append(ctx.a, .{ .word = .{ .text = s[0..1], .cursor = cursor } });
                s = s[1..];
                continue;
            }
            if (first == '"') {
                // Inside quoted text eqn removes only a backslash
                // protecting a literal quote, preserving troff escapes.
                const raw = if (prefix.len == 0) s else try std.mem.concat(ctx.a, u8, &.{ prefix, s });
                var value = Io.Writer.Allocating.init(ctx.a);
                var chunk: usize = 0;
                var i: usize = 1;
                while (i < raw.len and raw[i] != '"') : (i += 1) {
                    if (raw[i] == '\n' and source.closing != null) break;
                    if (raw[i] == '\\' and i + 1 < raw.len) {
                        if (raw[i + 1] == '"') {
                            try value.writer.writeAll(raw[chunk..i]);
                            chunk = i + 1;
                        }
                        i += 1;
                    }
                }
                if (value.written().len + i - chunk > 1000)
                    return ctx.fatalInput(source, &pending, start, s[1001 -| prefix.len..], .token, "quoted string {s}... too long", .{raw[1..21]});
                if (i == raw.len and source.fragment != null) {
                    source.fragment.?.* = raw;
                    break;
                }
                if (chunk != 0) try value.writer.writeAll(raw[chunk..i]);
                const quoted = if (chunk == 0) raw[0..i] else value.written();
                if (i == raw.len and source.closing != null)
                    return ctx.tokenEof(source, &pending, start, quoted[1..], 1000, true);
                try tokens.append(ctx.a, .{ .word = .{ .text = quoted } });
                s = s[@min(i + 1, raw.len) - prefix.len ..];
                if (ctx.size_arg and !sizePrefix(quoted[1..]) and i < raw.len and raw[i] == '"')
                    return ctx.sizeWarning(source, &pending, start, s, quoted[1..], false, true);
                ctx.size_arg = false;
                if (source.closing != null and raw[i] == '\n') {
                    ctx.history.consume(&pending, s);
                    var at = source;
                    at.advance(start[0 .. start.len - s.len]);
                    at.physical = s;
                    ctx.recovery = .{ .source = at, .message = try std.fmt.allocPrint(ctx.a, "missing \" in {s}", .{quoted[1..@min(21, quoted.len)]}) };
                    return;
                }
                continue;
            }
            const end = std.mem.findAny(u8, s, "{}~^\t \n\"") orelse s.len;
            const token = if (prefix.len == 0) s[0..end] else try std.mem.concat(ctx.a, u8, &.{ prefix, s[0..end] });
            if (std.mem.findScalar(u8, token, '(')) |open| {
                if (ctx.defs.get(token[0..open])) |body| {
                    var args = if (open < prefix.len) try std.mem.concat(ctx.a, u8, &.{ prefix[open..], s }) else s[open - prefix.len ..];
                    if (open >= prefix.len) try ctx.lexTrace(tokens, ".\tlex token = |{s}|", .{token[0..open]});
                    const expanded = ctx.expand(body, &args, tokens, source.arg_depth + 1) catch |err| {
                        if (err == error.UnclosedArguments and source.closing != null)
                            return ctx.fatalInput(source, &pending, start, "", .eof, "end of file in getarg!\n", .{});
                        if (err != error.UnclosedArguments or source.fragment == null) return err;
                        source.fragment.?.* = if (prefix.len == 0) s else try std.mem.concat(ctx.a, u8, &.{ prefix, s });
                        break;
                    };
                    s = s[s.len - args.len ..];
                    ctx.history.consume(&pending, s);
                    var macro = source.expansion(start[0 .. start.len - s.len], s);
                    macro.arg_depth += 1;
                    try ctx.lex(expanded, depth + 1, tokens, macro);
                    continue;
                }
            }
            if (token.len >= 1000)
                return ctx.fatalInput(source, &pending, start, s[1000 -| prefix.len..], .token, "token {s}... too long", .{token[0..20]});
            s = s[end..];
            // getstr reads one delimiter past each ordinary word. Defer
            // lookup and parser actions until that byte is available,
            // after the include's restoring .lf request.
            if (s.len == 0) {
                if (source.fragment) |tail| {
                    tail.* = token;
                    break;
                }
                if (source.closing != null) return ctx.tokenEof(source, &pending, start, token, 1000, false);
            }
            // The keyword has already been traced when cstr continues
            // a directive after an include returns to the parent.
            if (!source.resumed_directive) try ctx.lexTrace(tokens, ".\tlex token = |{s}|", .{token});
            source.resumed_directive = false;
            if (source.fragment) |tail| {
                if (directiveEnd(token, s) == null) {
                    tail.* = if (prefix.len == 0) start else try std.mem.concat(ctx.a, u8, &.{ prefix, start });
                    ctx.history.consume(&pending, start);
                    return;
                }
            }
            if (source.closing != null and eq(token, ".EN") and !ctx.defs.contains(token)) {
                source.closing.?.* = input.len - s.len;
                ctx.history.consume(&pending, s);
                return;
            }
            if (eq(token, "include") and !ctx.defs.contains(token)) {
                carry = try ctx.include(source, &pending, &s, depth, tokens);
            } else if (eq(token, ".EQ") or (source.nested != 0 and eq(token, ".EN"))) {
                continue;
            } else if (eq(token, "gsize") or eq(token, "gfont") or eq(token, "space")) {
                const global_size = eq(token, "gsize");
                s = std.mem.trimStart(u8, s, if (global_size) " \n" else " \t\n");
                const n = std.mem.findAny(u8, s, if (global_size) "{}~^\t \n\"" else " \t\n") orelse s.len;
                if (n == 0 and global_size and s.len != 0) {
                    try tokens.append(ctx.a, .{ .size = "" });
                    return ctx.sizeWarning(source, &pending, start, s, "", true, false);
                }
                if (n == 0) {
                    if (source.closing == null) return error.BadDefinition;
                    ctx.history.consume(&pending, s);
                    ctx.history.add("\xff");
                    if (eq(token, "gsize")) {
                        var at = source;
                        at.advance(start);
                        at.physical = "";
                        ctx.recovery = .{ .source = at, .message = "illegal gsize  ignored" };
                    } else if (eq(token, "space")) ctx.space = "";
                    return;
                }
                const limit = wordLimit(token);
                if (n >= limit) return ctx.fatalInput(source, &pending, start, s[limit..], .token, "token {s}... too long", .{s[0..20]});
                if (n == s.len and source.closing != null) return ctx.tokenEof(source, &pending, start, s, limit, false);
                const arg = s[0..n];
                s = s[n..];
                if (eq(token, "space")) {
                    try ctx.lexTrace(tokens, ".\tsetting spaceval to {s}", .{arg});
                    ctx.space = arg;
                } else if (eq(token, "gfont")) {
                    try tokens.append(ctx.a, .{ .font = arg });
                } else {
                    try tokens.append(ctx.a, .{ .size = arg });
                    if (!sizePrefix(arg)) return ctx.sizeWarning(source, &pending, start, s, arg, true, false);
                }
            } else if (eq(token, "delim")) {
                s = std.mem.trimStart(u8, s, " \t");
                const len = std.mem.findAny(u8, s, " \t\n") orelse s.len;
                if (len >= 1000)
                    return ctx.fatalInput(source, &pending, start, s[1000..], .token, "Bizarre delimiters", .{});
                // cstr reads the complete field and one delimiter.
                const field = s[0..len];
                const at_end = len == s.len;
                if (at_end and source.closing != null) {
                    if (len == 0) return ctx.emptyField(source, &pending, start, false);
                    return ctx.unexpectedEnd(source, &pending, start, field);
                }
                s = s[@min(len + 1, s.len)..];
                if (len < 2 or !std.ascii.isPrint(field[0]) or !std.ascii.isPrint(field[1]))
                    return ctx.fatalInput(source, &pending, start, s, if (at_end) .field else .token, "Bizarre delimiters", .{});
                ctx.delim = if (starts(field, "of")) "" else field[0..2];
            } else if (eq(token, "define") or eq(token, "tdefine") or eq(token, "ndefine") or eq(token, "ifdef")) {
                s = std.mem.trimStart(u8, s, " \t\n");
                const n = std.mem.findAny(u8, s, " \t\n") orelse s.len;
                const limit = wordLimit(token);
                if (n >= limit) return ctx.fatalInput(source, &pending, start, s[limit..], .token, "token {s}... too long", .{s[0..20]});
                if (n == s.len) {
                    if (source.closing == null) return error.BadDefinition;
                    if (n != 0) return ctx.tokenEof(source, &pending, start, s, limit, false);
                    ctx.history.consume(&pending, s);
                    ctx.history.add("\xff");
                    return ctx.emptyField(source, &pending, start, true);
                }
                const key = s[0..n];
                s = std.mem.trimStart(u8, s[n..], " \t");
                if (s.len == 0) {
                    if (source.closing != null) return ctx.emptyField(source, &pending, start, true);
                    return ctx.unexpectedEnd(source, &pending, start, "");
                }
                const stop = std.mem.findScalar(u8, s[1..], s[0]) orelse s.len - 1;
                // ndefine and ifdef ignore the return code from cstr.
                // On overflow the next byte is still input to the lexer.
                if (stop >= 1000 and !eq(token, "ndefine") and !eq(token, "ifdef"))
                    return ctx.fatalInput(source, &pending, start, s[1001..], .token, "Unterminated definition at {s}", .{s[1..21]});
                if (stop < 1000 and stop == s.len - 1) return ctx.unexpectedEnd(source, &pending, start, s[1..]);
                const body = s[1 .. @min(stop, 1000) + 1];
                const used = if (stop >= 1000) 1001 else stop + 2;
                if (eq(token, "ifdef")) {
                    if (ctx.defs.contains(key) or eq(key, ctx.device)) {
                        ctx.history.consume(&pending, s[used..]);
                        try ctx.lex(body, depth + 1, tokens, source.expansion(start[0 .. start.len - s.len + used], s[used..]));
                    }
                } else if (!eq(token, "ndefine")) {
                    const numeric = eq(key, "Subbase") or eq(key, "Supshift");
                    if (numeric) try ctx.lexTrace(tokens, ".\ttune {s} {s}", .{ key, body }) else try ctx.lexTrace(tokens, ".\tname {s} defined as {s}", .{ key, body });
                    if (!numeric) try ctx.defs.put(ctx.a, key, body);
                    if (numeric or ctx.glyph_defs.contains(key)) {
                        try tokens.append(ctx.a, .{ .tune = .{ .name = key, .value = body } });
                    }
                }
                s = s[used..];
            } else if (ctx.defs.get(token)) |definition| {
                try ctx.lexTrace(tokens, ".\tfound {s}|={s}|", .{ token, definition });
                // getstr has already read the delimiter before pushing
                // a macro expansion back onto the input stack.
                ctx.history.consume(&pending, s);
                // unput(' ') backs up the error cursor before the macro.
                ctx.history.pos -|= 1;
                try ctx.lex(definition, depth + 1, tokens, try source.bare(s));
                ctx.history.add(" ");
            } else if (eq(token, ctx.device)) {
                try ctx.lexTrace(tokens, ".\tfound {s}|=\"{s}\"|", .{ token, token });
                try tokens.append(ctx.a, .{ .word = .{ .text = try std.mem.concat(ctx.a, u8, &.{ "\"", ctx.device }) } });
            } else {
                // Conversion and syntax errors are detected after lexing.
                // Keep history only for tokens that can trigger one.
                var cursor: ?*Cursor = null;
                if ((source.closing != null and Parser.needsBox(token)) or ctx.font_arg or eq(token, "bold") or eq(token, "roman") or eq(token, "italic") or token.len >= conversion_check) {
                    ctx.history.consume(&pending, s);
                    const at = try ctx.a.create(Cursor);
                    at.* = try Cursor.capture(ctx.history, source, s);
                    cursor = at;
                }
                ctx.font_arg = eq(token, "font");
                try tokens.append(ctx.a, .{ .word = .{ .text = token, .cursor = cursor } });
                if (ctx.size_arg and !sizePrefix(token)) return ctx.sizeWarning(source, &pending, start, s, token, false, false);
                ctx.size_arg = eq(token, "size");
            }
        }
        ctx.history.add(pending);
    }
    fn reserve(ctx: *Context) !usize {
        for (11..ctx.used.len) |i| if (!ctx.used[i]) {
            ctx.used[i] = true;
            return i;
        };
        return error.ExpressionTooDeep;
    }

    fn emit(ctx: *Context, input: Str, mode: enum { display, in_line }) !?usize {
        // getdata resets the register pool at .EQ. A display result
        // remains allocated across intervening inline equations.
        if (mode == .display) @memset(&ctx.used, false);
        var tokens: std.ArrayList(Token) = .empty;
        if (mode == .display and ctx.markline != 0) {
            ctx.markline = 0;
            try ctx.out.writeAll(".nr MK 0\n");
        }
        if (ctx.absolute) try ctx.out.writeAll(".nr 99 \\n(.s\n");
        if (ctx.defs.count() == 0) {
            for (glyphs) |entry| {
                try ctx.defs.put(ctx.a, entry[0], entry[1]);
                try ctx.glyph_defs.put(ctx.a, entry[0], entry[1]);
            }
        }
        ctx.font_arg = false;
        ctx.size_arg = false;
        ctx.failure = null;
        ctx.recovery = null;
        ctx.expansion_left = 1024 * 1024;
        ctx.lex(input, 0, &tokens, ctx.source) catch |err| switch (err) {
            error.EquationFailed => try tokens.append(ctx.a, .failed),
            error.SizeWarning => try ctx.lexTrace(&tokens, ".\tlex token = |.EN|", .{}),
            else => return err,
        };
        var parser = Parser{ .ps = ctx.base_points, .absolute = ctx.absolute, .ctx = ctx, .tokens = tokens.items };
        _ = try parser.peek();
        if (parser.tokens.len == 0) {
            ctx.result = null;
            return null;
        }
        const id = try ctx.reserve();
        const b = parser.sequence(id, 0, "") catch |err| {
            if (ctx.recovery == null or (err != error.MissingOperand and err != error.ExpectedExpression)) return err;
            if (mode == .display) try ctx.display();
            return null;
        };
        // At the outer level yacc reduces a complete equation before
        // diagnosing its unmatched closing brace, RIGHT or ABOVE.
        const extra = if (parser.tokens.len != 0) parser.tokens[0].word.cursor orelse return error.UnbalancedBraces else null;
        try ctx.trace("answer <- S{d}, h={f},b={f}", .{ b.id, debugNumber(b.height), debugNumber(b.base) });
        const up = b.height - b.base - 1.2;
        const down = b.base - 0.2;
        const w = ctx.out;
        if (ctx.space != null or up > 0.01 or down > 0.01) {
            try w.print(".ds {d} ", .{b.id});
            if (ctx.space) |amount| try w.print("\\x'0-{s}'", .{amount}) else if (up > 0.01) try w.print("\\x'0-{d}m'", .{rounded(up)});
            try w.print("\\*({d}", .{b.id});
            if (ctx.space == null and down > 0.01) try w.print("\\x'{d}m'", .{rounded(down)});
            try w.writeByte('\n');
        }
        if (ctx.absolute) try w.print(".ds {d} {s}\\*({d}\\s\\n(99\n", .{ b.id, try parser.dps(1, 1), b.id });
        ctx.space = null;
        ctx.result = b;
        if (extra) |at| try ctx.syntaxWarning(at);
        if (mode == .display) {
            ctx.registers[b.id] = b;
            try ctx.display();
        } else parser.release(b);
        return b.id;
    }
    fn display(ctx: *Context) !void {
        const b = ctx.result orelse return;
        const w = ctx.out;
        if (ctx.markline != 0) try w.print(".nr MK {d}\n", .{ctx.markline});
        try w.print(".if {d}m>\\n(.v .ne {d}m\n.rn {d} 10\n", .{ rounded(b.height), rounded(b.height), b.id });
        if (!ctx.suppress) try w.writeAll("\\&\\*(10\n");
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
    // eprint reads one more physical line for context, then pushes a
    // newline and .EN without advancing the logical line counter.
    fn recoverLine(ctx: *Context, input: Str, source: Source, n: *usize) usize {
        const unread = source.physical.?;
        const len = @min(unread.len, ctx.history.data.len - 1);
        const used = if (std.mem.findScalar(u8, unread[0..len], '\n')) |i| i + 1 else len;
        n.* = source.line;
        ctx.history.pos = 0;
        ctx.history.add("\n.EN\n");
        return input.len - unread.len + used;
    }

    fn process(ctx: *Context, file: Str, input: Str) !void {
        const w = ctx.out;
        try w.print(".lf 1 {s}\n", .{file});
        ctx.source = .{ .file = file };
        var lines = std.mem.splitScalar(u8, input, '\n');
        var n: usize = 0;
        while (lines.next()) |line| {
            // getline discards ordinary text if EOF ends the line.
            if (lines.index == null and !(ctx.delim.len == 2 and has(line, ctx.delim[0]))) break;
            n += 1;
            if (starts(line, ".EQ")) {
                try w.print("{s}\n", .{line});
                ctx.history.add(line);
                ctx.history.add("\n");
                ctx.source.line = n;
                // .EN is a token, not necessarily a line. A trailing word
                // from an included file may absorb a would-be terminator.
                const begin = lines.index.?;
                const body = input[begin..];
                var closing: ?usize = null;
                ctx.source.tail = "";
                ctx.source.closing = &closing;
                defer ctx.source.closing = null;
                _ = ctx.emit(body, .display) catch |err| recover: {
                    if (err != error.MissingOperand) return err;
                    try ctx.display();
                    // At physical EOF the lexer warning takes precedence
                    // over the syntax error from a missing operand.
                    const end = closing orelse break :recover null;
                    var at = ctx.source;
                    at.advance(body[0..end]);
                    const cursor = try Cursor.capture(ctx.history, at, body[end..]);
                    cursor.report(ctx.program, "syntax error");
                    lines.index = ctx.recoverLine(input, cursor.source, &n);
                    try w.print(".EN\n.lf {d}\n.EN\n", .{n + 1});
                    continue;
                };
                if (ctx.recovery) |warning| {
                    const cursor = Cursor{ .history = ctx.history, .source = warning.source };
                    cursor.report(ctx.program, warning.message);
                    lines.index = ctx.recoverLine(input, warning.source, &n);
                    try w.print(".EN\n.lf {d}\n", .{n + 1});
                } else if (closing) |end| {
                    const tail = std.mem.sliceTo(body[end..], '\n');
                    const next = @min(end + tail.len + 1, body.len);
                    ctx.history.add(body[end..next]);
                    n += std.mem.countScalar(u8, body[0..next], '\n');
                    lines.index = begin + next;
                    try w.print(".EN{s}\n.lf {d}\n", .{ tail, n + 1 });
                } else {
                    n += std.mem.countScalar(u8, body, '\n');
                    ctx.history.add("\xff");
                    std.debug.print("{s}: unexpected end of input inside equation near {s}:{d}\n", .{ ctx.program, ctx.source.file, n + 1 });
                    ctx.history.report("", "", "");
                    // eprint pushes back a newline and a safety .EN line.
                    try w.print(".EN\n.lf {d}\n.EN\n", .{n + 1});
                    break;
                }
            } else if (ctx.delim.len == 2 and has(line, ctx.delim[0])) {
                const begin = n - 1;
                const saved = if (ctx.absolute) try ctx.reserve() else null;
                if (saved) |reg| try w.print(".nr {d} \\n(.s\n", .{reg});
                const str = try ctx.reserve();
                try w.print(".rm {d} \n", .{str});
                var rest = line;
                while (std.mem.findScalar(u8, rest, ctx.delim[0])) |i| {
                    if (i != 0) try w.print(".as {d} \"{s}\n", .{ str, rest[0..i] });
                    ctx.history.add(rest[0 .. i + 1]);
                    // Inline equations are lexed from the input stream,
                    // then getline resumes just past the closing delimiter.
                    const end = if (lines.index) |pos| pos - 1 else input.len;
                    const start = end - rest.len + i + 1;
                    const stop = start + try inlineEnd(input[start..], ctx.delim[1]);
                    const expression = input[start..stop];
                    ctx.source.line = n - 1;
                    n += std.mem.countScalar(u8, expression, '\n');
                    lines.index = stop + 1;
                    rest = lines.next().?;
                    ctx.source.tail = input[stop .. stop + 1 + rest.len];
                    if (try ctx.emit(expression, .in_line)) |box| try w.print(".as {d} \\*({d}\n.lf {d}\n", .{ str, box, n });
                    if (ctx.recovery) |warning| {
                        const cursor = Cursor{ .history = ctx.history, .source = warning.source };
                        cursor.report(ctx.program, warning.message);
                        ctx.history.pos = 0;
                        ctx.history.add("\n.EN\n");
                        n = warning.source.line;
                        rest = "";
                        break;
                    }
                    ctx.history.add(input[stop .. stop + 1]);
                    if (ctx.delim.len != 2) break;
                }
                ctx.history.add(rest);
                if (lines.index == null) {
                    n -= 1;
                    // The original appends its EOF byte to a trailing
                    // fragment when an inline equation lacks a final LF.
                    try w.print(".as {d} \"{s}\xff", .{ str, rest });
                } else {
                    ctx.history.add("\n");
                    try w.print(".as {d} \"{s}\n", .{ str, rest });
                }
                if (saved) |reg| {
                    try w.print("\\s\\n({d}", .{reg});
                    ctx.used[reg] = false;
                }
                ctx.used[str] = false;
                try w.print("\\*({d}\n.lf {d}\n", .{ str, n + 1 });
                if (n > begin + 3 and ctx.delim.len == 2)
                    std.debug.print("eqn warning: multi-line {c}...{c}, file {s}:{d},{d}\n", .{ ctx.delim[0], ctx.delim[1], ctx.source.file, begin, n });
            } else {
                ctx.history.add(line);
                ctx.history.add("\n");
                if (starts(line, ".lf")) {
                    var fields = std.mem.tokenizeAny(u8, line[3..], " \t\r");
                    if (fields.next()) |num| {
                        if (std.fmt.parseInt(u31, num, 10)) |value| {
                            n = value;
                            try w.print(".lf {d}", .{n});
                            if (fields.next()) |name| {
                                ctx.source.file = name;
                                try w.print(" {s}", .{name});
                            }
                            try w.writeByte('\n');
                            continue;
                        } else |_| {}
                    }
                }
                try w.print("{s}\n", .{line});
            }
        }
    }
};
pub fn manual(io: Io, a: Allocator, input: Str) !Str {
    if (!starts(input, ".EQ") and std.mem.find(u8, input, "\n.EQ") == null) return input;
    var generated = Io.Writer.Allocating.init(a);
    var ctx = Context{ .io = io, .a = a, .out = &generated.writer };
    try ctx.process("-", input);
    return generated.written();
}

pub fn run(io: Io, alloc: Allocator, env: *const std.process.Environ.Map, program: Str, argv: []const [:0]const u8, out: *Io.Writer) !u8 {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var ctx = Context{ .io = io, .program = program, .a = a, .out = out, .device = env.get("TYPESETTER") orelse "post" };
    var args = argv;
    while (args.len > 0 and args[0].len != 0 and args[0][0] == '-') {
        const arg = args[0];
        args = args[1..];
        switch (arg[1]) {
            'e' => ctx.suppress = true,
            'd' => {
                if (arg.len == 2) {
                    ctx.debug = true;
                    try out.writeAll("...\teqn version Oct 24, 1991\n");
                    continue;
                }
                if (arg.len != 4) return error.Usage;
                ctx.delim = arg[2..4];
            },
            's' => {
                ctx.base_points = try pointSize(arg[2..], 0);
                ctx.absolute = true;
            },
            'p' => {
                ctx.delta = std.math.cast(i16, decimal(arg[2..])) orelse return error.Usage;
                ctx.delta_set = true;
            },
            'T' => ctx.device = arg[2..],
            'f' => ctx.quoted_font = arg[2..],
            'm' => {}, // settype overrides minsize in plan9port.
            else => std.debug.print("{s}: unknown option {s}\n", .{ program, arg }),
        }
    }
    ctx.min_points = if (eq(ctx.device, "post")) 4 else if (eq(ctx.device, "cat")) 6 else 5;
    ctx.lower_radical = eq(ctx.device, "cat") or eq(ctx.device, "aps");
    const paths: []const [:0]const u8 = if (args.len == 0) &.{"-"} else args;
    for (paths) |path| {
        const input = if (eq(path, "-")) blk: {
            var buf: [8192]u8 = undefined;
            var reader = Io.File.stdin().readerStreaming(io, &buf);
            break :blk try reader.interface.allocRemaining(a, .unlimited);
        } else Io.Dir.cwd().readFileAlloc(io, path, a, .unlimited) catch |err| {
            std.debug.print("{s}: can't open file {s}???: {s}\n\n", .{ program, path, @import("metadata.zig").errorText(err) });
            return 1;
        };
        ctx.process(path, input) catch |err| if (err == error.EquationFailed) return 1 else return err;
    }
    return 0;
}
test "equation operators, definitions and recursion limit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var w = Io.Writer.Allocating.init(a);
    var ctx = Context{ .io = std.testing.io, .a = a, .out = &w.writer };
    try ctx.process("-", ".EQ\ndefine halfx / x over 2 /\nhalfx + y sup 3\n.EN\n");
    try std.testing.expect(std.mem.find(u8, w.written(), ".nr 13 \\n(11") != null);
    try std.testing.expectError(error.DefinitionTooDeep, ctx.emit("define xx /xx/ xx", .display));
}

test "inline delimiters inside quoted font text" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const source = ".EQ\ndelim $$\n.EN\n$font L \"$$\" )$.\n";
    const result = try manual(std.testing.io, arena.allocator(), source);
    try std.testing.expect(std.mem.find(u8, result, ".ds 12 \"\\fL$$\\fP\n") != null);
}
test "display register remains reserved through inline lineup until the next display" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const source = ".EQ\ndelim $$\nmark x\n.EN\n$lineup y$\n$lineup z$\n.EQ\n.EN\n$lineup q$\n";
    const result = try manual(std.testing.io, arena.allocator(), source);
    try std.testing.expectEqual(2, std.mem.count(u8, result, ".rm 12 \n"));
    try std.testing.expectEqual(1, std.mem.count(u8, result, ".rm 11 \n"));
}
test "matrix columns require equal row counts and bounded registers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var w = Io.Writer.Allocating.init(a);
    var ctx = Context{ .io = std.testing.io, .a = a, .out = &w.writer };
    try std.testing.expectError(error.UnequalRows, ctx.emit("matrix { col { x above y } col { z } }", .display));
    var data = Io.Writer.Allocating.init(a);
    try data.writer.writeAll("pile {x");
    for (0..100) |_| try data.writer.writeAll(" above y");
    try data.writer.writeAll("}");
    try std.testing.expectError(error.ExpressionTooDeep, ctx.emit(data.written(), .display));
}

test "macro arguments require closing parentheses and bounded expansion" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var w = Io.Writer.Allocating.init(a);
    var ctx = Context{ .io = std.testing.io, .a = a, .out = &w.writer };
    try std.testing.expectError(error.UnclosedArguments, ctx.emit("define f /$1/ f(x", .display));
    try std.testing.expectError(error.DefinitionTooDeep, ctx.emit("define f /f($1)/ f(x)", .display));
    try std.testing.expectError(error.BadSize, ctx.emit("size -10 x", .display));
}

test "eqn tuning persists across equations and numeric knobs are not macros" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const src =
        \\.EQ
        \\define Subbase !.5! define Supshift !+.2! define sum_def !custom!
        \\.EN
        \\.EQ
        \\ifdef sum_def !sum! ifdef Supshift !wrong!
        \\.EN
        \\.EQ
        \\x sub i
        \\.EN
        \\.EQ
        \\x sup 2
        \\.EN
        \\
    ;
    const output = try manual(std.testing.io, arena.allocator(), src);
    try std.testing.expect(std.mem.find(u8, output, ".ds 11 custom\n") != null);
    try std.testing.expect(std.mem.find(u8, output, "wrong") == null);
    try std.testing.expect(std.mem.find(u8, output, ".as 11 \\v'0.5m'") != null);
    try std.testing.expect(std.mem.find(u8, output, ".as 11 \\v'-0.6m'") != null);
}

test "included equations update manual definitions and bound recursive files" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try std.fs.path.join(a, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path, "local defs" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "local defs", .data = ".EQ\ndefine key !word!\n.EN\n" });
    const include_line = try std.fmt.allocPrint(a, "include \"{s}\"\n", .{path});
    const input = try std.mem.concat(a, u8, &.{ ".EQ\n", include_line, "key\n.EN\n" });
    const result = try manual(t.io, a, input);
    try t.expect(std.mem.find(u8, result, ".lf 1 -\n.ds 11 \"\\f2word\\fP\n") != null);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "local defs", .data = include_line });
    try t.expectError(error.IncludeTooDeep, manual(t.io, a, input));
}

test "include path diagnostics stop at the C name buffer limit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var w = Io.Writer.Allocating.init(a);
    var ctx = Context{ .io = std.testing.io, .a = a, .out = &w.writer };
    const name: [100]u8 = @splat('a');
    for ([_]Str{ " ", " \"" }) |prefix| {
        const rest = try std.mem.concat(a, u8, &.{ prefix, &name, "extra\n" });
        const end = prefix.len + name.len;
        try std.testing.expect(Context.directiveEnd("include", rest[0 .. end - 1]) == null);
        try std.testing.expectEqual(end, Context.directiveEnd("include", rest).?);
        var tokens: std.ArrayList(Token) = .empty;
        const input = try std.mem.concat(a, u8, &.{ "include", rest });
        try std.testing.expectError(error.EquationFailed, ctx.lex(input, 0, &tokens, .{}));
        try std.testing.expectEqualStrings("extra\n", ctx.failure.?.cursor.source.physical.?);
        try std.testing.expect(std.mem.find(u8, ctx.failure.?.message, "extra") == null);
    }
}

test "eqn quoted text operands and decimal numeric prefixes" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_][2]Str{
        .{ "up \"  012pt\" x", "up 12 x" },
        .{ "back 25em y", "back 25 y" },
        .{ "fwd 0x10 y", "fwd 0 y" },
        .{ "size \"12pt\" x", "size 12 x" },
        .{ "size \"+2pt\" x", "size +2 x" },
        .{ "gsize 12pt\nx", "gsize 12\nx" },
        .{ "cpile \"25pt\" { x above y }", "cpile 25 { x above y }" },
        .{ "cpile -999 { x above y }", "cpile { x above y }" },
        .{ "cpile xxx { x above y }", "cpile 0 { x above y }" },
        .{ "font \"CW\" x", "font CW x" },
        .{ "left \"(\" x right \")\"", "left ( x right )" },
        .{ "left \"\" x right \"\"", "left nothing x" },
    };
    for (cases) |pair| {
        const source = try std.fmt.allocPrint(a, ".EQ\n{s}\n.EN\n", .{pair[0]});
        const plain = try std.fmt.allocPrint(a, ".EQ\n{s}\n.EN\n", .{pair[1]});
        try t.expectEqualStrings(try manual(t.io, a, plain), try manual(t.io, a, source));
    }
    const moved = try manual(t.io, a, ".EQ\ndown -25 y\n.EN\n");
    try t.expect(std.mem.find(u8, moved, ".ds 11 \\v'-0.25m'\\*(11\\v'--0.25m'\n") != null);
}

test "eqn mark attaches to the completed limit register before juxtaposition" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const implicit = try manual(t.io, a, ".EQ\nmark x from y to z + a\n.EN\n");
    const explicit = try manual(t.io, a, ".EQ\nmark { x from y to z } + a\n.EN\n");
    try t.expectEqualStrings(explicit, implicit);
    try t.expect(std.mem.find(u8, implicit, ".ds 14 \\k(09\\*(14\n") != null);
}
