// LR(0) kernels with LALR lookaheads propagated on closure and shift edges.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Str = []const u8;
fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}
fn starts(a: Str, b: Str) bool {
    return std.mem.startsWith(u8, a, b);
}
fn has(s: Str, c: u8) bool {
    return std.mem.findScalar(u8, s, c) != null;
}
fn quoted(s: Str) !usize {
    var i: usize = 1;
    while (i < s.len and s[i] != s[0]) : (i += 1) if (s[i] == '\\') {
        i += 1;
    };
    if (i >= s.len) return error.UnclosedLiteral;
    return i + 1;
}
fn comment(s: Str) !usize {
    if (starts(s, "/*")) return (std.mem.find(u8, s[2..], "*/") orelse return error.UnclosedComment) + 4;
    if (starts(s, "//")) return std.mem.findScalar(u8, s, '\n') orelse s.len;
    return 0;
}
const Lexer = struct {
    rest: Str,
    line: usize = 1,
    fn take(l: *Lexer, n: usize) Str {
        const s = l.rest[0..n];
        l.line += std.mem.count(u8, s, "\n");
        l.rest = l.rest[n..];
        return s;
    }
    fn next(l: *Lexer) !Str {
        while (l.rest.len > 0) {
            const s = l.rest;
            if (std.ascii.isWhitespace(s[0]) or s[0] == ',') {
                _ = l.take(1);
                continue;
            }
            const c = try comment(s);
            if (c != 0) {
                _ = l.take(c);
                continue;
            }
            if (starts(s, "%{")) return l.take((std.mem.find(u8, s, "%}") orelse return error.UnclosedPrologue) + 2);
            if (starts(s, "%%")) return l.take(2);
            switch (s[0]) {
                ':', ';', '|' => return l.take(1),
                '<' => return l.take((std.mem.findScalar(u8, s, '>') orelse return error.UnclosedTag) + 1),
                '{' => {
                    var braces = @import("lex.zig").Braces{};
                    var pos: usize = 0;
                    var lines = std.mem.splitScalar(u8, s, '\n');
                    while (lines.next()) |line| {
                        if (braces.scan(line)) |end| return l.take(pos + end + 1);
                        pos += line.len + 1;
                    }
                    return error.IncompleteAction;
                },
                '"', '\'' => return l.take(try quoted(s)),
                else => {
                    var n: usize = 1;
                    while (n < s.len and (std.ascii.isAlphanumeric(s[n]) or has("_.$", s[n]) or s[n] >= 128)) n += 1;
                    return l.take(n);
                },
            }
        }
        return "";
    }
    fn peek(l: Lexer) !Str {
        var copy = l;
        return copy.next();
    }
};
const Assoc = enum { none, left, right, nonassoc };
const Symbol = struct { name: Str, code: ?u32 = null, tag: Str = "", prec: usize = 0, assoc: Assoc = .none };
const Rule = struct { lhs: usize, rhs: []const usize = &.{}, action: Str = "", line: usize = 1, prec: usize = 0 };
const Grammar = struct {
    a: Allocator,
    symbols: std.ArrayList(Symbol) = .empty,
    map: std.StringHashMapUnmanaged(usize) = .empty,
    rules: std.ArrayList(Rule) = .empty,
    start: ?usize = null,
    next_code: u32 = 0xe002,
    prologue: Str = "",
    trailer: Str = "",
    union_decl: Str = "",
    fn needsDefaultType(g: *const Grammar) bool {
        if (g.union_decl.len != 0) return false;
        // With typed symbols the grammar may supply a YYSTYPE typedef via
        // its prologue. A preprocessor guard cannot detect typedefs.
        for (g.symbols.items) |symbol| if (symbol.tag.len != 0) return false;
        return true;
    }
    fn intern(g: *Grammar, s: Str) !usize {
        if (s.len == 0) return error.MissingSymbol;
        if (g.map.get(s)) |id| return id;
        const id = g.symbols.items.len;
        var sym = Symbol{ .name = s };
        if (s.len > 1 and has("'\"", s[0])) {
            const raw = s[1 .. s.len - 1];
            if (raw.len == 0) return error.InvalidLiteral;
            if (raw[0] == '\\' and raw.len > 1) {
                sym.code = switch (raw[1]) {
                    'n' => '\n',
                    'b' => 8,
                    'r' => '\r',
                    't' => '\t',
                    'f' => 12,
                    '0'...'7' => try std.fmt.parseInt(u32, raw[1..], 8),
                    else => raw[1],
                };
            } else {
                const r = @import("utf.zig").decode(raw).?;
                if (r.width == raw.len) sym.code = r.value else {
                    sym.code = g.next_code;
                    g.next_code += 1;
                }
            }
        }
        try g.symbols.append(g.a, sym);
        try g.map.put(g.a, s, id);
        return id;
    }
    fn declarations(g: *Grammar, l: *Lexer) !void {
        _ = try g.intern("$end");
        g.symbols.items[0].code = 0;
        _ = try g.intern("error");
        g.symbols.items[1].code = 0xe000;
        _ = try g.intern("$accept");
        try g.rules.append(g.a, .{ .lhs = 2 });
        var prec: usize = 0;
        while (true) {
            const t = try l.next();
            if (eq(t, "%%")) break;
            if (eq(t, ";")) continue;
            if (starts(t, "%{")) {
                g.prologue = try std.mem.concat(g.a, u8, &.{ g.prologue, t[2 .. t.len - 2], "\n" });
                continue;
            }
            if (eq(t, "%union")) {
                g.union_decl = try l.next();
                if (!starts(g.union_decl, "{")) return error.MissingUnion;
                continue;
            }
            if (eq(t, "%start")) {
                g.start = try g.intern(try l.next());
                continue;
            }
            const assoc: Assoc = if (eq(t, "%left")) .left else if (eq(t, "%right")) .right else if (eq(t, "%nonassoc") or eq(t, "%binary")) .nonassoc else .none;
            const typed = eq(t, "%type");
            if (assoc != .none) prec += 1 else if (!typed and !eq(t, "%token") and !eq(t, "%term")) return error.UnknownDeclaration;
            var tag: Str = "";
            var previous: ?usize = null;
            while (true) {
                const tok = try l.peek();
                if (tok.len == 0 or has("%;", tok[0])) break;
                _ = try l.next();
                if (tok[0] == '<') {
                    tag = tok[1 .. tok.len - 1];
                    continue;
                }
                if (std.ascii.isDigit(tok[0])) {
                    const id = previous orelse return error.MissingSymbol;
                    g.symbols.items[id].code = try std.fmt.parseInt(u32, tok, 0);
                    continue;
                }
                const id = try g.intern(tok);
                previous = id;
                const sym = &g.symbols.items[id];
                if (tag.len != 0) sym.tag = tag;
                if (!typed and sym.code == null) {
                    sym.code = g.next_code;
                    g.next_code += 1;
                }
                if (assoc != .none) {
                    sym.assoc = assoc;
                    sym.prec = prec;
                }
            }
        }
    }
    fn rewrite(g: *Grammar, lhs: usize, rhs: []const usize, action: Str) !Str {
        var w = Io.Writer.Allocating.init(g.a);
        var s = action;
        while (s.len > 0) {
            const skip = if (has("'\"", s[0])) try quoted(s) else try comment(s);
            if (skip > 0) {
                try w.writer.writeAll(s[0..skip]);
                s = s[skip..];
                continue;
            }
            if (s[0] != '$') {
                try w.writer.writeByte(s[0]);
                s = s[1..];
                continue;
            }
            s = s[1..];
            var tag: Str = "";
            if (starts(s, "<")) {
                const end = std.mem.findScalar(u8, s, '>') orelse return error.UnclosedTag;
                tag = s[1..end];
                s = s[end + 1 ..];
            }
            if (starts(s, "$")) {
                if (tag.len == 0) tag = g.symbols.items[lhs].tag;
                try w.writer.writeAll("yyval");
                s = s[1..];
            } else {
                var n: usize = @intFromBool(starts(s, "-"));
                while (n < s.len and std.ascii.isDigit(s[n])) n += 1;
                if (n == 0) {
                    try w.writer.writeByte('$');
                    continue;
                }
                const index = try std.fmt.parseInt(i32, s[0..n], 10);
                const len: i64 = @intCast(rhs.len);
                if (index > len) return error.InvalidActionIndex;
                if (index > 0 and tag.len == 0) tag = g.symbols.items[rhs[@intCast(index - 1)]].tag;
                try w.writer.print("yyvalues[yytop-{d}]", .{len - index});
                s = s[n..];
            }
            if (tag.len > 0) try w.writer.print(".{s}", .{tag});
        }
        return w.written();
    }
    fn parse(g: *Grammar, input: Str) !void {
        var l = Lexer{ .rest = input };
        try g.declarations(&l);
        var lhs: ?usize = null;
        while (true) {
            const t = try l.next();
            if (eq(t, "%%") or t.len == 0) {
                g.trailer = l.rest;
                break;
            }
            if (eq(t, ";")) continue;
            if (starts(t, "%{")) {
                g.prologue = try std.mem.concat(g.a, u8, &.{ g.prologue, t[2 .. t.len - 2], "\n" });
                continue;
            }
            if (!eq(t, "|")) {
                lhs = try g.intern(t);
                if (g.symbols.items[lhs.?].code != null) return error.TerminalOnLeft;
                if (g.start == null) g.start = lhs;
                if (!eq(try l.next(), ":")) return error.MissingColon;
            }
            var rule = Rule{ .lhs = lhs orelse return error.InvalidProduction, .line = l.line };
            var rhs: std.ArrayList(usize) = .empty;
            while (true) {
                var look = l;
                var tok = try look.next();
                if (eq(tok, "=") and starts(try look.peek(), "{")) tok = try look.next();
                if (eq(tok, "%prec")) {
                    const id = try g.intern(try look.next());
                    rule.prec = g.symbols.items[id].prec;
                    l = look;
                    continue;
                }
                if (tok.len == 0 or has(";|%", tok[0]) or eq(try look.peek(), ":")) break;
                if (rule.action.len != 0) {
                    const aux = try g.intern(try std.fmt.allocPrint(g.a, "$act{d}", .{g.rules.items.len}));
                    try g.rules.append(g.a, .{ .lhs = aux, .action = rule.action, .line = rule.line });
                    try rhs.append(g.a, aux);
                    rule.action = "";
                }
                if (tok[0] == '{') {
                    rule.action = try g.rewrite(rule.lhs, rhs.items, tok);
                    rule.line = l.line;
                } else {
                    const id = try g.intern(tok);
                    try rhs.append(g.a, id);
                    const sym = g.symbols.items[id];
                    if (sym.code != null) rule.prec = sym.prec;
                }
                l = look;
            }
            rule.rhs = rhs.items;
            try g.rules.append(g.a, rule);
        }
        const start = g.start orelse return error.NoRules;
        g.rules.items[0].rhs = try g.a.dupe(usize, &.{start});
        for (g.symbols.items, 0..) |sym, id| {
            if (sym.code != null) continue;
            for (g.rules.items) |r| {
                if (r.lhs == id) break;
            } else return error.MissingProduction;
        }
    }
};
const Item = struct {
    rule: usize,
    dot: usize = 0,
    fn after(it: Item, g: *const Grammar) ?usize {
        const rhs = g.rules.items[it.rule].rhs;
        return if (it.dot < rhs.len) rhs[it.dot] else null;
    }
    fn less(_: void, a: Item, b: Item) bool {
        return if (a.rule == b.rule) a.dot < b.dot else a.rule < b.rule;
    }
};
fn merge(dest: []u64, src: []const u64) bool {
    var changed = false;
    for (dest, src) |*d, s| {
        if (d.* & s != s) changed = true;
        d.* |= s;
    }
    return changed;
}
fn set(bits: []u64, i: usize) void {
    bits[i / 64] |= @as(u64, 1) << @intCast(i % 64);
}
fn contains(bits: []const u64, i: usize) bool {
    return bits[i / 64] & (@as(u64, 1) << @intCast(i % 64)) != 0;
}
const State = struct {
    items: []Item,
    table: []i32,
    look: []u64,
    fn bits(st: State, i: usize) []u64 {
        const width = st.look.len / st.items.len;
        return st.look[i * width ..][0..width];
    }
    fn find(st: State, it: Item) usize {
        var lo: usize = 0;
        var hi = st.items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (Item.less({}, st.items[mid], it)) lo = mid + 1 else hi = mid;
        }
        return lo;
    }
};
const accept = std.math.maxInt(i32);
const Machine = struct {
    g: *Grammar,
    states: std.ArrayList(State) = .empty,
    intern: std.StringHashMapUnmanaged(usize) = .empty,
    sr: usize = 0,
    rr: usize = 0,
    fn add(m: *Machine, kernel: []Item) !usize {
        const a = m.g.a;
        std.mem.sort(Item, kernel, {}, Item.less);
        if (m.intern.get(std.mem.sliceAsBytes(kernel))) |id| return id;
        const id = m.states.items.len;
        if (id >= 10000) return error.GrammarTooLarge;
        var items: std.ArrayList(Item) = .empty;
        try items.appendSlice(a, kernel);
        const n = m.g.symbols.items.len;
        const seen = try a.alloc(bool, n);
        @memset(seen, false);
        var i: usize = 0;
        while (i < items.items.len) : (i += 1) {
            const sym = items.items[i].after(m.g) orelse continue;
            if (seen[sym] or m.g.symbols.items[sym].code != null) continue;
            seen[sym] = true;
            for (m.g.rules.items, 0..) |rule, k| if (rule.lhs == sym) {
                try items.append(a, .{ .rule = k });
            };
        }
        std.mem.sort(Item, items.items, {}, Item.less);
        const table = try a.alloc(i32, n);
        @memset(table, 0);
        const look = try a.alloc(u64, items.items.len * ((n + 63) / 64));
        @memset(look, 0);
        try m.states.append(a, .{ .items = items.items, .table = table, .look = look });
        try m.intern.put(a, try a.dupe(u8, std.mem.sliceAsBytes(kernel)), id);
        return id;
    }
    fn construct(m: *Machine) !void {
        var root = [_]Item{.{ .rule = 0 }};
        _ = try m.add(&root);
        var kernel: std.ArrayList(Item) = .empty;
        var i: usize = 0;
        while (i < m.states.items.len) : (i += 1) {
            const st = m.states.items[i];
            for (st.items) |it| {
                const sym = it.after(m.g) orelse continue;
                if (st.table[sym] != 0) continue;
                kernel.clearRetainingCapacity();
                for (st.items) |other| if (other.after(m.g) == sym) {
                    try kernel.append(m.g.a, .{ .rule = other.rule, .dot = other.dot + 1 });
                };
                st.table[sym] = @intCast(try m.add(kernel.items));
            }
        }
        try m.propagate();
        m.actions();
    }
    fn propagate(m: *Machine) !void {
        const g = m.g;
        const n = g.symbols.items.len;
        const width = (n + 63) / 64;
        const nullable = try g.a.alloc(bool, n);
        @memset(nullable, false);
        const first = try g.a.alloc([]u64, n);
        for (g.symbols.items, 0..) |sym, id| {
            first[id] = try g.a.alloc(u64, width);
            @memset(first[id], 0);
            if (sym.code != null) set(first[id], id);
        }
        var changed = true;
        while (changed) {
            changed = false;
            for (g.rules.items) |rule| {
                for (rule.rhs) |sym| {
                    if (merge(first[rule.lhs], first[sym])) changed = true;
                    if (!nullable[sym]) break;
                } else if (!nullable[rule.lhs]) {
                    nullable[rule.lhs] = true;
                    changed = true;
                }
            }
        }
        // A goto transfers the complete lookahead set. A closure introduces
        // FIRST of the remaining suffix and inherits lookaheads when nullable.
        set(m.states.items[0].bits(0), 0);
        changed = true;
        while (changed) {
            changed = false;
            for (m.states.items) |st| {
                for (st.items, 0..) |it, i| {
                    const sym = it.after(g) orelse continue;
                    const target = m.states.items[@intCast(st.table[sym])];
                    const next = target.find(.{ .rule = it.rule, .dot = it.dot + 1 });
                    if (merge(target.bits(next), st.bits(i))) changed = true;
                    if (g.symbols.items[sym].code != null) continue;
                    for (st.items, 0..) |sub, j| {
                        if (sub.dot != 0 or g.rules.items[sub.rule].lhs != sym) continue;
                        for (g.rules.items[it.rule].rhs[it.dot + 1 ..]) |extra| {
                            if (merge(st.bits(j), first[extra])) changed = true;
                            if (!nullable[extra]) break;
                        } else if (merge(st.bits(j), st.bits(i))) {
                            changed = true;
                        }
                    }
                }
            }
        }
    }
    fn actions(m: *Machine) void {
        for (m.states.items) |st| {
            for (st.items, 0..) |it, i| {
                if (it.after(m.g) != null) continue;
                const rule = m.g.rules.items[it.rule];
                for (m.g.symbols.items, 0..) |sym, id| {
                    if (!contains(st.bits(i), id)) continue;
                    const old = st.table[id];
                    const reduce = -@as(i32, @intCast(it.rule));
                    if (it.rule == 0) {
                        st.table[id] = accept;
                        continue;
                    }
                    if (old == 0) {
                        st.table[id] = reduce;
                        continue;
                    }
                    if (old == accept or old == std.math.minInt(i32)) continue;
                    if (old < 0) {
                        m.rr += 1;
                        st.table[id] = @max(old, reduce);
                        continue;
                    }
                    if (rule.prec == 0 or sym.prec == 0) {
                        m.sr += 1;
                        continue;
                    }
                    if (rule.prec > sym.prec or (rule.prec == sym.prec and sym.assoc == .left)) st.table[id] = reduce else if (rule.prec == sym.prec and sym.assoc == .nonassoc) st.table[id] = std.math.minInt(i32);
                }
            }
            for (st.table) |*entry| if (entry.* == std.math.minInt(i32)) {
                entry.* = 0;
            };
        }
    }
};

test "LALR lookahead distinguishes assignment from reduction" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var g = Grammar{ .a = arena.allocator() };
    try g.parse("%token ID\n%%\ns: l '=' r | r ; l: '*' r | ID ; r: l ;\n");
    var m = Machine{ .g = &g };
    try m.construct();
    try std.testing.expectEqual(10, m.states.items.len);
    try std.testing.expectEqual(0, m.sr + m.rr);
}
test "precedence and typed action translation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var g = Grammar{ .a = arena.allocator() };
    try g.parse("%union { int n; }\n%token <n> N\n%type <n> e\n%left '+'\n%left '*'\n%%\ne: N | e '+' e { $$=$1+$3; } | e '*' e ;\n");
    var m = Machine{ .g = &g };
    try m.construct();
    try std.testing.expectEqual(0, m.sr + m.rr);
    try std.testing.expectEqualStrings("{ yyval.n=yyvalues[yytop-2].n+yyvalues[yytop-0].n; }", g.rules.items[2].action);
}

const Options = struct {
    stem: Str = "y",
    path: ?Str = null,
    header: bool = false,
    verbose: bool = false,
    debug: ?u8 = null,
    stdio: bool = false,
    argument: bool = false,
    lines: bool = true,
};
fn declarations(g: *const Grammar, opts: Options, w: *Io.Writer) !void {
    if (g.union_decl.len != 0) {
        try w.print("\ntypedef union  {s}\tYYSTYPE;\n", .{g.union_decl});
        if (!opts.argument) try w.writeAll("extern\tYYSTYPE\tyylval;\n");
    }
    if (opts.argument) {
        if (g.needsDefaultType()) try w.writeAll("#ifndef YYSTYPE\n#define YYSTYPE int\n#endif\n");
        try w.writeAll("struct Yyarg {\n\tint\tyynerrs;\n\tint\tyyerrflag;\n\tvoid*\targ;\n\tYYSTYPE\tyyval;\n\tYYSTYPE\tyylval;\n};\n\n");
    }
    for (g.symbols.items[3..]) |s| {
        if (s.code == null or has("'\"", s.name[0])) continue;
        try w.print("#define\t{s}\t{d}\n", .{ s.name, s.code.? });
    }
    if (opts.argument) try w.writeAll("#define\tYYARG\t1\n");
}
fn report(m: *const Machine, w: *Io.Writer) !void {
    const g = m.g;
    for (m.states.items, 0..) |st, i| {
        try w.print("\nstate {d}\n", .{i});
        for (st.items) |it| {
            const r = g.rules.items[it.rule];
            try w.print("\t{s}:", .{g.symbols.items[r.lhs].name});
            for (r.rhs, 0..) |sym, j| {
                if (j == it.dot) try w.writeAll(" .");
                try w.print(" {s}", .{g.symbols.items[sym].name});
            }
            if (it.dot == r.rhs.len) try w.print(" . ({d})", .{it.rule});
            try w.writeByte('\n');
        }
        for (st.table, 0..) |entry, id| {
            if (entry == 0) continue;
            try w.print("\t{s}\t", .{g.symbols.items[id].name});
            if (entry == accept) try w.writeAll("accept\n") else if (entry < 0) try w.print("reduce {d}\n", .{-entry}) else try w.print("{s} {d}\n", .{ if (g.symbols.items[id].code == null) @as(Str, "goto") else "shift", entry });
        }
    }
    try w.print("\n{d} rules, {d} states\n{d} shift/reduce, {d} reduce/reduce conflicts\n", .{ g.rules.items.len, m.states.items.len, m.sr, m.rr });
}
fn generate(m: *const Machine, options: Options, filename: Str, w: *Io.Writer) !void {
    const g = m.g;
    if (options.stdio) try w.writeAll("#include <stdio.h>\n");
    try w.writeAll(g.prologue);
    try declarations(g, options, w);
    if (g.needsDefaultType() and !options.argument) try w.writeAll("#ifndef YYSTYPE\n#define YYSTYPE int\n#endif\n");
    try w.writeAll("#define YYEOFCODE 1\n#define YYERRCODE 2\n#define YYPRIVATE 57344\n#ifndef YYMAXDEPTH\n#define YYMAXDEPTH 150\n#endif\n");
    if (options.argument) {
        try w.writeAll("int yyparse(struct Yyarg *);\n");
    } else {
        try w.writeAll("int yyparse(void);\nint yynerrs, yyerrflag;\nYYSTYPE yylval, yyval;\n");
    }
    if (std.mem.find(u8, g.prologue, "yylex") == null and std.mem.find(u8, g.trailer, "yylex") == null) try w.writeAll(if (options.argument) "int yylex(struct Yyarg *);\n" else "int yylex(void);\n");
    if (std.mem.find(u8, g.prologue, "yyerror") == null and std.mem.find(u8, g.trailer, "yyerror") == null) try w.writeAll("void yyerror(char *);\n");
    try w.writeAll(g.trailer);
    try w.print("\nstatic const int yytable[{d}][{d}] = {{\n", .{ m.states.items.len, g.symbols.items.len });
    for (m.states.items) |st| {
        try w.writeAll("{");
        for (st.table) |v| try w.print("{d},", .{v});
        try w.writeAll("},\n");
    }
    try w.writeAll("};\nstatic const int yydefault[] = {\n");
    for (m.states.items) |st| {
        var reduce: i32 = 0;
        for (st.table, 0..) |entry, id| {
            if (g.symbols.items[id].code == null or entry == 0) continue;
            if (entry > 0 or (reduce != 0 and reduce != entry)) {
                reduce = 0;
                break;
            }
            reduce = entry;
        }
        try w.print("{d},", .{reduce});
    }
    try w.writeAll("};\nstatic const int yylength[] = {");
    for (g.rules.items) |r| try w.print("{d},", .{r.rhs.len});
    try w.writeAll("};\nstatic const int yylhs[] = {");
    for (g.rules.items) |r| try w.print("{d},", .{r.lhs});
    try w.writeAll("};\nstatic int yytranslate(int t) {\nif(t<=0) return 0;\nswitch(t){\n");
    for (g.symbols.items[1..], 1..) |sym, id| if (sym.code) |code| {
        try w.print("case {d}: return {d};\n", .{ code, id });
    };
    try w.writeAll("default: return -1;\n}\n}\n");
    if (options.argument) try w.writeAll("#define yylval yyarg->yylval\n#define yyval yyarg->yyval\n#define yyerrflag yyarg->yyerrflag\n#define yynerrs yyarg->yynerrs\n#define YYLEX() yylex(yyarg)\nint yyparse(struct Yyarg *yyarg)\n") else try w.writeAll("#define YYLEX() yylex()\nint yyparse(void)\n");
    try w.writeAll(parser_start);
    if (options.debug) |level| if (level != 0) {
        if (options.stdio) try w.writeAll("fprintf(stderr,\"reduce %d\\n\",yyrule);\n") else try w.writeAll("fprint(2,\"reduce %d\\n\",yyrule);\n");
    };
    try w.writeAll("switch(yyrule) {\n");
    for (g.rules.items, 0..) |r, i| {
        if (r.action.len == 0) continue;
        try w.print("case {d}:\n", .{i});
        if (options.lines) try w.print("#line {d} \"{s}\"\n", .{ r.line, filename });
        try w.print("{s}\nbreak;\n", .{r.action});
    }
    try w.writeAll(parser_end);
}
const parser_start =
    \\{
    \\#define YYACCEPT return 0
    \\#define YYABORT return 1
    \\#define YYERROR goto yyrecover
    \\#define yyclearin (yychar=-1)
    \\#define yyerrok (yyerrflag=0)
    \\    int yystates[YYMAXDEPTH]={0};
    \\    YYSTYPE yyvalues[YYMAXDEPTH]={0};
    \\    int yytop=0, yychar=-1, yycode, yyact, yyrule;
    \\    yynerrs=yyerrflag=0;
    \\    for(;;) {
    \\        yyact=yydefault[yystates[yytop]];
    \\        if(!yyact) {
    \\            if(yychar<0) { yychar=YYLEX(); if(yychar<0) yychar=0; }
    \\            yycode=yytranslate(yychar);
    \\            yyact=yycode<0 ? 0 : yytable[yystates[yytop]][yycode];
    \\        }
    \\        if(yyact==2147483647) YYACCEPT;
    \\        if(yyact>0) {
    \\            if(++yytop>=YYMAXDEPTH) goto yyoverflow;
    \\            yystates[yytop]=yyact;
    \\            yyvalues[yytop]=yylval;
    \\            yychar=-1;
    \\            if(yyerrflag>0) yyerrflag--;
    \\            continue;
    \\        }
    \\        if(!yyact) {
    \\            if(!yyerrflag) { yyerror("syntax error"); yynerrs++; }
    \\yyrecover:
    \\            if(yyerrflag==3) {
    \\                if(yychar<=0) YYABORT;
    \\                yychar=-1;
    \\                continue;
    \\            }
    \\            yyerrflag=3;
    \\            while((yyact=yytable[yystates[yytop]][1])<=0) {
    \\                if(yytop==0) YYABORT;
    \\                yytop--;
    \\            }
    \\            if(++yytop>=YYMAXDEPTH) goto yyoverflow;
    \\            yystates[yytop]=yyact;
    \\            continue;
    \\        }
    \\        yyrule=-yyact;
    \\        if(yylength[yyrule]) yyval=yyvalues[yytop-yylength[yyrule]+1];
    \\
;
const parser_end =
    \\        }
    \\        yytop-=yylength[yyrule];
    \\        yyact=yytable[yystates[yytop]][yylhs[yyrule]];
    \\        if(++yytop>=YYMAXDEPTH) goto yyoverflow;
    \\        yystates[yytop]=yyact;
    \\        yyvalues[yytop]=yyval;
    \\    }
    \\yyoverflow:
    \\    yyerror("yacc stack overflow");
    \\    YYABORT;
    \\}
    \\
;
pub fn run(io: Io, alloc: Allocator, argv: []const [:0]const u8, out: *Io.Writer) !u8 {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var opts = Options{};
    var args = argv;
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        const arg = args[0];
        args = args[1..];
        if (eq(arg, "--")) break;
        for (arg[1..], 2..) |flag, i| switch (flag) {
            'd' => opts.header = true,
            'v', 'V' => opts.verbose = true,
            'a' => opts.argument = true,
            'l' => opts.lines = false,
            'S' => opts.stdio = true,
            'o', 's', 'D' => {
                const param: Str = if (i < arg.len) arg[i..] else if (args.len != 0) blk: {
                    const p = args[0];
                    args = args[1..];
                    break :blk p;
                } else return error.Usage;
                if (flag == 'o') opts.path = param else if (flag == 's') opts.stem = param else opts.debug = try std.fmt.parseInt(u8, param, 10);
                break;
            },
            else => return error.Usage,
        };
    }
    if (args.len != 1) return error.Usage;
    const cwd = Io.Dir.cwd();
    const input = try cwd.readFileAlloc(io, args[0], a, .unlimited);
    var g = Grammar{ .a = a };
    try g.parse(input);
    var m = Machine{ .g = &g };
    try m.construct();
    var w = Io.Writer.Allocating.init(a);
    const fn1 = try std.mem.replaceOwned(u8, a, args[0], "\\", "\\\\");
    const filename = try std.mem.replaceOwned(u8, a, fn1, "\"", "\\\"");
    try generate(&m, opts, filename, &w.writer);
    const path = opts.path orelse try std.mem.concat(a, u8, &.{ opts.stem, ".tab.c" });
    try cwd.writeFile(io, .{ .sub_path = path, .data = w.written() });
    if (opts.header) {
        var h = Io.Writer.Allocating.init(a);
        try declarations(&g, opts, &h.writer);
        try cwd.writeFile(io, .{ .sub_path = try std.mem.concat(a, u8, &.{ opts.stem, ".tab.h" }), .data = h.written() });
    }
    if (opts.verbose or opts.debug != null) {
        var log = Io.Writer.Allocating.init(a);
        try report(&m, &log.writer);
        if (opts.verbose) try cwd.writeFile(io, .{ .sub_path = try std.mem.concat(a, u8, &.{ opts.stem, ".output" }), .data = log.written() });
        if (opts.debug != null) try cwd.writeFile(io, .{ .sub_path = try std.mem.concat(a, u8, &.{ opts.stem, ".debug" }), .data = log.written() });
    }
    if (m.sr != 0 or m.rr != 0) {
        try out.writeAll("\nconflicts: ");
        if (m.sr != 0) try out.print("{d} shift/reduce", .{m.sr});
        if (m.sr != 0 and m.rr != 0) try out.writeAll(", ");
        if (m.rr != 0) try out.print("{d} reduce/reduce", .{m.rr});
        try out.writeByte(10);
    }
    return 0;
}
