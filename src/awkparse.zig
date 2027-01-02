const std = @import("std");
const regexp = @import("regexp.zig");
const Str = []const u8;
const Allocator = std.mem.Allocator;

pub fn eq(x: Str, y: Str) bool {
    return std.mem.eql(u8, x, y);
}
pub fn oneOf(x: Str, choices: []const Str) bool {
    for (choices) |s| if (eq(x, s)) return true;
    return false;
}

pub fn recordBuiltin(name: Str) bool {
    return oneOf(name, &.{ "length", "int", "sqrt", "cos", "sin", "log", "exp", "atan2", "tolower", "toupper", "rand", "srand", "fflush", "utf" });
}

pub fn builtin(name: Str) bool {
    return recordBuiltin(name) or oneOf(name, &.{ "sprintf", "sub", "gsub", "close", "system", "split", "match", "index", "substr" });
}

pub const Node = struct {
    line: usize = 1,
    kind: enum { number, string, regex, name, field, array, getline, call, unary, postfix, binary, conditional, block, stmt, branch, loop, each, iterate },
    text: Str = "",
    x: ?*Node = null,
    y: ?*Node = null,
    z: ?*Node = null,
    body: ?*Node = null,
    args: []const *Node = &.{},
};

pub const Rule = struct {
    phase: enum { begin, record, end } = .record,
    pattern: ?*Node = null,
    last: ?*Node = null,
    active: bool = false,
    action: ?*Node = null,
};

pub const Function = struct { parameters: []const *Node, body: *Node };
pub const Program = struct {
    rules: std.ArrayList(Rule) = .empty,
    functions: std.StringHashMapUnmanaged(Function) = .empty,
    arrays: std.StringHashMapUnmanaged(void) = .empty,
};

const Token = struct {
    kind: enum { name, number, string, symbol, eof },
    text: Str,
    adjacent: bool = false,
};

pub fn numberLength(s: Str) usize {
    var i: usize = 0;
    while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
    if (i < s.len and s[i] == '.') {
        i += 1;
        while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
    }
    if (i < s.len and std.ascii.toLower(s[i]) == 'e') {
        const end = i;
        i += 1;
        if (i < s.len and (s[i] == '-' or s[i] == '+')) i += 1;
        if (i == s.len or !std.ascii.isDigit(s[i])) return end;
        while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
    }
    return i;
}

pub fn assignment(s: Str) ?usize {
    const at = std.mem.findScalar(u8, s, '=') orelse return null;
    if (at == 0 or std.ascii.isDigit(s[0]) or (at + 1 < s.len and s[at + 1] == '=')) return null;
    for (s[0..at]) |c| if (c != '_' and !std.ascii.isAlphanumeric(c)) return null;
    return at;
}

// qstring for command-line arguments has a smaller escape set than
// quoted strings in awk programs. Its octal loop accepts 8 and 9 too.
pub fn argument(a: Allocator, s: Str) !Str {
    return std.mem.sliceTo(try decodeString(a, s, true), 0);
}

pub fn decode(a: Allocator, s: Str) !Str {
    return decodeString(a, s, false);
}

fn decodeString(a: Allocator, s: Str, cli: bool) !Str {
    var result: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        var c = s[i];
        if (c == '\\' and i + 1 < s.len) {
            i += 1;
            c = s[i];
            const last: u8 = if (cli) '9' else '7';
            if (c >= '0' and c <= last) {
                var n: u8 = c - '0';
                for (0..2) |_| {
                    if (i + 1 >= s.len or s[i + 1] < '0' or s[i + 1] > last) break;
                    i += 1;
                    n = n *% 8 +% (s[i] - '0');
                }
                c = n;
            } else if (!cli and c == 'x' and i + 1 < s.len and std.ascii.isHex(s[i + 1])) {
                c = 0;
                while (i + 1 < s.len and std.ascii.isHex(s[i + 1])) {
                    i += 1;
                    c = c *% 16 +% (std.fmt.charToDigit(s[i], 16) catch unreachable);
                }
            } else c = switch (c) {
                't' => '\t',
                'b' => 8,
                'n' => '\n',
                'r' => '\r',
                'f' => 12,
                'v' => if (cli) c else 11,
                'a' => if (cli) c else 7,
                else => c,
            };
        }
        try result.append(a, c);
    }
    return result.items;
}

pub const Violation = struct {
    const Header = enum { invalid, duplicate, conflict };

    safe: bool = true,
    operation: Str = "",
    remaining: usize = 0,
    function: Str = "",
    open: [3]usize = @splat(0),
    eof: enum { none, slash, lookahead } = .none,
    read_suffix: bool = false,
    followup: ?Str = null,
    header: ?Header = null,
};

const Parser = struct {
    a: Allocator,
    rest: Str,
    token: Token = undefined,
    depth: usize = 0,
    printing: usize = 0,
    pattern_depth: usize = 0,
    loops: usize = 0,
    violation: *Violation,
    parameters: []const *Node = &.{},
    arrays: std.StringHashMapUnmanaged(void) = .empty,
    line: usize = 1,

    fn restricted(p: *Parser, operation: Str) !void {
        if (!p.violation.safe) return;
        p.violation.operation = operation;
        p.violation.remaining = p.rest.len;
        return error.UnsafeCommand;
    }

    fn lex(p: *Parser) !Token {
        const original = p.rest.len;
        while (true) {
            p.rest = std.mem.trimStart(u8, p.rest, " \t\r");
            if (p.rest.len == 0) return .{ .kind = .eof, .text = "" };
            if (p.rest[0] == '#') {
                p.rest = p.rest[std.mem.findScalar(u8, p.rest, '\n') orelse p.rest.len ..];
                continue;
            }
            if (std.mem.startsWith(u8, p.rest, "\\\n")) {
                p.rest = p.rest[2..];
                continue;
            }
            break;
        }
        const s = p.rest;
        var n: usize = 1;
        var kind: @FieldType(Token, "kind") = .symbol;
        if (std.ascii.isAlphabetic(s[0]) or s[0] == '_') {
            kind = .name;
            while (n < s.len and (std.ascii.isAlphanumeric(s[n]) or s[n] == '_')) n += 1;
        } else if (std.ascii.isDigit(s[0]) or (s[0] == '.' and s.len > 1 and std.ascii.isDigit(s[1]))) {
            kind = .number;
            n = numberLength(s);
        } else if (s[0] == '"') {
            while (n < s.len and s[n] != '"') : (n += 1) {
                if (s[n] == '\n') return error.MissingQuote;
                if (s[n] == '\\') n += 1;
            }
            if (n >= s.len) return error.MissingQuote;
            p.rest = s[n + 1 ..];
            return .{ .kind = .string, .text = try decode(p.a, s[1..n]) };
        } else if (std.mem.startsWith(u8, s, "**")) {
            // lex.c maps both spellings to POWER and POWEQ.
            const assign = s.len >= 3 and s[2] == '=';
            p.rest = s[if (assign) @as(usize, 3) else 2..];
            return .{ .kind = .symbol, .text = if (assign) "^=" else "^", .adjacent = s.len == original };
        } else if (s.len >= 2 and oneOf(s[0..2], &.{ "++", "--", "==", ">=", "<=", "!=", "!~", "||", "&&", "+=", "-=", "*=", "/=", "%=", "^=", ">>" })) n = 2;
        p.rest = s[n..];
        return .{ .kind = kind, .text = s[0..n], .adjacent = s.len == original };
    }

    fn advance(p: *Parser) !void {
        const before = p.rest;
        p.token = try p.lex();
        // Like lex.c, count delimiters in tokens, excluding quoted
        // text and regexp bodies consumed directly by primary().
        if (p.token.kind == .symbol and p.token.text.len == 1) {
            const c = p.token.text[0];
            if (std.mem.findScalar(u8, "{[(", c)) |i| p.violation.open[i] += 1;
            if (std.mem.findScalar(u8, "}])", c)) |i| p.violation.open[i] -|= 1;
        }
        p.line += std.mem.countScalar(u8, before[0 .. before.len - p.rest.len], '\n');
    }
    fn is(p: *Parser, s: Str) bool {
        return (p.token.kind == .symbol or p.token.kind == .name) and eq(p.token.text, s);
    }
    fn take(p: *Parser, s: Str) !bool {
        if (!p.is(s)) return false;
        try p.advance();
        return true;
    }
    fn need(p: *Parser, s: Str) !void {
        if (!try p.take(s)) return error.Syntax;
    }
    fn breaks(p: *Parser) !void {
        while (try p.take("\n") or try p.take(";")) {}
    }
    fn node(p: *Parser, value: Node) !*Node {
        // makearr() marks globals at parse time. A formal argument can
        // become an array only when the function actually uses it as one.
        const array: ?Str = switch (value.kind) {
            .array => value.text,
            .binary => if (eq(value.text, "in")) value.y.?.text else null,
            .call => if (eq(value.text, "split") and value.args.len >= 2) value.args[1].text else null,
            .stmt => if (eq(value.text, "delete") and value.args.len == 1) value.args[0].text else null,
            else => null,
        };
        if (array) |name| {
            for (p.parameters) |param| {
                if (eq(param.text, name)) break;
            } else try p.arrays.put(p.a, name, {});
        }
        const result = try p.a.create(Node);
        result.* = value;
        result.line = p.line - @as(usize, @intFromBool(p.is("\n")));
        return result;
    }

    fn validateRegex(p: *Parser, pattern: Str) !void {
        var message: Str = undefined;
        const translated = regexSource(p.a, pattern) catch |err| switch (err) {
            error.PatternTooLong => return p.badPattern("regular expression too big"),
            else => return err,
        };
        var re = regexp.compileDiagnostic(p.a, translated, .{ .libregexp = true }, &message) catch |err| switch (err) {
            error.InvalidPattern => return p.badPattern(message),
            else => return err,
        };
        re.deinit();
    }

    fn badPattern(p: *Parser, message: Str) error{InvalidPattern} {
        p.violation.operation = message;
        p.violation.remaining = p.rest.len;
        return error.InvalidPattern;
    }

    fn identifier(p: *const Parser) bool {
        const name = p.token.text;
        return p.token.kind == .name and !builtin(name) and !oneOf(name, &.{
            "BEGIN", "END",      "NF",      "break", "continue", "delete", "do",       "else",  "exit",   "for",
            "func",  "function", "getline", "if",    "in",       "next",   "nextfile", "print", "printf", "return",
            "while",
        });
    }

    fn badHeader(p: *Parser, kind: Violation.Header, message: Str) error{CallSyntax} {
        const err = p.badCall();
        p.violation.header = kind;
        p.violation.operation = message;
        if (p.token.kind == .eof) p.violation.eof = .lookahead;
        return err;
    }

    fn definition(p: *Parser, program: *Program) anyerror!void {
        if (!p.identifier()) return p.badHeader(.invalid, "syntax error");
        const name = p.token.text;
        p.violation.function = name;
        // setfname checks the previous symbol before assigning curfname.
        if (p.arrays.contains(name))
            return p.badHeader(.conflict, try std.fmt.allocPrint(p.a, "{s} is an array, not a function", .{name}));
        if (program.functions.contains(name))
            return p.badHeader(.conflict, try std.fmt.allocPrint(p.a, "you can't define function {s} more than once", .{name}));
        try p.advance();
        if (!try p.take("(")) return p.badHeader(.invalid, "syntax error");
        var params: std.ArrayList(*Node) = .empty;
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer seen.deinit(p.a);
        // varlist can be empty before a comma. Only a comma, not the
        // opening parenthesis, can be followed by optional newlines.
        if (!p.is(")")) {
            while (true) {
                if (try p.take(",")) {
                    while (try p.take("\n")) {}
                } else if (params.items.len != 0) break;
                if (!p.identifier() or std.mem.startsWith(u8, p.rest, "("))
                    return p.badHeader(.invalid, "syntax error");
                const param = p.token.text;
                if ((try seen.getOrPut(p.a, param)).found_existing)
                    return p.badHeader(.duplicate, try std.fmt.allocPrint(p.a, "duplicate argument {s}", .{param}));
                try params.append(p.a, try p.node(.{ .kind = .name, .text = param }));
                try p.advance();
            }
        }
        if (!try p.take(")")) return p.badHeader(.invalid, "syntax error");
        while (try p.take("\n")) {}
        if (!p.is("{")) return p.badHeader(.invalid, "syntax error");
        p.parameters = params.items;
        try program.functions.put(p.a, name, .{ .parameters = params.items, .body = try p.statement() });
        p.violation.function = "";
        p.parameters = &.{};
    }

    fn badCall(p: *Parser) error{CallSyntax} {
        p.violation.operation = "syntax error";
        p.violation.remaining = p.rest.len;
        // A lexer lookahead byte lets eprint consume the line suffix.
        p.violation.read_suffix = p.token.kind == .name or p.token.kind == .number or
            (p.token.kind == .symbol and oneOf(p.token.text, &.{ "+", "-", "=", "*", "/", "%", "^", "$" }));
        p.violation.followup = if (p.violation.open[0] == 0) "bailing out" else "illegal statement";
        return error.CallSyntax;
    }

    // split takes a bare array name. sub and gsub allow any assignable
    // variable, including array elements and indirect fields.
    fn destination(p: *Parser, array: bool) anyerror!*Node {
        if (p.token.kind == .name) {
            if (builtin(p.token.text) or p.is("getline") or std.mem.startsWith(u8, p.rest, "(")) return p.badCall();
        } else if (array or !p.is("$")) return p.badCall();
        const arg = if (array) blk: {
            const name = p.token.text;
            try p.advance();
            break :blk try p.node(.{ .kind = .name, .text = name });
        } else try p.primary();
        if (!p.is(")") and !p.is(",")) return p.badCall();
        return arg;
    }

    fn list(p: *Parser, end: Str, function: Str) anyerror![]const *Node {
        // These calls have dedicated grammar productions. Ordinary BLTIN
        // calls accept a list and warn about excess arguments at runtime.
        const pair = oneOf(function, &.{ "index", "match" });
        const optional_third = oneOf(function, &.{ "substr", "sub", "gsub", "split" });
        const required = pair or optional_third or eq(function, "sprintf");
        // awkgram.y compiles these patterns on reducing the entire call.
        const pattern_index: ?usize = if (oneOf(function, &.{ "sub", "gsub" })) 0 else if (eq(function, "match")) 1 else if (eq(function, "split")) 2 else null;
        var pattern: ?Str = null;
        var items: std.ArrayList(*Node) = .empty;
        if (!required and end.len != 0 and try p.take(end)) return items.items;
        while (true) {
            if (required and (p.is(")") or p.is(","))) return p.badCall();
            const is_pattern = pattern_index == items.items.len;
            const index_literal = eq(function, "index") and items.items.len == 1 and p.is("/");
            const previous = p.pattern_depth;
            if (is_pattern or index_literal) p.pattern_depth = p.depth + 1;
            const arg = if (eq(function, "split") and items.items.len == 1)
                try p.destination(true)
            else if (oneOf(function, &.{ "sub", "gsub" }) and items.items.len == 2)
                try p.destination(false)
            else
                try p.expr(1);
            p.pattern_depth = previous;
            if (index_literal and arg.kind == .regex and p.is(")")) {
                p.violation.operation = "index() doesn't permit regular expressions";
                p.violation.remaining = p.rest.len;
                return error.CallSyntax;
            }
            if (is_pattern and (arg.kind == .regex or (arg.kind == .string and !eq(function, "split"))))
                pattern = arg.text;
            try items.append(p.a, arg);
            if (p.is(",") and ((pair and items.items.len == 2) or (optional_third and items.items.len == 3)))
                return p.badCall();
            if (!try p.take(",")) break;
            try p.breaks();
        }
        if ((pair or optional_third) and items.items.len < 2 and p.is(")")) return p.badCall();
        if (pattern) |text| try p.validateRegex(text);
        if (end.len != 0) try p.need(end);
        return items.items;
    }

    // The right side of IN is an array name. A parenthesized list on
    // the left uses the same subscripts as an ordinary array reference.
    fn membership(p: *Parser, first: *Node, indices: []const *Node) !*Node {
        try p.need("in");
        if (p.token.kind != .name) return error.Syntax;
        const array = try p.node(.{ .kind = .name, .text = p.token.text });
        try p.advance();
        return p.node(.{ .kind = .binary, .text = "in", .x = first, .y = array, .args = indices });
    }

    fn primary(p: *Parser) anyerror!*Node {
        const t = p.token;
        if (p.is("/")) {
            var n: usize = 0;
            while (n < p.rest.len) : (n += 1) {
                const c = p.rest[n];
                if (c == '/') break;
                if (c == '\n') {
                    // C's %.10s runs before the lexer terminates its
                    // buffer. Never include bytes outside the pattern.
                    p.violation.operation = p.rest[0..@min(10, n)];
                    p.violation.remaining = p.rest.len - n - 1;
                    return error.PatternNewline;
                }
                if (c == '\\') n += 1;
            }
            // regexpr() pushes a closing slash back even on EOF.
            const eof = n >= p.rest.len;
            const s = p.rest[0..@min(n, p.rest.len)];
            p.line += std.mem.countScalar(u8, s, '\n');
            p.rest = p.rest[if (eof) p.rest.len else n + 1..];
            if (eof) p.violation.eof = .slash;
            if (p.depth != p.pattern_depth) try p.validateRegex(s);
            try p.advance();
            if (eof) p.violation.eof = .lookahead;
            // An operator makes the literal a record match within an
            // expression, even in a pattern argument.
            if (p.depth == p.pattern_depth and !p.is(",") and !p.is(")")) try p.validateRegex(s);
            if (eof and !std.mem.allEqual(usize, &p.violation.open, 0)) return error.PatternEof;
            return p.node(.{ .kind = .regex, .text = s });
        }
        try p.advance();
        switch (t.kind) {
            .string => return p.node(.{ .kind = .string, .text = t.text }),
            .number => return p.node(.{ .kind = .number, .text = t.text }),
            .name => {
                if (eq(t.text, "getline")) {
                    const target = if (p.token.kind == .name or p.is("$")) try p.expr(13) else null;
                    const source = if (try p.take("<")) try p.expr(7) else null;
                    return p.node(.{ .kind = .getline, .x = target, .y = source });
                }
                if (try p.take("[")) return p.node(.{ .kind = .array, .text = t.text, .args = try p.list("]", "") });
                if (eq(t.text, "system") and p.is("(")) try p.restricted("system");
                // lex.c returns CALL for ordinary names only when '('
                // immediately follows the name. Builtins are keywords.
                if ((p.token.adjacent or builtin(t.text)) and try p.take("(")) return p.node(.{ .kind = .call, .text = t.text, .args = try p.list(")", t.text) });
                if (recordBuiltin(t.text)) return p.node(.{ .kind = .call, .text = t.text });
                return p.node(.{ .kind = .name, .text = t.text });
            },
            .symbol => {
                if (eq(t.text, "(")) {
                    const items = try p.list(")", "");
                    if (items.len == 0) return error.ExpectedExpression;
                    if (items.len == 1) return items[0];
                    return p.membership(items[0], items);
                }
                if (eq(t.text, "$")) return p.node(.{ .kind = .field, .x = try p.expr(13) });
                if (eq(t.text, "+")) return p.expr(10);
                if (oneOf(t.text, &.{ "++", "--" })) return p.node(.{ .kind = .unary, .text = t.text, .x = try p.expr(12) });
                if (oneOf(t.text, &.{ "-", "!" })) return p.node(.{ .kind = .unary, .text = t.text, .x = try p.expr(10) });
            },
            else => {},
        }
        return error.ExpectedExpression;
    }

    fn expr(p: *Parser, min: u8) anyerror!*Node {
        return p.expressionFrom(min, null);
    }

    fn expressionFrom(p: *Parser, min: u8, first: ?*Node) anyerror!*Node {
        if (p.depth > 128) return error.TooDeep;
        p.depth += 1;
        defer p.depth -= 1;
        var x = first orelse try p.primary();
        while (true) {
            const t = p.token;
            if (p.depth == p.printing and (p.is(">") or p.is("|"))) break;
            if (min <= 5 and try p.take("|")) {
                if (!p.is("getline")) return error.Syntax;
                try p.restricted("cmd | getline");
                const read = try p.primary();
                if (read.y != null) return error.Syntax;
                read.y = x;
                read.text = "|";
                x = read;
                continue;
            }
            const prec: u8 = if (t.kind == .number or t.kind == .string) 7 else if (t.kind == .name) blk: {
                if (eq(t.text, "in")) break :blk 5;
                if (oneOf(t.text, &.{ "else", "while", "print", "printf", "exit", "next", "return" })) break;
                break :blk 7;
            } else if (oneOf(t.text, &.{ "=", "+=", "-=", "*=", "/=", "%=", "^=" })) 1 else if (eq(t.text, "?")) 2 else if (eq(t.text, "||")) 3 else if (eq(t.text, "&&")) 4 else if (oneOf(t.text, &.{ "~", "!~" })) 5 else if (oneOf(t.text, &.{ "==", "!=", "<", ">", "<=", ">=" })) 6 else if (oneOf(t.text, &.{ "(", "$" })) 7 else if (oneOf(t.text, &.{ "+", "-" })) 8 else if (oneOf(t.text, &.{ "*", "/", "%" })) 9 else if (eq(t.text, "^")) 11 else if (oneOf(t.text, &.{ "++", "--" })) switch (x.kind) {
                // After a non-lvalue, "file" ++i concatenates the prefix
                // increment with the preceding expression.
                .field, .array, .name => 12,
                else => 7,
            } else break;
            if (prec < min) break;
            if (p.is("in")) {
                x = try p.membership(x, &.{});
                continue;
            }
            if (prec != 7) try p.advance();
            if (prec == 12) {
                x = try p.node(.{ .kind = .postfix, .text = t.text, .x = x });
            } else if (prec == 2) {
                const y = try p.expr(1);
                try p.need(":");
                x = try p.node(.{ .kind = .conditional, .x = x, .y = y, .z = try p.expr(1) });
            } else {
                if (prec == 3 or prec == 4) try p.breaks();
                x = try p.node(.{ .kind = .binary, .text = if (prec == 7) "concat" else t.text, .x = x, .y = try p.expr(if (prec == 1 or prec == 11) prec else prec + 1) });
                if (oneOf(t.text, &.{ "~", "!~" }) and x.y.?.kind == .string) try p.validateRegex(x.y.?.text);
            }
        }
        return x;
    }

    fn loopBody(p: *Parser) anyerror!*Node {
        p.loops += 1;
        defer p.loops -= 1;
        return p.statement();
    }

    fn illegalJump(p: *Parser, message: Str) error{IllegalJump} {
        p.violation.operation = message;
        p.violation.remaining = p.rest.len;
        // The C lexer reads one byte past a name, then pushes it
        // back. This leaves a byte for eprint to find after the token.
        p.violation.read_suffix = p.token.kind == .name;
        return error.IllegalJump;
    }

    fn statement(p: *Parser) anyerror!*Node {
        if (p.depth > 128) return error.TooDeep;
        p.depth += 1;
        defer p.depth -= 1;
        try p.breaks();
        const keyword = p.token.text;
        if (try p.take("{")) {
            var stmts: std.ArrayList(*Node) = .empty;
            try p.breaks();
            while (!try p.take("}")) {
                try stmts.append(p.a, try p.statement());
                try p.breaks();
            }
            return p.node(.{ .kind = .block, .args = stmts.items });
        }
        if (try p.take("if") or try p.take("while")) {
            try p.need("(");
            const cond = try p.expr(1);
            try p.need(")");
            if (eq(keyword, "while")) return p.node(.{ .kind = .loop, .y = cond, .body = try p.loopBody() });
            const body = try p.statement();
            try p.breaks();
            return p.node(.{ .kind = .branch, .x = cond, .y = body, .z = if (try p.take("else")) try p.statement() else null });
        }
        if (try p.take("for")) {
            try p.need("(");
            const x = if (p.is(";")) null else try p.expr(1);
            if (x != null and x.?.kind == .binary and eq(x.?.text, "in") and p.is(")")) {
                if (x.?.args.len != 0 or x.?.x.?.kind != .name) return error.Syntax;
                try p.need(")");
                return p.node(.{ .kind = .each, .x = x.?.x, .y = x.?.y, .body = try p.loopBody() });
            }
            try p.need(";");
            const cond = if (p.is(";")) null else try p.expr(1);
            try p.need(";");
            const step = if (p.is(")")) null else try p.expr(1);
            try p.need(")");
            return p.node(.{ .kind = .loop, .x = x, .y = cond, .z = step, .body = try p.loopBody() });
        }
        if (try p.take("do")) {
            const body = try p.loopBody();
            try p.breaks();
            try p.need("while");
            try p.need("(");
            const cond = try p.expr(1);
            try p.need(")");
            return p.node(.{ .kind = .iterate, .y = cond, .body = body });
        }
        // CLOSE takes a pattern as a statement, with optional parentheses.
        if (try p.take("close")) {
            const arg = try p.expr(1);
            return p.node(.{ .kind = .call, .text = keyword, .args = try p.a.dupe(*Node, &.{arg}) });
        }
        if (p.token.kind == .name and oneOf(keyword, &.{ "print", "printf", "next", "nextfile", "break", "continue", "exit", "delete", "return" })) {
            const in_function = p.violation.function.len != 0;
            if (!in_function and eq(keyword, "return")) return p.illegalJump("return not in function");
            try p.advance();
            // awkgram.y checks these jumps after reducing the terminator,
            // including any newlines and the following lookahead token.
            if (p.loops == 0 and oneOf(keyword, &.{ "break", "continue" })) {
                try p.breaks();
                return p.illegalJump(if (eq(keyword, "break")) "break illegal outside of loops" else "continue illegal outside of loops");
            }
            if (in_function and oneOf(keyword, &.{ "next", "nextfile" })) {
                try p.breaks();
                return p.illegalJump(if (eq(keyword, "next")) "next is illegal inside a function" else "nextfile is illegal inside a function");
            }
            const print = oneOf(keyword, &.{ "print", "printf" });
            const parens = print and try p.take("(");
            const empty = p.is("}") or p.is(";") or p.is("\n") or p.token.kind == .eof or (print and (p.is(">") or p.is(">>") or p.is("|")));
            p.printing = if (print and !parens) p.depth + 1 else 0;
            var args: []const *Node = if (empty) &.{} else try p.list(if (parens) ")" else "", "");
            // print (i,j) writes two arguments, but print (i,j) in a
            // writes a single membership result.
            if (parens and args.len > 1 and p.is("in"))
                args = try p.a.dupe(*Node, &.{try p.membership(args[0], args)});
            // A single expression in parentheses can still be the
            // start of a larger argument, as in print (x+1)^2, y.
            if (parens and args.len == 1) {
                p.printing = p.depth + 1;
                const first = try p.expressionFrom(1, args[0]);
                if (first != args[0]) args = try p.a.dupe(*Node, &.{first});
                if (try p.take(",")) {
                    try p.breaks();
                    args = try std.mem.concat(p.a, *Node, &.{ args, try p.list("", "") });
                }
            }
            p.printing = 0;
            const stmt = try p.node(.{ .kind = .stmt, .text = keyword, .args = args });
            if (print and (p.is(">") or p.is(">>") or p.is("|"))) {
                const op = p.token.text;
                try p.restricted(if (eq(op, "|")) "print |" else if (eq(op, ">>")) "print >>" else "print >");
                try p.advance();
                stmt.x = try p.node(.{ .kind = .string, .text = op });
                stmt.y = try p.expr(1);
            }
            return stmt;
        }
        return p.expr(1);
    }
};

pub fn parse(a: Allocator, source: Str) !Program {
    return parseChecked(a, source, null);
}

pub fn parseChecked(a: Allocator, source: Str, violation: ?*Violation) !Program {
    var local: Violation = .{ .safe = false };
    const report = violation orelse &local;
    report.* = .{ .safe = report.safe };
    var p = Parser{ .a = a, .rest = source, .violation = report };
    var result = Program{};
    try p.advance();
    while (true) {
        try p.breaks();
        if (p.token.kind == .eof) break;
        if (try p.take("function") or try p.take("func")) {
            try p.definition(&result);
            continue;
        }
        var rule = Rule{};
        if (try p.take("BEGIN")) rule.phase = .begin else if (try p.take("END")) rule.phase = .end else if (!p.is("{")) {
            rule.pattern = try p.expr(1);
            if (try p.take(",")) rule.last = try p.expr(1);
        }
        if (rule.phase != .record or p.is("{")) rule.action = try p.statement();
        try result.rules.append(a, rule);
    }
    result.arrays = p.arrays;
    return result;
}

test "parse awk rules and nested control flow" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const p = try parse(arena.allocator(), "BEGIN {FS=\":\"} /x/,NR==9 { for(i=1;i<=NF;i++) x[$i]++ } END {for(k in x) print k, x[k]}");
    try std.testing.expectEqual(3, p.rules.items.len);
}
test "print redirects at statement depth while parenthesized comparisons stay expressions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const p = try parse(arena.allocator(), "BEGIN{print x>file;print (x>0); print x | cmd;cmd | getline line}");
    const list = p.rules.items[0].action.?.args;
    try std.testing.expectEqualStrings(">", list[0].x.?.text);
    try std.testing.expectEqualStrings(">", list[1].args[0].text);
    try std.testing.expectEqualStrings("|", list[2].x.?.text);
    try std.testing.expectEqual(.getline, list[3].kind);
}

test "safe validation rejects unreachable operations before execution" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var v: Violation = .{};
    for ([_]Str{ "BEGIN { if(0) print 1 > f }", "function unused() { c | getline x }", "END { system(cmd) }" }) |source|
        try std.testing.expectError(error.UnsafeCommand, parseChecked(arena.allocator(), source, &v));
    _ = try parseChecked(arena.allocator(), "BEGIN{print (3>1)}", &v);
}

/// Convert awk's regexp literals and dynamic strings to regexp(7) syntax.
/// Quoted octal and hexadecimal values stay literal even for metacharacters.
pub fn regexSource(a: Allocator, input: Str) !Str {
    if (input.len == 0) return "[]*";
    // compre reserves the last byte of re[MAXRE] for NUL. Count
    // bytes after translating awk escapes and empty expressions.
    var buf: [511]u8 = undefined;
    if (std.mem.findAny(u8, input, "[\\(") == null and std.mem.find(u8, input, "-]") == null) {
        if (input.len > buf.len) return error.PatternTooLong;
        return input;
    }
    var result = std.Io.Writer.fixed(&buf);
    translateRegex(&result, input) catch return error.PatternTooLong;
    return a.dupe(u8, result.buffered());
}

// quoted() silently drops ordinary escape bytes when the copy
// buffer fills. Hex escapes and unquoted bytes report overflow.
fn quotedByte(w: *std.Io.Writer, byte: u8) void {
    if (w.end < w.buffer.len) w.writeByte(byte) catch unreachable;
}

fn translateRegex(w: *std.Io.Writer, input: Str) !void {
    var s = input;
    var class = false;
    var first = false;
    while (s.len > 0) {
        const c = s[0];
        s = s[1..];
        if (c == '\\' and s.len > 0) {
            first = false;
            const escaped = s[0];
            s = s[1..];
            switch (escaped) {
                't' => quotedByte(w, '\t'),
                'n' => quotedByte(w, '\n'),
                'r' => quotedByte(w, '\r'),
                'b' => quotedByte(w, 8),
                'f' => quotedByte(w, 12),
                '0'...'7' => {
                    var n: u8 = escaped - '0';
                    for (0..2) |_| {
                        if (s.len == 0 or s[0] < '0' or s[0] > '7') break;
                        n = n *% 8 +% (s[0] - '0');
                        s = s[1..];
                    }
                    quotedByte(w, '\\');
                    quotedByte(w, n);
                },
                'x' => {
                    var n: u21 = 0;
                    for (0..4) |_| {
                        if (s.len == 0) break;
                        const digit = std.fmt.charToDigit(s[0], 16) catch break;
                        n = n * 16 + digit;
                        s = s[1..];
                    }
                    try w.writeByte('\\');
                    try @import("utf.zig").write(w, n);
                },
                else => {
                    quotedByte(w, '\\');
                    quotedByte(w, escaped);
                },
            }
        } else if (!class and (c == '(' or c == '[') and s.len > 0 and ((c == '(' and s[0] == ')') or (c == '[' and s[0] == ']'))) {
            try w.writeAll("[]*");
            s = s[1..];
        } else if (!class and c == '[') {
            class = true;
            first = true;
            try w.writeByte(c);
            if (s.len > 0 and s[0] == '^') {
                try w.writeByte('^');
                s = s[1..];
            }
        } else {
            if (c == '-' and ((class and first) or (s.len > 0 and s[0] == ']'))) try w.writeByte('\\');
            if (c == ']') class = false;
            first = false;
            try w.writeByte(c);
        }
    }
}

test "awk command-line assignments use qstring escapes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqual(@as(?usize, 3), assignment("_x9="));
    for ([_]Str{ "foo==1", "9x=y", "a-b=c", "noequal" }) |arg| {
        try std.testing.expect(assignment(arg) == null);
    }
    try std.testing.expectEqualStrings("x41\tavA\x08", try argument(a, "\\x41\\t\\a\\v\\101\\8\\000tail"));
    try std.testing.expectEqualStrings("A\t\x07\x0b", try decode(a, "\\x41\\t\\a\\v"));
}

test "awk counts translated regexp bytes before the terminating NUL" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const prefix: [511]u8 = @splat('a');
    try std.testing.expectEqualStrings(&prefix, try regexSource(a, &prefix ++ "\\t"));
    try std.testing.expectEqual(511, (try regexSource(a, prefix[0..508] ++ "()")).len);
    try std.testing.expectError(error.PatternTooLong, regexSource(a, prefix[0..509] ++ "()"));
    try std.testing.expectError(error.PatternTooLong, regexSource(a, prefix[0..510] ++ "\\x41"));
}
