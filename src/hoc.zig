const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const Args = []const [:0]const u8;
const Allocator = std.mem.Allocator;
const Format = @import("floatfmt.zig").Format;
fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}

const Token = struct {
    kind: enum { number, name, string, operator, end },
    text: Str,
    value: f64 = 0,
};

const charstod = @import("charstod.zig");

const Lexer = struct {
    rest: Str,
    arena: Allocator,

    fn next(l: *Lexer) !Token {
        while (true) {
            l.rest = std.mem.trimStart(u8, l.rest, " \t\r");
            if (l.rest.len == 0) return .{ .kind = .end, .text = "" };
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
        const first = s[0];
        var i: usize = 1;
        var kind: @FieldType(Token, "kind") = .operator;
        if (std.ascii.isDigit(first) or first == '.') {
            var in = Io.Reader.fixed(s);
            const value = try charstod.read(&in);
            l.rest = s[in.seek..];
            return .{ .kind = .number, .text = s[0..in.seek], .value = value };
        } else if (std.ascii.isAlphabetic(first) or first == '_') {
            while (i < s.len and (std.ascii.isAlphanumeric(s[i]) or s[i] == '_')) i += 1;
            kind = .name;
        } else if (first == '"') {
            var decoded: std.ArrayList(u8) = .empty;
            while (i < s.len and s[i] != '"') : (i += 1) {
                var c = s[i];
                if (c == '\n') return error.MissingQuote;
                if (c == '\\') {
                    i += 1;
                    if (i == s.len) return error.MissingQuote;
                    c = switch (s[i]) {
                        'b' => 8,
                        'f' => 12,
                        'n' => '\n',
                        'r' => '\r',
                        't' => '\t',
                        else => s[i],
                    };
                }
                try decoded.append(l.arena, c);
            }
            if (i == s.len) return error.MissingQuote;
            l.rest = s[i + 1 ..];
            return .{ .kind = .string, .text = decoded.items };
        } else if (s.len >= 2 and ((s[1] == '=' and std.mem.findScalar(u8, "+-*/%><=!", first) != null) or (s[1] == first and std.mem.findScalar(u8, "+-|&", first) != null))) i = 2;
        l.rest = s[i..];
        return .{ .kind = kind, .text = s[0..i] };
    }
};

const Node = struct {
    kind: enum { number, variable, string, binary, unary, assignment, postfix, call, print, block, conditional, loop, for_loop, ret, group },
    name: Str = "",
    value: f64 = 0,
    children: []const *Node = &.{},
};

const Function = struct {
    procedure: bool,
    params: []const Str,
    shadowed: []const usize,
    body: *Node,
};

const Parser = struct {
    lexer: Lexer,
    token: Token,
    depth: usize = 0,

    machine: *Machine,
    defining: ?Str = null,
    procedure: bool = false,

    fn init(machine: *Machine, arena: Allocator, text: Str) !Parser {
        var lexer = Lexer{ .rest = text, .arena = arena };
        return .{ .machine = machine, .token = try lexer.next(), .lexer = lexer };
    }
    fn take(p: *Parser) !Token {
        const t = p.token;
        p.token = try p.lexer.next();
        return t;
    }
    fn accept(p: *Parser, text: Str) !bool {
        if (p.token.kind == .string or !eq(p.token.text, text)) return false;
        _ = try p.take();
        return true;
    }
    fn expect(p: *Parser, text: Str) !void {
        if (!try p.accept(text)) return error.Syntax;
    }
    const Symbol = enum { variable, function, procedure, intrinsic, keyword, read };
    fn symbol(p: *Parser) Symbol {
        if (p.token.kind != .name) return .keyword;
        const name = p.token.text;
        if (p.defining) |self| {
            if (eq(name, self)) return if (p.procedure) .procedure else .function;
        }
        if (p.machine.functions.get(name)) |func| return if (func.procedure) .procedure else .function;
        if (eq(name, "read")) return .read;
        for ([_]Str{ "proc", "func", "return", "if", "else", "while", "for", "print" }) |kw| {
            if (eq(name, kw)) return .keyword;
        }
        if (std.meta.stringToEnum(Intrinsic, name) != null) return .intrinsic;
        return .variable;
    }

    fn ident(p: *Parser) !Str {
        if (p.symbol() != .variable) return error.Syntax;
        return (try p.take()).text;
    }
    fn node(p: *Parser, n: Node) !*Node {
        const result = try p.lexer.arena.create(Node);
        result.* = n;
        result.children = try p.lexer.arena.dupe(*Node, n.children);
        return result;
    }

    fn precedence(op: Str) u8 {
        if (op.len == 0) return 0;
        if (eq(op, "||")) return 2;
        if (eq(op, "&&")) return 3;
        if (eq(op, "==") or eq(op, "!=") or op[0] == '>' or op[0] == '<') return 4;
        if (op[op.len - 1] == '=') return 1;
        if (eq(op, "+") or eq(op, "-")) return 5;
        if (eq(op, "*") or eq(op, "/") or eq(op, "%")) return 6;
        if (eq(op, "^")) return 8;
        return 0;
    }

    fn call(p: *Parser, sym: Symbol) anyerror!*Node {
        const name = (try p.take()).text;
        try p.expect("(");
        var args: std.ArrayList(*Node) = .empty;
        const a = p.lexer.arena;
        if (sym == .read) {
            try args.append(a, try p.node(.{ .kind = .variable, .name = try p.ident() }));
        } else if (sym == .intrinsic) {
            try args.append(a, try p.expression(1));
        } else if (!eq(p.token.text, ")")) {
            while (true) {
                try args.append(a, try p.expression(1));
                if (!try p.accept(",")) break;
            }
        }
        try p.expect(")");
        return p.node(.{ .kind = .call, .name = name, .children = args.items });
    }

    fn expression(p: *Parser, min: u8) anyerror!*Node {
        if (p.depth >= 128) return error.Nesting;
        p.depth += 1;
        defer p.depth -= 1;
        const token = p.token;
        var lhs: *Node = undefined;
        switch (token.kind) {
            .number => {
                _ = try p.take();
                lhs = try p.node(.{ .kind = .number, .value = token.value });
            },
            .name => switch (p.symbol()) {
                .keyword, .procedure => return error.Syntax,
                .function, .read, .intrinsic => |sym| lhs = try p.call(sym),
                .variable => {
                    _ = try p.take();
                    if (try p.accept("++")) lhs = try p.node(.{ .kind = .postfix, .name = token.text, .value = 1 }) else if (try p.accept("--")) lhs = try p.node(.{ .kind = .postfix, .name = token.text, .value = -1 }) else lhs = try p.node(.{ .kind = .variable, .name = token.text });
                },
            },
            .operator => {
                if (token.text.len == 0 or std.mem.findScalar(u8, "(!+-", token.text[0]) == null) return error.Syntax;
                _ = try p.take();
                if (eq(token.text, "(")) {
                    lhs = try p.node(.{ .kind = .group, .children = &.{try p.expression(1)} });
                    try p.expect(")");
                } else if (eq(token.text, "++") or eq(token.text, "--")) {
                    const variable = try p.node(.{ .kind = .variable, .name = try p.ident() });
                    lhs = try p.node(.{ .kind = .unary, .name = token.text, .children = &.{variable} });
                } else if (eq(token.text, "-") or eq(token.text, "!")) {
                    lhs = try p.node(.{ .kind = .unary, .name = token.text, .children = &.{try p.expression(7)} });
                } else return error.Syntax;
            },
            else => return error.Syntax,
        }
        while (p.token.kind == .operator) {
            const op = p.token.text;
            const level = precedence(op);
            if (level < min) break;
            _ = try p.take();
            if (level == 1 and lhs.kind != .variable) return error.Syntax;
            const rhs = try p.expression(if (level == 1 or level == 8) level else level + 1);
            lhs = try p.node(.{ .kind = if (level == 1) .assignment else .binary, .name = op, .children = &.{ lhs, rhs } });
        }
        return lhs;
    }

    fn statement(p: *Parser) anyerror!*Node {
        if (p.depth >= 128) return error.Nesting;
        p.depth += 1;
        defer p.depth -= 1;
        var children: std.ArrayList(*Node) = .empty;
        const a = p.lexer.arena;
        if (try p.accept("{")) {
            while (!try p.accept("}")) {
                if (try p.accept("\n")) continue;
                try children.append(a, try p.statement());
            }
            return p.node(.{ .kind = .block, .children = children.items });
        }
        if (try p.accept("print")) {
            while (true) {
                const item = if (p.token.kind == .string) try p.node(.{ .kind = .string, .name = (try p.take()).text }) else try p.expression(1);
                try children.append(a, item);
                if (!try p.accept(",")) break;
            }
            return p.node(.{ .kind = .print, .children = children.items });
        }
        if (try p.accept("return")) {
            if (p.token.kind != .end and !eq(p.token.text, "\n") and !eq(p.token.text, "}") and !eq(p.token.text, "else")) try children.append(a, try p.expression(1));
            if (p.defining == null) return error.ReturnOutside;
            return p.node(.{ .kind = .ret, .children = children.items });
        }
        if (try p.accept("for")) {
            try p.expect("(");
            const start = try p.expression(1);
            try p.expect(";");
            const condition = try p.expression(1);
            try p.expect(";");
            const update = try p.expression(1);
            try p.expect(")");
            return p.node(.{ .kind = .for_loop, .children = &.{ start, condition, update, try p.statement() } });
        }
        const conditional = try p.accept("if");
        if (conditional or try p.accept("while")) {
            try p.expect("(");
            try children.append(a, try p.expression(1));
            try p.expect(")");
            try children.append(a, try p.statement());
            if (conditional and try p.accept("else")) try children.append(a, try p.statement());
            return p.node(.{ .kind = if (conditional) .conditional else .loop, .children = children.items });
        }
        if (p.symbol() == .procedure) return p.call(.procedure);
        return p.expression(1);
    }

    fn definition(p: *Parser, procedure: bool) !Function {
        var params: std.ArrayList(Str) = .empty;
        var seen: std.StringHashMapUnmanaged(usize) = .empty;
        defer seen.deinit(p.machine.gpa);
        var shadowed: std.ArrayList(usize) = .empty;
        try p.expect("(");
        if (!try p.accept(")")) {
            while (true) {
                const param = try p.ident();
                if (try seen.fetchPut(p.machine.gpa, param, params.items.len)) |previous| {
                    try shadowed.append(p.lexer.arena, previous.value);
                }
                try params.append(p.lexer.arena, param);
                if (!try p.accept(",")) break;
            }
            try p.expect(")");
        }
        const body = try p.statement();
        if (p.token.kind != .end) return error.Syntax;
        return .{ .procedure = procedure, .params = params.items, .shadowed = shadowed.items, .body = body };
    }
};

const Intrinsic = enum { sin, cos, tan, atan, asin, acos, sinh, cosh, tanh, log, log10, exp, sqrt, int, abs };
fn builtin(name: Str, x: f64) !?f64 {
    const value = switch (std.meta.stringToEnum(Intrinsic, name) orelse return null) {
        .sin => @sin(x),
        .cos => @cos(x),
        .tan => @tan(x),
        .atan => std.math.atan(x),
        .asin => std.math.asin(x),
        .acos => std.math.acos(x),
        .sinh => std.math.sinh(x),
        .cosh => std.math.cosh(x),
        .tanh => std.math.tanh(x),
        .log => @log(x),
        .log10 => @log10(x),
        .exp => @exp(x),
        .sqrt => @sqrt(x),
        .int => (if (x < -2147483648 or x > 2147483647) return error.IntDomain else @trunc(x)),
        .abs => @abs(x),
    };
    if (std.math.isNan(value)) return error.Domain;
    if (std.math.isInf(value)) return error.Range;
    return value;
}

fn binary(op: Str, a: f64, b: f64) !f64 {
    if (eq(op, "+")) return a + b;
    if (eq(op, "-")) return a - b;
    if (eq(op, "*")) return a * b;
    if (eq(op, "/") or eq(op, "%")) {
        if (b == 0) return error.DivZero;
        return if (op[0] == '/') a / b else @rem(a, b);
    }
    if (eq(op, "^")) {
        const result = std.math.pow(f64, a, b);
        if (std.math.isNan(result)) return error.Domain;
        if (std.math.isInf(result)) return error.Range;
        return result;
    }
    const yes = if (eq(op, "==")) a == b else if (eq(op, "!=")) a != b else if (eq(op, ">")) a > b else if (eq(op, ">=")) a >= b else if (eq(op, "<")) a < b else if (eq(op, "<=")) a <= b else if (eq(op, "&&")) a != 0 and b != 0 else if (eq(op, "||")) a != 0 or b != 0 else return error.Syntax;
    return if (yes) 1 else 0;
}

const Frame = struct {
    names: []const Str,
    values: []f64,
    parent: ?*Frame,
};
const Machine = struct {
    storage: Allocator,
    gpa: Allocator,
    out: *Io.Writer,
    vars: std.StringHashMapUnmanaged(f64) = .empty,
    functions: std.StringHashMapUnmanaged(Function) = .empty,
    scope: ?*Frame = null,
    depth: usize = 0,
    returning: bool = false,
    result: ?f64 = null,
    context: Str = "",
    source: *Source,

    fn variable(m: *Machine, key: Str) ?*f64 {
        var scope = m.scope;
        while (scope) |frame| {
            var i = frame.names.len;
            while (i != 0) {
                i -= 1;
                if (eq(frame.names[i], key)) return &frame.values[i];
            }
            scope = frame.parent;
        }
        return m.vars.getPtr(key);
    }
    fn set(m: *Machine, name: Str, value: f64) !void {
        if (m.variable(name)) |ptr| ptr.* = value else try m.vars.put(m.storage, try m.storage.dupe(u8, name), value);
    }
    fn get(m: *Machine, name: Str) !f64 {
        if (m.variable(name)) |ptr| return ptr.*;
        m.context = name;
        return error.Undefined;
    }

    fn call(m: *Machine, node: *Node) anyerror!f64 {
        const name = node.name;
        const args = node.children;
        if (eq(name, "read")) {
            if (args.len != 1 or args[0].kind != .variable) return error.Syntax;
            m.context = args[0].name;
            const value = try m.source.readValue();
            try m.set(args[0].name, value orelse 0);
            return if (value != null) 1 else 0;
        }
        const values = try m.gpa.alloc(f64, args.len);
        defer m.gpa.free(values);
        for (args, values) |arg, *value| value.* = try m.eval(arg);
        m.context = name;
        if (values.len == 1) if (try builtin(name, values[0])) |value| return value;
        const function = m.functions.get(name) orelse return error.Syntax;
        if (args.len != function.params.len) return error.Arity;
        // hoc binds and restores formals left to right. With repeated names
        // the last binding wins, and the penultimate value survives the call.
        for (function.shadowed) |i| try m.set(function.params[i], values[i]);
        var frame = Frame{ .names = function.params, .values = values, .parent = m.scope };
        m.scope = &frame;
        defer m.scope = frame.parent;
        _ = try m.eval(function.body);
        m.returning = false;
        const result = m.result;
        m.result = null;
        m.context = name;
        if (function.procedure) {
            if (result != null) return error.ProcedureValue;
            return 0;
        }
        return result orelse error.NoValue;
    }

    fn print(m: *Machine, v: f64, terminator: u8) !void {
        var buf: [600]u8 = undefined;
        try m.out.writeAll(try (Format{ .precision = 17 }).render(&buf, v));
        try m.out.writeByte(terminator);
    }

    fn eval(m: *Machine, n: *Node) anyerror!f64 {
        if (m.depth >= 256) return error.Nesting;
        m.depth += 1;
        defer m.depth -= 1;
        const c = n.children;
        switch (n.kind) {
            .number => return n.value,
            .variable => return m.get(n.name),
            .string => try m.out.writeAll(n.name),
            .group => return m.eval(c[0]),
            .call => return m.call(n),
            .binary => {
                const a = try m.eval(c[0]);
                const b = try m.eval(c[1]);
                m.context = "exponentiation";
                return binary(n.name, a, b);
            },
            .postfix => {
                const old = try m.get(n.name);
                try m.set(n.name, old + n.value);
                return old;
            },
            .unary => {
                const value = try m.eval(c[0]);
                if (eq(n.name, "-")) return -value;
                if (eq(n.name, "!")) return if (value == 0) 1 else 0;
                if (c[0].kind != .variable) return error.Syntax;
                const updated = if (n.name[0] == '+') value + 1 else value - 1;
                try m.set(c[0].name, updated);
                return updated;
            },
            .assignment => {
                const key = c[0].name;
                var value = try m.eval(c[1]);
                if (n.name.len == 2) {
                    // Compound assignments operate directly on a symbol's
                    // zero-initialized value, including floating point /=.
                    const old = if (m.variable(key)) |ptr| ptr.* else 0;
                    value = switch (n.name[0]) {
                        '%' => try binary("%", @trunc(old), @trunc(value)),
                        '/' => old / value,
                        else => try binary(n.name[0..1], old, value),
                    };
                }
                try m.set(key, value);
                return value;
            },
            .print => for (c) |item| {
                const v = try m.eval(item);
                if (item.kind != .string) try m.print(v, ' ');
            },
            .block => for (c) |stmt| {
                _ = try m.eval(stmt);
                if (m.returning) break;
            },
            .conditional => {
                if (try m.eval(c[0]) != 0) _ = try m.eval(c[1]) else if (c.len == 3) _ = try m.eval(c[2]);
            },
            .loop => {
                while (try m.eval(c[0]) != 0) {
                    _ = try m.eval(c[1]);
                    if (m.returning) break;
                }
            },
            .for_loop => {
                _ = try m.eval(c[0]);
                while (try m.eval(c[1]) != 0) {
                    _ = try m.eval(c[3]);
                    if (m.returning) break;
                    _ = try m.eval(c[2]);
                }
            },
            .ret => {
                if (m.scope == null) return error.ReturnOutside;
                m.result = if (c.len != 0) try m.eval(c[0]) else null;
                m.returning = true;
            },
        }
        return 0;
    }

    fn execute(m: *Machine, a: Allocator, text: Str) !void {
        m.returning = false;
        m.result = null;
        m.context = "";
        var parser = try Parser.init(m, a, text);
        if (parser.token.kind == .end) return;
        if (!m.source.terminated) return error.Syntax;
        const root = blk: {
            errdefer {
                // The physical reader has already consumed all lines of the block.
                // A parser error is reported at its lookahead token instead.
                m.source.line -|= std.mem.countScalar(u8, parser.lexer.rest, '\n') + @as(usize, @intFromBool(parser.token.kind != .end));
            }
            if (parser.token.kind == .name and (eq(parser.token.text, "func") or eq(parser.token.text, "proc"))) {
                parser = try Parser.init(m, m.storage, try m.storage.dupe(u8, text));
                parser.procedure = eq((try parser.take()).text, "proc");
                switch (parser.symbol()) {
                    .variable, .function, .procedure => {},
                    else => return error.Syntax,
                }
                const name = (try parser.take()).text;
                parser.defining = name;
                const function = try parser.definition(parser.procedure);
                try m.functions.put(m.storage, name, function);
                return;
            }
            const stmt = try parser.statement();
            if (parser.token.kind != .end) return error.Syntax;
            break :blk stmt;
        };
        const value = try m.eval(root);
        switch (root.kind) {
            .assignment, .print, .block, .conditional, .loop, .for_loop, .ret => return,
            .call => if (m.functions.get(root.name)) |func| {
                if (func.procedure) return;
            },
            else => {},
        }
        try m.set("_", value);
        try m.print(value, '\n');
    }

    fn report(m: *Machine, err: anyerror) void {
        std.debug.print("{s}: ", .{m.source.program});
        switch (err) {
            error.Undefined => std.debug.print("undefined variable {s}", .{m.context}),
            error.DivZero => std.debug.print("division by zero", .{}),
            error.Nesting => std.debug.print("stack too deep", .{}),
            error.IntDomain => std.debug.print("argument out of domain", .{}),
            error.Domain => std.debug.print("{s} argument out of domain", .{m.context}),
            error.Range => std.debug.print("{s} result out of range", .{m.context}),
            error.Arity => std.debug.print("{s} called with wrong number of arguments", .{m.context}),
            error.NoValue => std.debug.print("{s} (func) returns no value", .{m.context}),
            error.ProcedureValue => std.debug.print("{s} (proc) returns value", .{m.context}),
            error.ReturnOutside => std.debug.print("return used outside definition", .{}),
            error.MissingQuote => std.debug.print("missing quote ", .{}),
            error.NonNumber => std.debug.print("non-number read into {s}", .{m.context}),
            else => std.debug.print("syntax error", .{}),
        }
        if (m.source.name) |name| std.debug.print(" in {s}", .{name});
        std.debug.print(" near line {d}\n", .{m.source.line});
    }
};

const Source = struct {
    io: Io,
    gpa: Allocator,
    args: Args,
    stdin: *Io.Reader,
    file: ?Io.File = null,
    file_reader: Io.File.Reader = undefined,
    buf: [16384]u8 = undefined,
    expr: ?[]u8 = null,
    expr_reader: Io.Reader = undefined,
    input: ?*Io.Reader = null,
    terminated: bool = true,
    line: usize = 1,
    name: ?Str = null,
    program: Str,

    fn close(s: *Source) void {
        if (s.file) |f| f.close(s.io);
        if (s.expr) |e| s.gpa.free(e);
        s.file = null;
        s.expr = null;
        s.input = null;
    }
    fn advance(s: *Source) !bool {
        s.close();
        while (s.args.len > 0) {
            const arg = s.args[0];
            s.args = s.args[1..];
            s.line = 1;
            s.name = arg;
            if (eq(arg, "-")) {
                s.name = null;
                s.input = s.stdin;
            } else if (std.mem.startsWith(u8, arg, "-e")) {
                const expression = if (arg.len > 2) arg[2..] else blk: {
                    if (s.args.len == 0) {
                        std.debug.print("{s}: no argument for -e\n", .{s.program});
                        return false;
                    }
                    const txt = s.args[0];
                    s.args = s.args[1..];
                    break :blk txt;
                };
                s.expr = try std.mem.concat(s.gpa, u8, &.{ expression, "\n" });
                s.expr_reader = Io.Reader.fixed(s.expr.?);
                s.input = &s.expr_reader;
            } else {
                s.file = Io.Dir.cwd().openFile(s.io, arg, .{}) catch {
                    std.debug.print("{s}: can't open {s}\n", .{ s.program, arg });
                    continue;
                };
                s.file_reader = s.file.?.readerStreaming(s.io, &s.buf);
                s.input = &s.file_reader.interface;
            }
            return true;
        }
        return false;
    }

    fn readValue(s: *Source) !?f64 {
        while (s.input) |in| {
            const c = in.peekByte() catch |err| switch (err) {
                error.EndOfStream => {
                    _ = try s.advance();
                    continue;
                },
                else => return err,
            };
            if (c == ' ' or c == '\t') {
                in.toss(1);
                continue;
            }
            if (std.mem.findScalar(u8, "+-.0123456789", c) == null) return error.NonNumber;
            const value = try charstod.read(in);
            // Bgetd needs a terminator to commit a number at a file boundary.
            _ = in.peekByte() catch |err| switch (err) {
                error.EndOfStream => {
                    _ = try s.advance();
                    continue;
                },
                else => return err,
            };
            return value;
        }
        return null;
    }

    fn statement(s: *Source, a: Allocator) !?Str {
        const in = s.input orelse return null;
        // A physical line may exceed the file reader's buffer. Keep newlines
        // inside blocks for the parser, dropping only the final terminator.
        var text = Io.Writer.Allocating.init(a);
        var braces: usize = 0;
        while (true) {
            const start = text.written().len;
            _ = try in.streamDelimiterEnding(&text.writer, '\n');
            s.terminated = in.bufferedLen() != 0;
            if (!s.terminated) return if (text.written().len == 0) null else text.written();
            in.toss(1);
            s.line += 1;
            const line = text.written()[start..];
            var quoted = false;
            var escaped = false;
            for (line) |c| {
                if (escaped) {
                    escaped = false;
                    continue;
                }
                if (c == '\\') {
                    escaped = true;
                    continue;
                }
                if (c == '"') quoted = !quoted;
                if (!quoted) {
                    if (c == '#') break;
                    if (c == '{') braces += 1;
                    if (c == '}') braces -|= 1;
                }
            }
            if (quoted) return text.written();
            if (braces == 0 and !escaped) return text.written();
            try text.writer.writeByte('\n');
        }
    }
};

fn interpret(io: Io, gpa: Allocator, program: Str, args: Args, in: *Io.Reader, out: *Io.Writer) !void {
    var storage = std.heap.ArenaAllocator.init(gpa);
    defer storage.deinit();
    var source = Source{ .io = io, .program = program, .gpa = gpa, .args = if (args.len == 0) &.{"-"} else args, .stdin = in };
    defer source.close();
    var m = Machine{ .storage = storage.allocator(), .gpa = gpa, .source = &source, .out = out };
    try m.set("PI", std.math.pi);
    try m.set("E", std.math.e);
    try m.set("DEG", 180.0 / std.math.pi);
    try m.set("GAMMA", 0.57721566490153286060);
    try m.set("PHI", 1.61803398874989484820);
    while (try source.advance()) {
        while (true) {
            var scratch = std.heap.ArenaAllocator.init(gpa);
            defer scratch.deinit();
            const text = try source.statement(scratch.allocator()) orelse break;
            m.execute(scratch.allocator(), text) catch |err| switch (err) {
                error.OutOfMemory, error.WriteFailed, error.ReadFailed => return err,
                else => {
                    m.report(err);
                    if (source.name != null) break;
                    in.toss(in.bufferedLen());
                },
            };
            try out.flush();
        }
    }
}

pub fn run(io: Io, gpa: Allocator, program: Str, args: Args, out: *Io.Writer) !u8 {
    var buf: [16384]u8 = undefined;
    var in = Io.File.stdin().readerStreaming(io, &buf);
    try interpret(io, gpa, program, args, &in.interface, out);
    return 0;
}

test "hoc definitions, recursion, loops, precedence and previous value" {
    const gpa = std.testing.allocator;
    var in = Io.Reader.fixed("func fact(n) {\nif(n<2) return 1\nreturn n*fact(n-1)\n}\nfor(i=1;i<5;i++) print fact(i)\nprint \"\\n\"\n2^3^2\n_+1\n");
    var out = Io.Writer.Allocating.init(gpa);
    defer out.deinit();
    try interpret(std.testing.io, gpa, "hoc", &.{ "-e", "x=3", "-ex++", "-e", "x", "-" }, &in, &out.writer);
    try std.testing.expectEqualStrings("3\n4\n1 2 6 24 \n512\n513\n", out.written());
}

test "hoc block line breaks, bare returns and prefix increment before exponentiation" {
    const gpa = std.testing.allocator;
    var in = Io.Reader.fixed(
        \\proc p() {
        \\return # no value
        \\print 4
        \\}
        \\p()
        \\x=2
        \\++x^2
        \\{
        \\print 1
        \\-2
        \\print "x",x,"\n"
        \\}
        \\1+\
        \\2
        \\
    );
    var out = Io.Writer.Allocating.init(gpa);
    defer out.deinit();
    try interpret(std.testing.io, gpa, "hoc", &.{}, &in, &out.writer);
    try std.testing.expectEqualStrings("9\n1 x3 \n3\n", out.written());
}

test "hoc read leaves following operators for the next statement" {
    const gpa = std.testing.allocator;
    var in = Io.Reader.fixed("read(x)\n1.2E-2-3\nx\nread(x)\n123");
    var out = Io.Writer.Allocating.init(gpa);
    defer out.deinit();
    try interpret(std.testing.io, gpa, "hoc", &.{}, &in, &out.writer);
    try std.testing.expectEqualStrings("1\n-3\n0.012\n0\n", out.written());
}

test "hoc decimal input and lib9 round-trip formatting" {
    const gpa = std.testing.allocator;
    var in = Io.Reader.fixed("1.23456789012345678\n8.2135123477802658964e-134\n8.8096357947470369815e+160\n");
    var out = Io.Writer.Allocating.init(gpa);
    defer out.deinit();
    try interpret(std.testing.io, gpa, "hoc", &.{}, &in, &out.writer);
    try std.testing.expectEqualStrings("1.2345678901234566\n8.21351234778027e-134\n8.809635794747038e+160\n", out.written());
}

test "hoc compound assignments and repeated formal bindings" {
    const gpa = std.testing.allocator;
    var in = Io.Reader.fixed(
        \\p+=3
        \\p
        \\x=1
        \\x/=0
        \\x
        \\q=3
        \\func f(q,q) return q
        \\f(1,2)
        \\q
        \\
    );
    var out = Io.Writer.Allocating.init(gpa);
    defer out.deinit();
    try interpret(std.testing.io, gpa, "hoc", &.{}, &in, &out.writer);
    try std.testing.expectEqualStrings("3\n+Inf\n2\n1\n", out.written());
}
