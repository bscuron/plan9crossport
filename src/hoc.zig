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
    // hoc.y uses 100-byte buffers, including the terminating NUL. An
    // escape consumes one byte of the string budget after decoding.
    const max_token = 99;
    context: *Str,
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
            while (i < s.len and (std.ascii.isAlphanumeric(s[i]) or s[i] == '_')) {
                if (i == max_token) {
                    l.context.* = s[0..i];
                    return error.NameTooLong;
                }
                i += 1;
            }
            kind = .name;
        } else if (first == '"') {
            var decoded: std.ArrayList(u8) = .empty;
            while (i < s.len and s[i] != '"') : (i += 1) {
                var c = s[i];
                if (c == '\n') return error.MissingQuote;
                if (decoded.items.len == max_token) {
                    l.context.* = decoded.items;
                    return error.StringTooLong;
                }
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
            return .{ .kind = .string, .text = std.mem.sliceTo(decoded.items, 0) };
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
    const stack_limit = 150;
    lexer: Lexer,
    token: Token,
    // yaccpars starts with the initial state and the reduced list.
    // Each recursive parse retains the grammar symbols to its left:
    // one for a unary operator, two for "expr op", etc.
    depth: usize = 2,
    words: usize = 0,

    machine: *Machine,
    defining: ?Str = null,
    procedure: bool = false,

    // hoc.y emits instructions and their operands into a 2000-word
    // program. Each top-level statement reuses the space after progbase.
    fn emit(p: *Parser, count: usize) !void {
        p.words += count;
        if (p.machine.progbase + p.words > 2000) return error.ProgramTooBig;
    }

    fn init(machine: *Machine, arena: Allocator, text: Str) !Parser {
        var lexer = Lexer{ .rest = text, .arena = arena, .context = &machine.context };
        // Errors in the first token precede execute's lookahead correction.
        errdefer machine.source.line -|= std.mem.countScalar(u8, lexer.rest, '\n') + @as(usize, @intFromBool(machine.source.terminated));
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
        try p.emit(switch (n.kind) {
            .postfix => 2,
            .unary => if (eq(n.name, "++") or eq(n.name, "--")) @as(usize, 2) else 1,
            .binary, .ret => 1,
            .assignment => 3,
            else => 0,
        });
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

    // Include closing tokens and empty productions that shift after
    // a nested expression or statement has reduced to one symbol.
    fn checkStack(p: *const Parser, slots: usize) !void {
        if (p.depth + slots > stack_limit) return error.ParserStack;
    }

    fn call(p: *Parser, sym: Symbol) anyerror!*Node {
        const name = (try p.take()).text;
        try p.expect("(");
        var args: std.ArrayList(*Node) = .empty;
        const a = p.lexer.arena;
        if (sym == .read) {
            try args.append(a, try p.node(.{ .kind = .variable, .name = try p.ident() }));
        } else if (sym == .intrinsic) {
            try args.append(a, try p.expression(2, 1));
        } else if (!eq(p.token.text, ")")) {
            while (true) {
                try args.append(a, try p.expression(if (args.items.len == 0) 3 else 5, 1));
                if (!try p.accept(",")) break;
            }
        }
        const call_slots: usize = if (sym == .read or sym == .intrinsic) 4 else 5;
        try p.checkStack(call_slots);
        try p.emit(if (sym == .read or sym == .intrinsic) 2 else 3);
        try p.expect(")");
        return p.node(.{ .kind = .call, .name = name, .children = args.items });
    }

    fn expression(p: *Parser, pending: usize, min: u8) anyerror!*Node {
        try p.checkStack(pending + 1);
        p.depth += pending;
        defer p.depth -= pending;
        const token = p.token;
        var lhs: *Node = undefined;
        switch (token.kind) {
            .number => {
                // Constants reduce before the lexer reads a newline.
                try p.emit(2);
                _ = try p.take();
                lhs = try p.node(.{ .kind = .number, .value = token.value });
            },
            .name => switch (p.symbol()) {
                .keyword, .procedure => return error.Syntax,
                .function, .read, .intrinsic => |sym| lhs = try p.call(sym),
                .variable => {
                    _ = try p.take();
                    if (eq(p.token.text, "++") or eq(p.token.text, "--")) try p.checkStack(2);
                    if (try p.accept("++")) lhs = try p.node(.{ .kind = .postfix, .name = token.text, .value = 1 }) else if (try p.accept("--")) lhs = try p.node(.{ .kind = .postfix, .name = token.text, .value = -1 }) else {
                        // Assignment emits the variable push after its RHS.
                        if (p.token.kind != .operator or precedence(p.token.text) != 1) try p.emit(3);
                        lhs = try p.node(.{ .kind = .variable, .name = token.text });
                    }
                },
            },
            .operator => {
                if (token.text.len == 0 or std.mem.findScalar(u8, "(!+-", token.text[0]) == null) return error.Syntax;
                _ = try p.take();
                if (eq(token.text, "(")) {
                    lhs = try p.node(.{ .kind = .group, .children = &.{try p.expression(1, 1)} });
                    // The closing token shifts before (expr) reduces.
                    try p.checkStack(3);
                    try p.expect(")");
                } else if (eq(token.text, "++") or eq(token.text, "--")) {
                    try p.checkStack(2);
                    const variable = try p.node(.{ .kind = .variable, .name = try p.ident() });
                    lhs = try p.node(.{ .kind = .unary, .name = token.text, .children = &.{variable} });
                } else if (eq(token.text, "-") or eq(token.text, "!")) {
                    lhs = try p.node(.{ .kind = .unary, .name = token.text, .children = &.{try p.expression(1, 7)} });
                } else return error.Syntax;
            },
            else => return error.Syntax,
        }
        while (p.token.kind == .operator) {
            const op = p.token.text;
            const level = precedence(op);
            // hoc.y shifts an assignment operator immediately after VAR,
            // before reducing that variable to an expression. Thus 1+x=2
            // means 1+(x=2), including in high-precedence operands.
            if (level < min and !(level == 1 and lhs.kind == .variable)) break;
            _ = try p.take();
            if (level == 1 and lhs.kind != .variable) return error.Syntax;
            const rhs = try p.expression(2, if (level == 1 or level == 8) level else level + 1);
            lhs = try p.node(.{ .kind = if (level == 1) .assignment else .binary, .name = op, .children = &.{ lhs, rhs } });
        }
        return lhs;
    }

    fn statement(p: *Parser, pending: usize) anyerror!*Node {
        try p.checkStack(pending + 1);
        p.depth += pending;
        defer p.depth -= pending;
        var children: std.ArrayList(*Node) = .empty;
        const a = p.lexer.arena;
        if (try p.accept("{")) {
            try p.checkStack(3); // opening brace, stmtlist, closing brace
            while (!try p.accept("}")) {
                if (try p.accept("\n")) continue;
                try children.append(a, try p.statement(2));
            }
            return p.node(.{ .kind = .block, .children = children.items });
        }
        if (try p.accept("print")) {
            while (true) {
                const pending_print: usize = if (children.items.len == 0) 1 else 3;
                if (p.token.kind == .string) {
                    try p.checkStack(pending_print + 1);
                    try p.emit(2);
                }
                const item = if (p.token.kind == .string) try p.node(.{ .kind = .string, .name = (try p.take()).text }) else try p.expression(pending_print, 1);
                if (item.kind != .string) try p.emit(1); // prexpr
                try children.append(a, item);
                if (!try p.accept(",")) break;
            }
            return p.node(.{ .kind = .print, .children = children.items });
        }
        if (try p.accept("return")) {
            if (p.token.kind != .end and !eq(p.token.text, "\n") and !eq(p.token.text, "}") and !eq(p.token.text, "else")) try children.append(a, try p.expression(1, 1));
            if (p.defining == null) return error.ReturnOutside;
            return p.node(.{ .kind = .ret, .children = children.items });
        }
        if (try p.accept("for")) {
            try p.expect("(");
            try p.emit(5); // forcode and branch addresses
            const start = try p.expression(2, 1);
            try p.emit(1);
            try p.expect(";");
            const condition = try p.expression(4, 1);
            try p.emit(1);
            try p.expect(";");
            const update = try p.expression(6, 1);
            try p.emit(1);
            try p.expect(")");
            const body = try p.statement(8);
            try p.emit(1);
            try p.checkStack(10); // for header, stmt, end
            return p.node(.{ .kind = .for_loop, .children = &.{ start, condition, update, body } });
        }
        const conditional = try p.accept("if");
        if (conditional or try p.accept("while")) {
            try p.expect("(");
            try p.emit(if (conditional) 4 else 3);
            try children.append(a, try p.expression(2, 1));
            try p.emit(1); // STOP after each condition and branch
            try p.expect(")");
            try children.append(a, try p.statement(4));
            try p.emit(1);
            try p.checkStack(6); // if or while header, stmt, end
            if (conditional and try p.accept("else")) {
                try children.append(a, try p.statement(7));
                try p.emit(1);
                try p.checkStack(9); // else, stmt, end
            }
            return p.node(.{ .kind = if (conditional) .conditional else .loop, .children = children.items });
        }
        if (p.symbol() == .procedure) return p.call(.procedure);
        const expr = try p.expression(0, 1);
        try p.emit(1); // xpop or printtop
        return expr;
    }

    fn definition(p: *Parser, procedure: bool) !Function {
        var params: std.ArrayList(Str) = .empty;
        var seen: std.StringHashMapUnmanaged(usize) = .empty;
        defer seen.deinit(p.machine.gpa);
        var shadowed: std.ArrayList(usize) = .empty;
        try p.expect("(");
        if (!try p.accept(")")) {
            while (true) {
                // formals is right-recursive, retaining each "VAR ,".
                try p.checkStack(4 + 2 * params.items.len + 1);
                const param = try p.ident();
                if (try seen.fetchPut(p.machine.gpa, param, params.items.len)) |previous| {
                    try shadowed.append(p.lexer.arena, previous.value);
                }
                try params.append(p.lexer.arena, param);
                if (!try p.accept(",")) break;
            }
            try p.expect(")");
        }
        const body = try p.statement(6);
        if (p.token.kind != .end) return error.Syntax;
        return .{ .procedure = procedure, .params = params.items, .shadowed = shadowed.items, .body = body };
    }
};

const Intrinsic = enum { sin, cos, tan, atan, asin, acos, sinh, cosh, tanh, log, log10, exp, sqrt, int, abs };
fn builtin(name: Str, x: f64) !?f64 {
    const value = switch (std.meta.stringToEnum(Intrinsic, name) orelse return null) {
        // Only the library wrappers in hoc/math.c call errcheck. The
        // direct libm entries propagate NaN and infinity to the caller.
        .sin => return @sin(x),
        .cos => return @cos(x),
        .tan => return @tan(x),
        .atan => return std.math.atan(x),
        .asin => std.math.asin(x),
        .acos => std.math.acos(x),
        .sinh => std.math.sinh(x),
        .cosh => std.math.cosh(x),
        .tanh => return std.math.tanh(x),
        .log => @log(x),
        .log10 => @log10(x),
        .exp => @exp(x),
        .sqrt => @sqrt(x),
        .int => (if (x < -2147483648 or x > 2147483647) return error.IntDomain else @trunc(x)),
        .abs => return @abs(x),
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
    return_to: usize,
};
const Machine = struct {
    storage: Allocator,
    gpa: Allocator,
    out: *Io.Writer,
    progbase: usize = 0,
    vars: std.StringHashMapUnmanaged(f64) = .empty,
    functions: std.StringHashMapUnmanaged(Function) = .empty,
    scope: ?*Frame = null,
    context: Str = "",
    source: *Source,

    fn local(m: *Machine, key: Str) ?*f64 {
        var scope = m.scope;
        while (scope) |frame| {
            var i = frame.names.len;
            while (i != 0) {
                i -= 1;
                if (eq(frame.names[i], key)) return &frame.values[i];
            }
            scope = frame.parent;
        }
        return null;
    }
    // A compiled body can outlive a variable's redefinition as a function
    // or procedure. A formal bound by any active caller still shadows it.
    fn variable(m: *Machine, name: Str, comptime access: enum { load, assign }) !?*f64 {
        if (m.local(name)) |ptr| return ptr;
        if (m.functions.contains(name)) {
            m.context = name;
            return if (access == .load) error.NotVariable else error.AssignNonVariable;
        }
        return m.vars.getPtr(name);
    }
    fn set(m: *Machine, name: Str, value: f64) !void {
        if (m.local(name) orelse m.vars.getPtr(name)) |ptr| ptr.* = value else try m.vars.put(m.storage, try m.storage.dupe(u8, name), value);
    }
    fn get(m: *Machine, name: Str) !f64 {
        if (try m.variable(name, .load)) |ptr| return ptr.*;
        m.context = name;
        return error.Undefined;
    }

    fn leave(m: *Machine) void {
        const frame = m.scope.?;
        m.scope = frame.parent;
        m.gpa.free(frame.values);
    }

    fn print(m: *Machine, v: f64, terminator: u8) !void {
        var buf: [600]u8 = undefined;
        try m.out.writeAll(try (Format{ .precision = 17 }).render(&buf, if (v == 0) 0 else v));
        try m.out.writeByte(terminator);
    }

    // The original interpreter limits active calls and pending operands
    // independently. Keep AST traversal off the host stack so statement
    // nesting inside a recursive function does not consume either limit.
    const Task = struct {
        node: *Node,
        slot: usize,
        next: usize = 0,
    };

    fn eval(m: *Machine, root: *Node) !f64 {
        var frames: [100]Frame = undefined;
        var calls: usize = 0;
        defer while (m.scope != null) m.leave();
        var values: [256]f64 = @splat(0);
        var tasks: std.ArrayList(Task) = .empty;
        defer tasks.deinit(m.gpa);
        try tasks.append(m.gpa, .{ .node = root, .slot = 0 });
        var result: ?f64 = null;
        while (tasks.items.len != 0) {
            const task = &tasks.items[tasks.items.len - 1];
            const n = task.node;
            const c = n.children;
            const slot = task.slot;
            if (slot >= values.len) return error.Nesting;
            const value = &values[slot];
            const step = task.next;
            task.next += 1;
            var child: ?*Node = null;
            var dest = slot;
            switch (n.kind) {
                .number => value.* = n.value,
                .variable => value.* = try m.get(n.name),
                .string => try m.out.writeAll(n.name),
                .group => if (step == 0) {
                    child = c[0];
                },
                .binary => if (step < 2) {
                    child = c[step];
                    dest += step;
                } else {
                    m.context = "exponentiation";
                    value.* = try binary(n.name, value.*, values[slot + 1]);
                },
                .postfix => {
                    value.* = try m.get(n.name);
                    try m.set(n.name, value.* + n.value);
                },
                .unary => if (step == 0) {
                    child = c[0];
                } else if (eq(n.name, "-")) {
                    value.* = -value.*;
                } else if (eq(n.name, "!")) {
                    value.* = if (value.* == 0) 1 else 0;
                } else {
                    if (c[0].kind != .variable) return error.Syntax;
                    value.* += if (n.name[0] == '+') @as(f64, 1) else -1;
                    try m.set(c[0].name, value.*);
                },
                .assignment => if (step == 0) {
                    child = c[1];
                } else {
                    const key = c[0].name;
                    const target = try m.variable(key, .assign);
                    if (n.name.len == 2) {
                        const old = if (target) |ptr| ptr.* else 0;
                        value.* = switch (n.name[0]) {
                            '%' => try binary("%", @trunc(old), @trunc(value.*)),
                            '/' => old / value.*,
                            else => try binary(n.name[0..1], old, value.*),
                        };
                    }
                    if (target) |ptr| ptr.* = value.* else try m.set(key, value.*);
                },
                .print, .block => {
                    if (step > 0 and n.kind == .print and c[step - 1].kind != .string) try m.print(value.*, ' ');
                    if (step < c.len) child = c[step];
                },
                .conditional => if (step == 0) {
                    child = c[0];
                } else if (step == 1) {
                    if (value.* != 0) child = c[1] else if (c.len == 3) {
                        child = c[2];
                    }
                },
                .loop => if (step == 0) {
                    child = c[0];
                } else if (value.* != 0) {
                    child = c[1];
                    task.next = 0;
                },
                .for_loop => switch (step) {
                    0, 1 => child = c[step],
                    2 => if (value.* != 0) {
                        child = c[3];
                    },
                    else => {
                        child = c[2];
                        task.next = 1;
                    },
                },
                .call => if (eq(n.name, "read")) {
                    if (c.len != 1 or c[0].kind != .variable) return error.Syntax;
                    m.context = c[0].name;
                    const input = try m.source.readValue();
                    try m.set(c[0].name, input orelse 0);
                    value.* = if (input != null) 1 else 0;
                } else if (step < c.len) {
                    child = c[step];
                    dest += step;
                } else {
                    m.context = n.name;
                    if (step > c.len) {
                        calls -= 1;
                        m.leave();
                        if (m.functions.get(n.name).?.procedure) {
                            if (result != null) return error.ProcedureValue;
                            value.* = 0;
                        } else value.* = result orelse return error.NoValue;
                        result = null;
                    } else if (if (c.len == 1) try builtin(n.name, value.*) else null) |v| {
                        value.* = v;
                    } else {
                        const function = m.functions.get(n.name) orelse return error.Syntax;
                        if (calls == frames.len) return error.CallDepth;
                        if (c.len != function.params.len) return error.Arity;
                        const args = values[slot..][0..c.len];
                        // Repeated formals are bound and restored left to
                        // right, leaving the penultimate binding in scope.
                        for (function.shadowed) |i| try m.set(function.params[i], args[i]);
                        frames[calls] = .{
                            .names = function.params,
                            .values = try m.gpa.dupe(f64, args),
                            .parent = m.scope,
                            .return_to = tasks.items.len,
                        };
                        m.scope = &frames[calls];
                        calls += 1;
                        child = function.body;
                    }
                },
                .ret => {
                    const frame = m.scope orelse return error.ReturnOutside;
                    if (step == 0 and c.len != 0) {
                        child = c[0];
                    } else {
                        result = if (c.len != 0) value.* else null;
                        tasks.shrinkRetainingCapacity(frame.return_to);
                        continue;
                    }
                },
            }
            if (child) |next| {
                try tasks.append(m.gpa, .{ .node = next, .slot = dest });
            } else _ = tasks.pop();
        }
        return values[0];
    }

    fn execute(m: *Machine, a: Allocator, text: Str) !void {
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
                try parser.emit(1); // implicit procret
                m.progbase += parser.words;
                try m.functions.put(m.storage, name, function);
                return;
            }
            const stmt = try parser.statement(0);
            if (parser.token.kind != .end) return error.Syntax;
            try parser.emit(1); // STOP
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
            error.NotVariable => std.debug.print("attempt to evaluate non-variable {s}", .{m.context}),
            error.AssignNonVariable => std.debug.print("assignment to non-variable {s}", .{m.context}),
            error.Undefined => std.debug.print("undefined variable {s}", .{m.context}),
            error.DivZero => std.debug.print("division by zero", .{}),
            error.ProgramTooBig => std.debug.print("program too big", .{}),
            error.ParserStack => std.debug.print("yacc stack overflow", .{}),
            error.Nesting => std.debug.print("stack too deep", .{}),
            error.IntDomain => std.debug.print("argument out of domain", .{}),
            error.Domain => std.debug.print("{s} argument out of domain", .{m.context}),
            error.Range => std.debug.print("{s} result out of range", .{m.context}),
            error.CallDepth => std.debug.print("{s} call nested too deeply", .{m.context}),
            error.Arity => std.debug.print("{s} called with wrong number of arguments", .{m.context}),
            error.NoValue => std.debug.print("{s} (func) returns no value", .{m.context}),
            error.ProcedureValue => std.debug.print("{s} (proc) returns value", .{m.context}),
            error.ReturnOutside => std.debug.print("return used outside definition", .{}),
            error.NameTooLong => std.debug.print("name too long {s}", .{m.context}),
            error.StringTooLong => {
                var buf: [Lexer.max_token * 3]u8 = undefined;
                var out = Io.Writer.fixed(&buf);
                @import("utf.zig").writeFmtString(&out, m.context) catch unreachable;
                std.debug.print("string too long {s}", .{out.buffered()});
            },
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
            var bio = @import("bio.zig").Biobuf{ .reader = in };
            if (try bio.getd()) |value| return value;
            _ = try s.advance();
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

test "hoc checks redefined variables after restoring caller bindings" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var input = Io.Reader.fixed("");
    var source = Source{ .io = t.io, .program = "hoc", .gpa = t.allocator, .args = &.{}, .stdin = &input };
    var out = Io.Writer.Allocating.init(a);
    var m = Machine{ .storage = a, .gpa = t.allocator, .source = &source, .out = &out.writer };
    try m.execute(a, "x=7");
    try m.execute(a, "func use() return x++");
    try m.execute(a, "func setx() return x+=4");
    try m.execute(a, "func caller(x) return setx()+use()");
    try m.execute(a, "func x() return 2");
    try m.execute(a, "caller(4)");
    try t.expectError(error.NotVariable, m.execute(a, "use()"));
    try t.expectError(error.AssignNonVariable, m.execute(a, "setx()"));
    try m.execute(a, "x()");
    try t.expectEqualStrings("16\n2\n", out.written());
}

test "hoc counts function frames independently of pending operands" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var input = Io.Reader.fixed("");
    var source = Source{ .io = t.io, .program = "hoc", .gpa = t.allocator, .args = &.{}, .stdin = &input };
    var out = Io.Writer.Allocating.init(a);
    var m = Machine{ .storage = a, .gpa = t.allocator, .source = &source, .out = &out.writer };
    try m.execute(a, "n=42");
    try m.execute(a, "func f(n) if(n<=0) return 1 else return 1+f(n-1)");
    try m.execute(a, "f(99)");
    try t.expectError(error.CallDepth, m.execute(a, "f(100)"));
    try t.expectEqualStrings("f", m.context);
    try t.expect(m.scope == null);
    try m.execute(a, "func g(n) if(n<=0) return 1 else return 1+(2+(3+g(n-1)))");
    try t.expectError(error.Nesting, m.execute(a, "g(93)"));
    try t.expect(m.scope == null);
    try m.execute(a, "n");
    try t.expectEqualStrings("100\n42\n", out.written());
}

test "hoc preserves nonfinite values from direct intrinsics and prints zero without a sign" {
    const gpa = std.testing.allocator;
    var in = Io.Reader.fixed("x=1\nx/=0\nabs(x)\nsin(x)\ny=0\ny/=0\ntanh(y)\n-0\n0*(-1)\n");
    var out = Io.Writer.Allocating.init(gpa);
    defer out.deinit();
    try interpret(std.testing.io, gpa, "hoc", &.{}, &in, &out.writer);
    try std.testing.expectEqualStrings("+Inf\nNaN\nNaN\n0\n0\n", out.written());
    try std.testing.expectError(error.Domain, builtin("sqrt", -1));
    try std.testing.expectError(error.Range, builtin("log", 0));
}
