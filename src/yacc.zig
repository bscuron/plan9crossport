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
fn identifierChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or has("_.$-", ch) or ch >= 128;
}
fn identifier(s: Str) bool {
    return s.len != 0 and (std.ascii.isAlphabetic(s[0]) or has("_.$'\"", s[0]) or s[0] >= 128);
}
fn grammarNumber(tok: Str) !u32 {
    return std.fmt.parseInt(u32, tok, if (tok.len > 1 and tok[0] == '0' and std.ascii.isDigit(tok[1])) 8 else 0);
}
const Lexer = struct {
    rest: Str,
    line: usize = 1,
    location: ?*usize = null,
    // gettok reuses a name buffer. An empty literal writes a space
    // and a NUL, then defin tests the untouched byte at offset two
    // to distinguish rune zero from an auto-numbered token.
    third_byte_set: bool = false,
    fn noteName(l: *Lexer, len: usize) void {
        if (len >= 2) l.third_byte_set = len > 2;
    }
    fn where(l: Lexer) void {
        if (l.location) |line| line.* = l.line;
    }
    // Historical yacc accepts either escape character, short forms
    // and case-insensitive directive names.
    fn directive(l: *Lexer) !Str {
        const s = l.rest;
        if (s.len < 2) return l.take(1);
        const short: ?Str = switch (s[1]) {
            '0' => "%token",
            '<' => "%left",
            '2' => "%binary",
            '>' => "%right",
            '%', '\\' => "%%",
            '=' => "%prec",
            else => null,
        };
        if (short) |name| {
            _ = l.take(2);
            return name;
        }
        if (s[1] == '{') {
            var i: usize = 2;
            while (i + 1 < s.len) : (i += 1) {
                if (has("%\\", s[i]) and s[i + 1] == '}') return l.take(i + 2);
            }
            _ = l.take(s.len);
            l.where();
            return error.UnclosedPrologue;
        }
        var n: usize = 1;
        while (n < s.len and identifierChar(s[n])) n += 1;
        l.noteName(n - 1);
        const tok = l.take(n);
        for ([_]Str{ "%binary", "%left", "%nonassoc", "%prec", "%right", "%start", "%term", "%token", "%type", "%union" }) |name| {
            if (std.ascii.eqlIgnoreCase(tok[1..], name[1..])) return name;
        }
        return tok;
    }
    // '=' actions end on the first top-level semicolon or closing
    // brace, excluding comments and quoted C strings.
    fn action(l: *Lexer) !Str {
        const s = l.rest;
        var level: usize = 0;
        var i: usize = 0;
        while (i < s.len) {
            const skip = if (has("'\"", s[i])) try quoted(s[i..]) else try comment(s[i..]);
            if (skip > 0) {
                i += skip;
                continue;
            }
            switch (s[i]) {
                '{' => level += 1,
                '}' => {
                    if (level > 0) level -= 1;
                    if (level == 0) return l.take(i + 1);
                },
                ';' => if (level == 0) return l.take(i + 1),
                else => {},
            }
            i += 1;
        }
        _ = l.take(s.len);
        l.where();
        return error.IncompleteAction;
    }
    fn take(l: *Lexer, n: usize) Str {
        const s = l.rest[0..n];
        l.line += std.mem.count(u8, s, "\n");
        l.rest = l.rest[n..];
        return s;
    }
    fn next(l: *Lexer) !Str {
        while (l.rest.len > 0) {
            l.where();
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
            switch (s[0]) {
                '%', '\\' => return l.directive(),
                ':', ';', '|' => return l.take(1),
                '<' => {
                    const end = std.mem.findAny(u8, s, ">\n") orelse return error.UnclosedTag;
                    if (s[end] != '>') return error.UnclosedTag;
                    l.noteName(end - 1);
                    return l.take(end + 1);
                },
                '{', '=' => return l.action(),
                '"', '\'' => {
                    const token = l.take(try quoted(s));
                    if (has(token, '\n')) return error.UnclosedLiteral;
                    l.noteName(token.len - 1);
                    return token;
                },
                else => {
                    var n: usize = 1;
                    while (n < s.len and identifierChar(s[n])) n += 1;
                    if (identifier(s)) l.noteName(n);
                    return l.take(n);
                },
            }
        }
        l.where();
        return "";
    }
    fn peek(l: Lexer) !Str {
        var copy = l;
        const result = try copy.next();
        l.where();
        return result;
    }
};
const Assoc = enum { none, left, right, nonassoc };
const Symbol = struct { name: Str, code: ?u32 = null, tag: Str = "", prec: usize = 0, assoc: Assoc = .none };
const Rule = struct { reduced: bool = false, source: usize = 0, lhs: usize, rhs: []const usize = &.{}, action: Str = "", line: usize = 1, prec: usize = 0 };
const Declaration = union(enum) {
    code: Str,
    tokens_until: usize,
    semantic_type: Str,
    defaults,
};
const Grammar = struct {
    a: Allocator,
    symbols: std.ArrayList(Symbol) = .empty,
    map: std.StringHashMapUnmanaged(usize) = .empty,
    rules: std.ArrayList(Rule) = .empty,
    start: ?usize = null,
    next_code: u32 = 0xe002,
    preamble: std.ArrayList(Declaration) = .empty,
    trailer: Str = "",
    has_union: bool = false,
    line: usize = 1,
    message: Str = "syntax error",
    problems: std.ArrayList(Str) = .empty,
    typed: bool = false,
    fn fail(g: *Grammar, comptime format: Str, args: anytype) error{ InvalidGrammar, OutOfMemory } {
        g.message = std.fmt.allocPrint(g.a, format, args) catch return error.OutOfMemory;
        return error.InvalidGrammar;
    }
    fn mentions(g: *const Grammar, name: Str) bool {
        for (g.preamble.items) |part| {
            if (part == .code and std.mem.find(u8, part.code, name) != null) return true;
        }
        return std.mem.find(u8, g.trailer, name) != null;
    }
    fn needsDefaultType(g: *const Grammar) bool {
        if (g.has_union) return false;
        // With typed symbols the grammar may supply a YYSTYPE typedef via
        // its prologue. A preprocessor guard cannot detect typedefs.
        for (g.symbols.items) |symbol| if (symbol.tag.len != 0) return false;
        return true;
    }
    fn spelling(g: *Grammar, name: Str) !Str {
        if (!has("'\"", name[0])) return name;
        return std.mem.concat(g.a, u8, &.{ " ", debugName(name) });
    }
    fn intern(g: *Grammar, s: Str, lexer: *const Lexer) !usize {
        if (s.len == 0) return error.MissingSymbol;
        if (g.map.get(s)) |id| return id;
        const id = g.symbols.items.len;
        var sym = Symbol{ .name = s };
        if (s.len > 1 and has("'\"", s[0])) {
            const raw = s[1 .. s.len - 1];
            // The reference interns a literal by its contents, without
            // distinguishing single and double quotes.
            const alias = try g.a.dupe(u8, s);
            alias[0] = if (s[0] == '\'') '"' else '\'';
            alias[alias.len - 1] = alias[0];
            try g.map.put(g.a, alias, id);
            if (raw.len == 0) {
                if (lexer.third_byte_set) {
                    sym.code = g.next_code;
                    g.next_code += 1;
                } else sym.code = 0;
            } else if (raw[0] == '\\' and raw.len > 1) {
                if (raw.len == 2) {
                    sym.code = switch (raw[1]) {
                        'n' => '\n',
                        'b' => 8,
                        'r' => '\r',
                        't' => '\t',
                        'f' => 12,
                        '\\', '\'', '"' => raw[1],
                        else => return g.fail("invalid escape", .{}),
                    };
                } else {
                    if (raw[1] < '0' or raw[1] > '7') return g.fail("unknown escape", .{});
                    if (raw.len != 4 or raw[2] < '0' or raw[2] > '7' or raw[3] < '0' or raw[3] > '7')
                        return g.fail("illegal \\nnn construction", .{});
                    sym.code = try std.fmt.parseInt(u32, raw[1..], 8);
                    if (sym.code == 0) return g.fail("'\\000' is illegal", .{});
                }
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
        _ = try g.intern("$end", l);
        g.symbols.items[0].code = 0;
        _ = try g.intern("error", l);
        g.symbols.items[1].code = 0xe000;
        _ = try g.intern("$accept", l);
        try g.rules.append(g.a, .{ .lhs = 2 });
        var prec: usize = 0;
        var emitted: usize = 3;
        while (true) {
            const t = try l.next();
            if (eq(t, "%%")) break;
            if (eq(t, ";")) continue;
            if (starts(t, "%{") or starts(t, "\\{")) {
                emitted = g.symbols.items.len;
                try g.preamble.append(g.a, .{ .tokens_until = emitted });
                try g.preamble.append(g.a, .{ .code = t[2 .. t.len - 2] });
                continue;
            }
            if (eq(t, "%union")) {
                const rest = l.rest;
                const body = l.next() catch |err| switch (err) {
                    error.IncompleteAction => return g.fail("EOF encountered while processing %union", .{}),
                    else => return err,
                };
                if (!starts(body, "{")) return error.MissingUnion;
                g.has_union = true;
                try g.preamble.append(g.a, .{ .semantic_type = rest[0 .. rest.len - l.rest.len] });
                continue;
            }
            if (eq(t, "%start")) {
                const name = try l.next();
                if (!identifier(name)) return g.fail("bad %start construction", .{});
                g.start = try g.intern(name, l);
                continue;
            }
            if (t.len == 0) return g.fail("unexpected EOF before %", .{});
            const assoc: Assoc = if (eq(t, "%left")) .left else if (eq(t, "%right")) .right else if (eq(t, "%nonassoc") or eq(t, "%binary")) .nonassoc else .none;
            const typed = eq(t, "%type");
            if (assoc != .none) prec += 1 else if (!typed and !eq(t, "%token") and !eq(t, "%term")) {
                if (t.len > 1 and has("%\\", t[0])) return g.fail("invalid escape, or illegal reserved word: {s}", .{try std.ascii.allocLowerString(g.a, t[1..])});
                return error.UnknownDeclaration;
            }
            if (typed and !starts(try l.peek(), "<")) return g.fail("bad syntax in %type", .{});
            var tag: Str = "";
            var previous: ?usize = null;
            while (true) {
                const tok = try l.peek();
                if (tok.len == 0 and previous != null and has(l.rest, '\n')) {
                    // gettok's identifier lookahead consumes the newline before EOF.
                    _ = try l.next();
                    g.line += 1;
                    return g.fail("unexpected EOF before %", .{});
                }
                if (tok.len == 0 or has("%;\\", tok[0])) break;
                _ = try l.next();
                if (tok[0] == '<') {
                    g.typed = true;
                    tag = tok[1 .. tok.len - 1];
                    continue;
                }
                if (std.ascii.isDigit(tok[0])) {
                    const id = previous orelse return error.MissingSymbol;
                    if (id >= 3 and id < emitted) return g.fail("please define type number of {s} earlier", .{try g.spelling(g.symbols.items[id].name)});
                    g.symbols.items[id].code = try grammarNumber(tok);
                    continue;
                }
                if (!identifier(tok)) return error.UnknownDeclaration;
                const known = g.map.contains(tok);
                const id = try g.intern(tok, l);
                previous = id;
                const sym = &g.symbols.items[id];
                if (!typed and known and sym.code == null) return g.fail("{s} defined earlier as nonterminal", .{tok});
                if (assoc != .none and sym.assoc != .none) return g.fail("redeclaration of precedence of {s}", .{try g.spelling(tok)});
                if (tag.len != 0 and sym.tag.len != 0) {
                    if (!typed) return g.fail("redeclaration of type of {s}", .{try g.spelling(tok)});
                    if (!eq(tag, sym.tag)) return g.fail("type redeclaration of {s} {s}", .{ if (sym.code == null) @as(Str, "nonterminal") else "token", try g.spelling(tok) });
                }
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
        const first = g.line;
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
            g.line = first + std.mem.countScalar(u8, action[0 .. action.len - s.len], '\n');
            s = s[1..];
            var tag: Str = "";
            if (starts(s, "<")) {
                const end = std.mem.findScalar(u8, s, '>') orelse return error.UnclosedTag;
                g.typed = true;
                tag = s[1..end];
                s = s[end + 1 ..];
            }
            if (starts(s, "$")) {
                if (tag.len == 0) tag = try g.actionType(lhs);
                try w.writer.writeAll("yyval");
                s = s[1..];
            } else {
                const index: i64 = if (s.len > 0 and (std.ascii.isAlphabetic(s[0]) or has("_.", s[0]))) blk: {
                    var n: usize = 1;
                    while (n < s.len and identifierChar(s[n])) n += 1;
                    const name = s[0..n];
                    const id = g.map.get(name) orelse return g.fail("{s} should have been defined earlier", .{name});
                    s = std.mem.trimStart(u8, s[n..], " \t\n");
                    var occurrence: u32 = 1;
                    if (starts(s, "#")) {
                        s = std.mem.trimStart(u8, s[1..], " \t\n");
                        n = 0;
                        while (n < s.len and std.ascii.isDigit(s[n])) n += 1;
                        if (n == 0) return g.fail("# must be followed by number", .{});
                        occurrence = try grammarNumber(s[0..n]);
                        s = s[n..];
                    }
                    for (rhs, 1..) |sym, i| {
                        if (sym != id) continue;
                        if (occurrence <= 1) break :blk @intCast(i);
                        occurrence -= 1;
                    }
                    return g.fail("$name or $name#number not found", .{});
                } else blk: {
                    const sign: usize = @intFromBool(starts(s, "-"));
                    var n = sign;
                    while (n < s.len and std.ascii.isDigit(s[n])) n += 1;
                    if (n == sign) {
                        try w.writer.writeByte('$');
                        continue;
                    }
                    const value = try std.fmt.parseInt(i32, s[0..n], 10);
                    s = s[n..];
                    break :blk value;
                };
                const len: i64 = @intCast(rhs.len);
                if (index > len) return g.fail("Illegal use of ${d}", .{index});
                if (tag.len == 0 and g.typed and index <= 0) return g.fail("must specify type of ${d}", .{index});
                if (index > 0 and tag.len == 0) tag = try g.actionType(rhs[@intCast(index - 1)]);
                try w.writer.print("yyvalues[yytop-{d}]", .{len - index});
            }
            if (tag.len > 0) try w.writer.print(".{s}", .{tag});
        }
        return w.written();
    }
    fn actionType(g: *Grammar, id: usize) !Str {
        const sym = g.symbols.items[id];
        if (g.typed and sym.tag.len == 0) {
            if (has("'\"", sym.name[0])) return g.fail("must specify type for  {s}", .{sym.name[1 .. sym.name.len - 1]});
            return g.fail("must specify type for {s}", .{sym.name});
        }
        return sym.tag;
    }
    fn parse(g: *Grammar, input: Str) !void {
        var l = Lexer{ .rest = input, .location = &g.line };
        try g.declarations(&l);
        try g.preamble.append(g.a, .defaults);
        var lhs: ?usize = null;
        while (true) {
            const t = try l.next();
            if (eq(t, "%%") or t.len == 0) {
                g.trailer = l.rest;
                break;
            }
            if (eq(t, ";")) continue;
            if (starts(t, "%{") or starts(t, "\\{")) {
                try g.preamble.append(g.a, .{ .code = t[2 .. t.len - 2] });
                continue;
            }
            if (!eq(t, "|")) {
                lhs = try g.intern(t, &l);
                if (g.symbols.items[lhs.?].code != null) return error.TerminalOnLeft;
                if (g.start == null) g.start = lhs;
                if (!eq(try l.next(), ":")) return error.MissingColon;
            }
            var rule = Rule{ .source = l.line, .lhs = lhs orelse return error.InvalidProduction, .line = l.line };
            var rhs: std.ArrayList(usize) = .empty;
            while (true) {
                var look = l;
                const tok = try look.next();
                if (eq(tok, "%prec")) {
                    const name = try look.next();
                    if (!identifier(name)) return g.fail("illegal %prec syntax", .{});
                    const id = if (has("'\"", name[0])) try g.intern(name, &look) else g.map.get(name) orelse return g.fail("{s} should have been defined earlier", .{name});
                    if (g.symbols.items[id].code == null) return g.fail("nonterminal {s} illegal after %prec", .{name});
                    rule.prec = g.symbols.items[id].prec;
                    l = look;
                    continue;
                }
                if (tok.len == 0 or has(";|%", tok[0]) or eq(try look.peek(), ":")) break;
                if (rule.action.len != 0) {
                    const aux = try g.intern(try std.fmt.allocPrint(g.a, "$${d}", .{g.rules.items.len}), &l);
                    try g.rules.append(g.a, .{ .lhs = aux, .source = rule.source, .action = rule.action, .line = rule.line });
                    try rhs.append(g.a, aux);
                    rule.action = "";
                    rule.source = 0;
                }
                if (has("{=", tok[0])) {
                    rule.line = look.line - std.mem.countScalar(u8, tok, '\n');
                    g.line = rule.line;
                    rule.action = try g.rewrite(rule.lhs, rhs.items, if (tok[0] == '=') tok[1..] else tok);
                } else {
                    const id = try g.intern(tok, &look);
                    try rhs.append(g.a, id);
                    const sym = g.symbols.items[id];
                    if (sym.code != null) rule.prec = sym.prec;
                }
                l = look;
            }
            const tag = g.symbols.items[rule.lhs].tag;
            if (rule.action.len == 0 and tag.len > 0 and (rhs.items.len == 0 or !eq(tag, g.symbols.items[rhs.items[0]].tag))) {
                // The original checks the default action after scanning past semicolons.
                var next = l;
                while (eq(try next.next(), ";")) {}
                if (rhs.items.len == 0) return g.fail("must return a value, since LHS has a type", .{});
                return g.fail("default action causes potential type clash", .{});
            }
            rule.rhs = rhs.items;
            try g.rules.append(g.a, rule);
        }
        if (g.rules.items.len == 1) return error.NoRules;
        const start = g.start orelse return error.NoRules;
        g.rules.items[0].rhs = try g.a.dupe(usize, &.{start});
        const defined = try g.a.alloc(bool, g.symbols.items.len);
        @memset(defined, false);
        for (g.rules.items) |rule| defined[rule.lhs] = true;
        try g.checkSymbols(defined, "not defined!");
        // Repeatedly close over productions whose RHS derives a
        // terminal string. Empty productions are productive immediately.
        for (g.symbols.items, 0..) |sym, i| defined[i] = sym.code != null;
        var changed = true;
        while (changed) {
            changed = false;
            for (g.rules.items) |rule| {
                if (defined[rule.lhs]) continue;
                for (rule.rhs) |id| {
                    if (!defined[id]) break;
                } else {
                    defined[rule.lhs] = true;
                    changed = true;
                }
            }
        }
        try g.checkSymbols(defined, "never derives any token string");
    }
    fn checkSymbols(g: *Grammar, defined: []const bool, message: Str) !void {
        for (g.symbols.items[3..], 3..) |sym, i| {
            if (sym.code != null or defined[i]) continue;
            try g.problems.append(g.a, try std.fmt.allocPrint(g.a, "nonterminal {s} {s}", .{ sym.name, message }));
        }
        if (g.problems.items.len != 0) return error.InvalidGrammar;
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
    default_rule: usize = 0,
    conflict_text: Str = "",
    errors: std.ArrayList(usize) = .empty,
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
    verbose: bool = false,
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
        // Original yacc visits the kernel before its closure when
        // assigning state numbers. Sort only for the later binary searches.
        for (m.states.items) |state| std.mem.sort(Item, state.items, {}, Item.less);
        try m.propagate();
        try m.actions();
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
    fn actions(m: *Machine) !void {
        const counts = try m.g.a.alloc(usize, m.g.rules.items.len);
        @memset(counts, 0);
        for (m.states.items, 0..) |*st, index| {
            var log = Io.Writer.Allocating.init(m.g.a);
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
                        if (m.verbose) try log.writer.print("\n{d}: reduce/reduce conflict (red'ns {d} and {d} ) on {s}", .{ index, -old, it.rule, debugName(sym.name) });
                        m.rr += 1;
                        st.table[id] = @max(old, reduce);
                        continue;
                    }
                    if (rule.prec == 0 or sym.prec == 0) {
                        if (m.verbose) try log.writer.print("\n{d}: shift/reduce conflict (shift {d}({d}), red'n {d}({d})) on {s}", .{ index, old, sym.prec, it.rule, rule.prec, debugName(sym.name) });
                        m.sr += 1;
                        continue;
                    }
                    if (rule.prec > sym.prec or (rule.prec == sym.prec and sym.assoc == .left)) st.table[id] = reduce else if (rule.prec == sym.prec and sym.assoc == .nonassoc) st.table[id] = std.math.minInt(i32);
                }
            }
            st.conflict_text = log.written();
            // Count reductions only after resolving conflicts. Break ties
            // by the first token, unless a shift on error forbids a default.
            for (st.table, 0..) |*entry, id| {
                if (entry.* == std.math.minInt(i32)) {
                    try st.errors.append(m.g.a, id);
                    entry.* = 0;
                } else if (entry.* < 0) {
                    const n: usize = @intCast(-entry.*);
                    m.g.rules.items[n].reduced = true;
                    counts[n] += 1;
                }
            }
            var best: usize = 0;
            for (st.table) |action| {
                if (action >= 0) continue;
                const n: usize = @intCast(-action);
                if (counts[n] > best and st.table[1] <= 0) {
                    best = counts[n];
                    st.default_rule = n;
                }
                counts[n] = 0;
            }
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

test "yacc legacy actions select typed occurrences by name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var g = Grammar{ .a = arena.allocator() };
    try g.parse("\\ToKen <n> N 0101\n%type <n> pair\n\\\\\npair: N N = $$=$N+$N#2;\n");
    try std.testing.expectEqual(65, g.symbols.items[g.map.get("N").?].code.?);
    try std.testing.expectEqualStrings(" yyval.n=yyvalues[yytop-1].n+yyvalues[yytop-0].n;", g.rules.items[1].action);
}

test "yacc rejects nonproductive cycles but accepts nullable recursion" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var g = Grammar{ .a = arena.allocator() };
    try std.testing.expectError(error.InvalidGrammar, g.parse("%%\ns: a;\na: s;\n"));
    try std.testing.expectEqual(2, g.problems.items.len);
    var valid = Grammar{ .a = arena.allocator() };
    try valid.parse("%%\ns: a;\na: s 'x' | ;\n");
}

const Options = struct {
    stem: Str = "y",
    path: ?Str = null,
    header: bool = false,
    verbose: bool = false,
    debug: ?Str = null,
    stdio: bool = false,
    argument: bool = false,
    lines: bool = true,
};
fn tokenDefines(symbols: []const Symbol, w: *Io.Writer) !void {
    for (symbols) |s| {
        if (s.code == null or has("'\"$", s.name[0])) continue;
        try w.print("#define\t{s}\t{d}\n", .{ s.name, s.code.? });
    }
}

// A %{ block flushes pending token definitions. The Yyarg structure
// follows the declaration section, before code in the rules section.
fn declarations(g: *const Grammar, opts: Options, w: *Io.Writer, header: bool) !void {
    if (opts.argument and !header) try w.writeAll("#define\tYYARG\t1\n");
    var first: usize = 3;
    for (g.preamble.items) |part| switch (part) {
        .tokens_until => |end| {
            try tokenDefines(g.symbols.items[first..end], w);
            first = end;
        },
        .code => |code| if (!header) try w.print("{s}\n", .{code}),
        .semantic_type => |body| {
            try w.print("\ntypedef union {s}\tYYSTYPE;\n", .{body});
            if (header and !opts.argument) try w.writeAll("extern\tYYSTYPE\tyylval;\n");
        },
        .defaults => {
            if (!header) {
                try w.writeAll("#ifndef YYMAXDEPTH\n#define YYMAXDEPTH 150\n#endif\n");
                if (g.needsDefaultType()) try w.writeAll("#ifndef YYSTYPE\n#define YYSTYPE int\n#endif\n");
            }
            if (opts.argument) try w.writeAll("struct Yyarg {\n\tint\tyynerrs;\n\tint\tyyerrflag;\n\tvoid*\targ;\n\tYYSTYPE\tyyval;\n\tYYSTYPE\tyylval;\n};\n\n");
            if (!header and !opts.argument) try w.writeAll("int yynerrs, yyerrflag;\nYYSTYPE yylval, yyval;\n");
        },
    };
    try tokenDefines(g.symbols.items[first..], w);
}
fn report(m: *const Machine, w: *Io.Writer) !void {
    const g = m.g;
    for (m.states.items, 0..) |st, i| {
        try w.print("{s}\nstate {d}\n", .{ st.conflict_text, i });
        for (st.items) |it| if (it.rule == 0 or it.dot != 0) try writeItem(g, it, w, false);
        for (st.items) |it| if (it.dot == 0 and g.rules.items[it.rule].rhs.len == 0) try writeItem(g, it, w, false);
        try w.writeByte('\n');
        for (st.table, 0..) |entry, id| {
            const sym = g.symbols.items[id];
            if (sym.code == null or (entry == 0 and std.mem.indexOfScalar(usize, st.errors.items, id) == null)) continue;
            if (entry < 0 and -entry == st.default_rule) continue;
            try w.print("\t{s}  ", .{debugName(sym.name)});
            if (entry == accept) try w.writeAll("accept\n") else if (entry > 0) try w.print("shift {d}\n", .{entry}) else try reduction(g, w, @intCast(-entry));
        }
        try w.writeAll("\t.  ");
        try reduction(g, w, st.default_rule);
        try w.writeByte('\n');
        for (st.table, 0..) |entry, id| if (entry != 0 and g.symbols.items[id].code == null) try w.print("\t{s}  goto {d}\n", .{ g.symbols.items[id].name, entry });
    }
    for (g.rules.items[1..], 1..) |rule, i| if (!rule.reduced) {
        try w.writeAll("Rule not reduced:   ");
        try writeItem(g, .{ .rule = i, .dot = std.math.maxInt(usize) }, w, false);
    };
    var terminals: usize = 3; // EOF, error, and unknown
    for (g.symbols.items[3..]) |sym| terminals += @intFromBool(sym.code != null);
    try w.print("\n{d}/511 terminals, {d}/600 nonterminals\n{d}/1600 grammar rules, {d}/2000 states\n{d} shift/reduce, {d} reduce/reduce conflicts reported\n", .{ terminals, g.symbols.items.len - terminals, g.rules.items.len, m.states.items.len, m.sr, m.rr });
}

fn reduction(g: *const Grammar, w: *Io.Writer, n: usize) !void {
    if (n == 0) return w.writeAll("error\n");
    try w.print("reduce {d} (src line {d})\n", .{ n, g.rules.items[n].source });
}
// The debug file indexes terminals independently of nonterminals.
// The implicit unknown token occupies slot 2 after EOF and error.
fn debugName(name: Str) Str {
    return if (has("'\"", name[0])) name[1 .. name.len - 1] else name;
}

fn writeItem(g: *const Grammar, it: Item, out: *Io.Writer, debug: bool) !void {
    if (!debug and it.dot != std.math.maxInt(usize)) try out.writeByte(9);
    const rule = g.rules.items[it.rule];
    try out.print("{s}: ", .{g.symbols.items[rule.lhs].name});
    for (rule.rhs, 0..) |id, i| {
        try out.writeByte(if (i == it.dot) '.' else ' ');
        try out.writeAll(debugName(g.symbols.items[id].name));
    }
    if (it.rule == 0) {
        // The internal automaton accepts directly on EOF.
        try out.writeAll(if (it.dot == 1) ".$end " else " $end ");
    } else if (it.dot == rule.rhs.len) {
        try out.print(".    ({d})", .{it.rule});
    } else try out.writeByte(' ');
    try out.writeAll(if (debug) "\\n" else "\n");
}

fn debugFile(m: *const Machine, out: *Io.Writer) !void {
    const g = m.g;
    try out.writeAll("static\tchar*\tyytoknames[] =\n{\n\t\"$end\",\n\t\"error\",\n\t\"$unk\",\n");
    for (g.symbols.items[3..]) |sym| {
        if (sym.code == null) continue;
        try out.print("\t\"{s}{s}\",\n", .{ if (has("'\"", sym.name[0])) @as(Str, " ") else "", debugName(sym.name) });
    }
    try out.writeAll("};\nstatic\tconst\tchar*\tyystates[] =\n{\n");
    for (m.states.items, 0..) |state, i| {
        if (state.default_rule != 0) {
            try out.writeAll("\t0");
        } else {
            try out.writeAll("\t\"");
            for (state.items) |it| if (it.rule == 0 or it.dot != 0) try writeItem(g, it, out, true);
            for (state.items) |it| if (it.dot == 0 and g.rules.items[it.rule].rhs.len == 0) try writeItem(g, it, out, true);
            try out.writeByte('"');
        }
        try out.print(", /*{d}*/\n", .{i});
    }
    try out.writeAll("};\n");
}

fn debugRuntime(options: Options, out: *Io.Writer) !void {
    if (options.debug) |level| {
        try out.print("#define\tyydebug\t{s}\n#include \"{s}.debug\"\n", .{ level, std.fs.path.basename(options.stem) });
    } else {
        try out.writeAll("#define yydebug 0\nstatic const char *yytoknames[1], *yystates[1];\n");
    }
    if (options.stdio) {
        try out.writeAll("#define YYTRACE(level,...) do { if(yydebug >= (level)) printf(__VA_ARGS__); } while(0)\n#define YYDISCARD 1\n#define YYFMT(buf,fmt,val) snprintf(buf,sizeof(buf),fmt,val)\n#define YYHEX \"%.4lX\"\n");
    } else {
        try out.writeAll("extern int fprint(int, char*, ...);\nextern int sprint(char*, char*, ...);\n#define YYTRACE(level,...) do { if(yydebug >= (level)) fprint(2,__VA_ARGS__); } while(0)\n#define YYDISCARD 2\n#define YYFMT sprint\n#define YYHEX \"%.4lux\"\n");
    }
    try out.writeAll(
        \\static inline const char *yytokname(int token) {
        \\    static char fallback[24];
        \\    if(token>0 && token<=(int)(sizeof yytoknames/sizeof yytoknames[0]) && yytoknames[token-1])
        \\        return yytoknames[token-1];
        \\    YYFMT(fallback,"<%d>",token);
        \\    return fallback;
        \\}
        \\static inline const char *yystatname(int state) {
        \\    static char fallback[24];
        \\    if(state>=0 && state<(int)(sizeof yystates/sizeof yystates[0]) && yystates[state]) return yystates[state];
        \\    YYFMT(fallback,"<%d>\n",state);
        \\    return fallback;
        \\}
        \\
    );
}

fn tokenName(g: *const Grammar, id: usize, w: *Io.Writer) !void {
    if (id == 2) return w.writeAll("$unk");
    const name = g.symbols.items[id].name;
    if (has("'\"", name[0])) try w.writeByte(' ');
    try w.writeAll(debugName(name));
}

fn translation(g: *const Grammar, w: *Io.Writer, warnings: *Io.Writer) !void {
    // The two dense lookup tables overwrite earlier entries and warn
    // in table order. The sparse pair list returns the first match.
    var codes: std.AutoHashMapUnmanaged(u32, usize) = .empty;
    try codes.put(g.a, 0xe001, 2); // reserved $unk, absent from our grammar
    for ([_]u32{ 0, 0xe000 }) |base| {
        for (g.symbols.items, 0..) |sym, id| {
            const code = sym.code orelse continue;
            if (code < base or code >= base + 256) continue;
            if (try codes.fetchPut(g.a, code, id)) |old| {
                try warnings.writeAll("yacc bug -- cant have 2 different Ts with same value\n\t");
                try tokenName(g, id, warnings);
                try warnings.writeAll(" and ");
                try tokenName(g, old.value, warnings);
                try warnings.writeByte('\n');
            }
        }
    }
    // yychar is visible to grammar actions. Yacc numbers only terminals,
    // starting with $end, error and $unk. Table columns also include
    // nonterminals, so keep the column mapping separate.
    const numbers = try g.a.alloc(usize, g.symbols.items.len);
    @memcpy(numbers[0..3], &[_]usize{ 1, 2, 3 });
    var next: usize = 4;
    try w.writeAll("static const int yycolumn[]={-1,0,1,-1,");
    for (g.symbols.items[3..], 3..) |sym, id| {
        if (sym.code == null) continue;
        numbers[id] = next;
        next += 1;
        try w.print("{d},", .{id});
    }
    try w.print("}};\nstatic int yytranslate(long t) {{\nif(t<=0) return {d};\nswitch(t){{\n", .{numbers[codes.get(0) orelse 0]});
    for (g.symbols.items[1..], 1..) |sym, id| if (sym.code) |code| {
        const entry = try codes.getOrPutValue(g.a, code, id);
        if (entry.value_ptr.* == id) try w.print("case {d}: return {d};\n", .{ code, numbers[id] });
    };
    try w.print("default: return {d};\n}}\n}}\n", .{numbers[codes.get(0xe001).?]});
}

fn generate(m: *const Machine, options: Options, filename: Str, w: *Io.Writer, warnings: *Io.Writer) !void {
    const g = m.g;
    if (options.stdio) try w.writeAll("#include <stdio.h>\n");
    try declarations(g, options, w, false);
    try w.writeAll("#define YYEOFCODE 1\n#define YYERRCODE 2\n#define YYPRIVATE 57344\n");
    if (options.argument) {
        try w.writeAll("int yyparse(struct Yyarg *);\n");
    } else {
        try w.writeAll("int yyparse(void);\n");
    }
    if (!g.mentions("yylex")) try w.writeAll(if (options.argument) "int yylex(struct Yyarg *);\n" else "int yylex(void);\n");
    if (!g.mentions("yyerror")) try w.writeAll("void yyerror(char *);\n");
    try w.writeAll(g.trailer);
    try w.print("\nstatic const int yytable[{d}][{d}] = {{\n", .{ m.states.items.len, g.symbols.items.len });
    for (m.states.items) |st| {
        try w.writeAll("{");
        for (st.table, 0..) |v, id| {
            // A missing terminal entry falls back to the state's selected
            // reduction. A nonassociative conflict is an explicit error.
            const fallback = v == 0 and g.symbols.items[id].code != null and std.mem.indexOfScalar(usize, st.errors.items, id) == null;
            try w.print("{d},", .{if (fallback) -@as(i32, @intCast(st.default_rule)) else v});
        }
        try w.writeAll("},\n");
    }
    try w.writeAll("};\nstatic const int yydefault[] = {\n");
    for (m.states.items) |st| try w.print("-{d},", .{st.default_rule});
    try w.writeAll("};\nstatic const int yylookahead[] = {\n");
    for (m.states.items) |st| {
        // Simple reduction states do not call yylex until after the action.
        const read = for (st.table, 0..) |entry, id| {
            if (g.symbols.items[id].code == null or entry == 0) continue;
            if (entry > 0 or -entry != st.default_rule) break true;
        } else st.errors.items.len != 0 or st.default_rule == 0;
        try w.print("{d},", .{@intFromBool(read)});
    }
    try w.writeAll("};\nstatic const int yylength[] = {");
    for (g.rules.items) |r| try w.print("{d},", .{r.rhs.len});
    try w.writeAll("};\nstatic const int yylhs[] = {");
    for (g.rules.items) |r| try w.print("{d},", .{r.lhs});
    try w.writeAll("};\n");
    try translation(g, w, warnings);
    try debugRuntime(options, w);
    if (options.argument) try w.writeAll("#define yylval yyarg->yylval\n#define yyval yyarg->yyval\n#define yyerrflag yyarg->yyerrflag\n#define yynerrs yyarg->yynerrs\n#define YYLEX() yylex(yyarg)\nint yyparse(struct Yyarg *yyarg)\n") else try w.writeAll("#define YYLEX() yylex()\nint yyparse(void)\n");
    try w.writeAll(parser_start);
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
    \\#define YYERROR goto yyerrlab
    \\#define yyclearin (yychar=-1)
    \\#define yyerrok (yyerrflag=0)
    \\    int yystack[YYMAXDEPTH]={0};
    \\    YYSTYPE yyvalues[YYMAXDEPTH]={0};
    \\    int yytop=0, yycode, yyact, yyrule;
    \\    long yychar=-1;
    \\#ifndef YYARG
    \\    YYSTYPE yyoldval=yyval, yyoldlval=yylval;
    \\    int yyolderrs=yynerrs, yyoldflag=yyerrflag;
    \\#endif
    \\    yyvalues[0]=yyval;
    \\    yynerrs=yyerrflag=0;
    \\    for(;;) {
    \\        YYTRACE(4,"char %s in %s",yytokname(yychar),yystatname(yystack[yytop]));
    \\yynewstate:
    \\        yyact=yydefault[yystack[yytop]];
    \\        if(yylookahead[yystack[yytop]]) {
    \\            if(yychar<0) {
    \\                long raw=YYLEX();
    \\                yychar=yytranslate(raw);
    \\                YYTRACE(3,"lex " YYHEX " %s\n",(unsigned long)raw,yytokname(yychar));
    \\            }
    \\            yycode=yychar<(long)(sizeof yycolumn/sizeof yycolumn[0]) ? yycolumn[yychar] : -1;
    \\            if(yycode>=0) yyact=yytable[yystack[yytop]][yycode];
    \\        }
    \\        if(yyact==2147483647) goto yysuccess;
    \\        if(yyact>0) {
    \\            if(++yytop>=YYMAXDEPTH) goto yyoverflow;
    \\            yystack[yytop]=yyact;
    \\            yyvalues[yytop]=yyval=yylval;
    \\            yychar=-1;
    \\            if(yyerrflag>0) yyerrflag--;
    \\            continue;
    \\        }
    \\        if(!yyact) {
    \\            if(!yyerrflag) {
    \\                yyerror("syntax error");
    \\                YYTRACE(1,"%ssaw %s\n",yystatname(yystack[yytop]),yytokname(yychar));
    \\                yynerrs++;
    \\            }
    \\            if(yyerrflag==3) {
    \\                YYTRACE(YYDISCARD,"error recovery discards %s\n",yytokname(yychar));
    \\                if(yychar==YYEOFCODE) goto yyfailed;
    \\                yychar=-1;
    \\                goto yynewstate;
    \\            }
    \\yyrecover:
    \\            yyerrflag=3;
    \\            while((yyact=yytable[yystack[yytop]][1])<=0) {
    \\                if(yytop==0) goto yyfailed;
    \\                YYTRACE(2,"error recovery pops state %d, uncovers %d\n",yystack[yytop],yystack[yytop-1]);
    \\                yytop--;
    \\            }
    \\            if(++yytop>=YYMAXDEPTH) goto yyoverflow;
    \\            yystack[yytop]=yyact;
    \\            yyvalues[yytop]=yyval;
    \\            continue;
    \\        }
    \\        yyrule=-yyact;
    \\        YYTRACE(2,"reduce %d in:\n\t%s",yyrule,yystatname(yystack[yytop]));
    \\        if(yylength[yyrule]) yyval=yyvalues[yytop-yylength[yyrule]+1];
    \\
;
const parser_end =
    \\        }
    \\        yytop-=yylength[yyrule];
    \\        yyact=yytable[yystack[yytop]][yylhs[yyrule]];
    \\        if(++yytop>=YYMAXDEPTH) goto yyoverflow;
    \\        yystack[yytop]=yyact;
    \\        yyvalues[yytop]=yyval;
    \\    }
    \\yyerrlab:
    \\    yytop-=yylength[yyrule];
    \\    yynerrs++;
    \\    goto yyrecover;
    \\yyoverflow:
    \\    yyerror("yacc stack overflow");
    \\yyfailed:
    \\    yyact=1;
    \\    goto yyreturn;
    \\yysuccess:
    \\    yyact=0;
    \\yyreturn:
    \\#ifndef YYARG
    \\    yyval=yyoldval;
    \\    yylval=yyoldlval;
    \\    yynerrs=yyolderrs;
    \\    yyerrflag=yyoldflag;
    \\#endif
    \\    return yyact;
    \\}
    \\
;
fn fatal(file: Str, line: usize, message: Str) u8 {
    std.debug.print("\n fatal error:{s}, {s}:{d}\n", .{ message, file, line });
    return 1;
}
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
                if (flag == 'o') opts.path = param else if (flag == 's') opts.stem = param else opts.debug = param;
                break;
            },
            else => return fatal("<nil>", 1, try std.fmt.allocPrint(a, "illegal option: {c}", .{flag})),
        };
    }
    if (args.len == 0) return fatal("<nil>", 1, "no input file");
    const cwd = Io.Dir.cwd();
    const base = try cwd.realPathFileAlloc(io, ".", a);
    const path_name = try std.fs.path.resolve(a, &.{ base, args[0] });
    const input = cwd.readFileAlloc(io, args[0], a, .unlimited) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => return err,
        else => return fatal(path_name, 1, try std.fmt.allocPrint(a, "cannot open '{s}'", .{args[0]})),
    };
    var g = Grammar{ .a = a };
    g.parse(input) catch |err| {
        if (g.problems.items.len > 0 and err == error.InvalidGrammar) {
            for (g.problems.items) |problem| _ = fatal(path_name, g.line, problem);
            return 1;
        }
        const message: Str = switch (err) {
            error.OutOfMemory => return err,
            error.NoRules, error.MissingColon, error.InvalidProduction => if (g.rules.items.len == 1) "bad syntax on first rule" else "illegal rule: missing semicolon or | ?",
            error.TerminalOnLeft => "token illegal on LHS of grammar rule",
            error.IncompleteAction => "action does not terminate",
            error.UnclosedTag => "unterminated < ... > clause",
            error.UnclosedLiteral => "illegal or missing ' or \"",
            error.UnclosedPrologue => "eof before %}",
            error.UnclosedComment => "EOF inside comment",
            else => g.message,
        };
        return fatal(path_name, g.line, message);
    };
    var m = Machine{ .g = &g, .verbose = opts.verbose };
    try m.construct();
    var w = Io.Writer.Allocating.init(a);
    const fn1 = try std.mem.replaceOwned(u8, a, path_name, "\\", "\\\\");
    const filename = try std.mem.replaceOwned(u8, a, fn1, "\"", "\\\"");
    var warnings = Io.Writer.Allocating.init(a);
    try generate(&m, opts, filename, &w.writer, &warnings.writer);
    const path = opts.path orelse try std.mem.concat(a, u8, &.{ opts.stem, ".tab.c" });
    try cwd.writeFile(io, .{ .sub_path = path, .data = w.written() });
    if (opts.header) {
        var h = Io.Writer.Allocating.init(a);
        try declarations(&g, opts, &h.writer, true);
        try cwd.writeFile(io, .{ .sub_path = try std.mem.concat(a, u8, &.{ opts.stem, ".tab.h" }), .data = h.written() });
    }
    if (opts.verbose) {
        var log = Io.Writer.Allocating.init(a);
        try report(&m, &log.writer);
        try cwd.writeFile(io, .{ .sub_path = try std.mem.concat(a, u8, &.{ opts.stem, ".output" }), .data = log.written() });
    }
    if (opts.debug != null) {
        var log = Io.Writer.Allocating.init(a);
        try debugFile(&m, &log.writer);
        try cwd.writeFile(io, .{ .sub_path = try std.mem.concat(a, u8, &.{ opts.stem, ".debug" }), .data = log.written() });
    }
    var unused: usize = 0;
    for (g.rules.items[1..]) |rule| unused += @intFromBool(!rule.reduced);
    if (unused != 0) try out.print("{d} rules never reduced\n", .{unused});
    if (m.sr != 0 or m.rr != 0) {
        try out.writeAll("\nconflicts: ");
        if (m.sr != 0) try out.print("{d} shift/reduce", .{m.sr});
        if (m.sr != 0 and m.rr != 0) try out.writeAll(", ");
        if (m.rr != 0) try out.print("{d} reduce/reduce", .{m.rr});
        try out.writeByte(10);
    }
    try out.writeAll(warnings.written());
    return 0;
}
