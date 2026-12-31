// Compile the Plan 9 bc grammar to dc instructions. Both -c and normal
// execution use the same compiler, including for the bundled math library.
const std = @import("std");
const Io = std.Io;
const Machine = @import("dc.zig").Machine;
const Str = []const u8;
const Allocator = std.mem.Allocator;
const Args = []const [:0]const u8;

fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}

fn digit(c: u8) bool {
    return std.ascii.isDigit(c) or (c >= 'A' and c <= 'F');
}

const Lexer = struct {
    text: Str,
    a: Allocator,
    digit_tail: ?Str = null,
    final: bool = false,

    // Original bc recognizes a reserved word from its first two letters
    // and consumes the remaining lower-case suffix.
    fn word(s: Str) ?Str {
        if (s.len < 2) return s;
        for ([_]Str{ "print", "if", "while", "for", "sqrt", "return", "break", "define", "scale", "base", "ibase", "obase", "di", "auto", "length", "quit" }) |key| {
            if (eq(s[0..2], key[0..2])) return key;
        }
        return null;
    }
    fn skip(l: *Lexer) !void {
        while (true) {
            l.text = std.mem.trimStart(u8, l.text, " \t");
            if (std.mem.startsWith(u8, l.text, "/*")) {
                const end = std.mem.find(u8, l.text[2..], "*/") orelse {
                    if (!l.final) return error.Syntax;
                    l.text = "";
                    return;
                };
                l.text = l.text[end + 4 ..];
            } else if (l.text.len >= 2 and l.text[0] == '\\') l.text = l.text[2..] else break;
        }
    }
    // DIGIT is a separate token in bc.y. Whitespace, comments and
    // escaped bytes can occur between digits of the same constant.
    fn constant(l: *Lexer) !Str {
        var number: std.ArrayList(u8) = .empty;
        var dot = false;
        while (true) {
            const start = l.text;
            var n: usize = 0;
            if (start[0] == '_') n += 1;
            while (n < start.len and digit(start[n])) n += 1;
            if (!dot and n < start.len and start[n] == '.') {
                n += 1;
                dot = true;
            }
            l.text = start[n..];
            try l.skip();
            const more = l.text.len != 0 and (digit(l.text[0]) or (!dot and l.text[0] == '.'));
            if (!more and number.items.len == 0) return start[0..n];
            try number.appendSlice(l.a, start[0..n]);
            if (!more) return number.items;
        }
    }
    fn next(l: *Lexer) !Str {
        l.digit_tail = null;
        try l.skip();
        if (l.text.len == 0) return "";
        const text = l.text;
        var i: usize = 1;
        const c = text[0];
        // yylex calls getch for a lookahead byte before returning these
        // tokens. At the final EOF getch exits without returning a token.
        if (l.final and text.len == 1 and (std.ascii.isLower(c) or std.mem.findScalar(u8, "+-*/%^<>=!\\", c) != null)) return "";
        if (c == '"') {
            const end = std.mem.findScalar(u8, text[1..], '"') orelse {
                if (l.final) return "";
                return error.Syntax;
            };
            i = end + 2;
        } else if (std.ascii.isLower(c)) {
            if (i < text.len and std.ascii.isLower(text[i])) i += 1;
            const name = word(text[0..i]) orelse {
                // Unknown prefixes leave the second letter for the next parse.
                l.text = text[1..];
                return text[0..2];
            };
            while (i < text.len and std.ascii.isLower(text[i])) i += 1;
            l.text = text[i..];
            // quit terminates scanning even inside an unexecuted branch.
            if (eq(name, "quit")) return error.Quit;
            if (l.final and l.text.len == 0) return "";
            return name;
        } else if (digit(c) or c == '.' or c == '_') {
            // An unexpected constant loses only its first DIGIT or DOT.
            l.digit_tail = text[1..];
            return l.constant();
        } else if (text.len > 1 and ((text[1] == '=' and std.mem.findScalar(u8, "+-*/%^<>=!", c) != null) or (c == text[1] and (c == '+' or c == '-')))) i = 2;
        l.text = text[i..];
        return text[0..i];
    }
};

const Expr = struct {
    code: Str,
    store: ?Str = null,
    setting: bool = false,
    assigned: bool = false,
};

const Compiler = struct {
    a: Allocator,
    lexer: Lexer,
    token: Str = "",
    last_token: Str = "",
    session: *Session,
    source_len: usize,
    next_reg: usize,
    level: usize = 0,
    loop_level: usize = 0,
    restore: Str = "",
    in_function: bool = false,
    silent: bool,
    expression_result: bool = false,
    depth: usize = 0,

    fn join(p: *Compiler, parts: []const Str) !Str {
        return std.mem.concat(p.a, u8, parts);
    }
    fn decimal(p: *Compiler, n: usize) !Str {
        return std.fmt.allocPrint(p.a, " {d}", .{n});
    }
    fn reg(p: *Compiler, n: usize) !Str {
        return std.fmt.allocPrint(p.a, "<{d}>", .{n});
    }
    fn take(p: *Compiler) !Str {
        const token = p.token;
        p.last_token = token;
        p.token = try p.lexer.next();
        return token;
    }
    fn accept(p: *Compiler, what: Str) !bool {
        if (!eq(p.token, what)) return false;
        _ = try p.take();
        return true;
    }
    fn expect(p: *Compiler, what: Str) !void {
        if (!try p.accept(what)) return error.Syntax;
    }
    fn letter(p: *Compiler) !Str {
        if (p.token.len != 1 or !std.ascii.isLower(p.token[0])) return error.Syntax;
        return p.take();
    }
    fn emit(p: *Compiler, parts: []const Str) !void {
        try p.session.output(try p.join(parts));
    }
    fn tail(p: *Compiler) !bool {
        // bc.y increments ln only on reducing tail, never on a discarded
        // newline. getch resets ln at each file boundary.
        if (eq(p.token, "\n") and p.lexer.text.len < p.source_len) p.session.lineno += 1;
        return try p.accept(";") or try p.accept("\n");
    }
    fn setting(name: Str) ?Expr {
        if (eq(name, "scale")) return .{ .code = "K", .store = "k", .setting = true };
        if (eq(name, "ibase") or eq(name, "base")) return .{ .code = "I", .store = "i", .setting = true };
        if (eq(name, "obase")) return .{ .code = "O", .store = "o", .setting = true };
        return null;
    }
    fn primary(p: *Compiler) anyerror!Expr {
        // Reject invalid primaries before fetching the next token, so
        // syntax recovery resumes immediately after the offending token.
        const t = p.token;
        if (t.len == 0) return error.Syntax;
        if (!digit(t[0]) and t[0] != '.' and t[0] != '_' and
            !(t.len == 1 and (std.ascii.isLower(t[0]) or std.mem.findScalar(u8, "(-?~", t[0]) != null)) and
            setting(t) == null and !eq(t, "sqrt") and !eq(t, "length")) return error.Syntax;
        const s = try p.take();
        if (eq(s, "(")) {
            const inner = try p.expr(1);
            try p.expect(")");
            return .{ .code = inner.code };
        }
        if (eq(s, "-")) return .{ .code = try p.join(&.{ " 0", (try p.expr(3)).code, "-" }) };
        if (eq(s, ".")) return .{ .code = "l." };
        if (eq(s, "?")) return .{ .code = "?" };
        if (eq(s, "~")) return .{ .code = try p.join(&.{ "L", try p.letter() }) };
        if (digit(s[0]) or s[0] == '.' or s[0] == '_') return .{ .code = try p.join(&.{ " ", s, " " }) };
        if (try p.accept("(")) {
            if (eq(s, "scale") or eq(s, "sqrt") or eq(s, "length")) {
                const arg = try p.expr(1);
                try p.expect(")");
                return .{ .code = try p.join(&.{ arg.code, if (eq(s, "scale")) "X" else if (eq(s, "sqrt")) "v" else "Z" }) };
            }
            if (s.len != 1 or !std.ascii.isLower(s[0])) return error.Syntax;
            var args: std.ArrayList(u8) = .empty;
            if (!try p.accept(")")) {
                while (true) {
                    try args.appendSlice(p.a, (try p.expr(1)).code);
                    if (!try p.accept(",")) break;
                }
                try p.expect(")");
            }
            return .{ .code = try p.join(&.{ args.items, "l", try p.reg(s[0] - 'a' + 1), "x" }) };
        }
        if (setting(s)) |e| return e;
        if (s.len != 1 or !std.ascii.isLower(s[0])) return error.Syntax;
        if (try p.accept("[")) {
            const register = try p.reg(s[0] - 'a' + 221);
            if (try p.accept("]")) return .{ .code = try p.join(&.{ "l", register }) };
            const index = (try p.expr(1)).code;
            try p.expect("]");
            return .{ .code = try p.join(&.{ index, ";", register }), .store = try p.join(&.{ index, ":", register }) };
        }
        return .{ .code = try p.join(&.{ "l", s }), .store = try p.join(&.{ "s", s }) };
    }

    fn increment(p: *Compiler) !?Str {
        if (try p.accept("++")) return "1+";
        if (try p.accept("--")) return "1-";
        return null;
    }
    fn precedence(op: Str) u8 {
        if (eq(op, "=") or (op.len == 2 and op[1] == '=' and std.mem.findScalar(u8, "+-*/%^", op[0]) != null)) return 1;
        if (eq(op, "+") or eq(op, "-")) return 2;
        if (eq(op, "*") or eq(op, "/") or eq(op, "%")) return 3;
        if (eq(op, "^")) return 4;
        return 0;
    }
    fn expr(p: *Compiler, min: u8) anyerror!Expr {
        if (p.depth >= 100) return error.Syntax;
        p.depth += 1;
        defer p.depth -= 1;
        const pre = try p.increment();
        var left = try p.primary();
        if (pre) |op| {
            left = .{ .code = try p.join(&.{ left.code, op, "d", left.store orelse return error.Syntax }) };
        } else if (left.store) |dest| {
            if (try p.increment()) |op| left = .{ .code = try p.join(&.{ left.code, "d", op, dest }) };
        }
        while (precedence(p.token) >= min) {
            const op = try p.take();
            const level = precedence(op);
            const right = try p.expr(if (level == 1 or level == 4) level else level + 1);
            if (level == 1) {
                const dest = left.store orelse return error.Syntax;
                const value = if (op.len == 1) right.code else try p.join(&.{ left.code, right.code, op[0..1] });
                left = .{ .code = try p.join(&.{ value, if (left.setting) "" else "d", dest }), .assigned = true, .setting = left.setting };
            } else left = .{ .code = try p.join(&.{ left.code, right.code, op }) };
        }
        return left;
    }

    fn condition(p: *Compiler) !Str {
        const lhs = (try p.expr(1)).code;
        const ops = [_]Str{ "==", "<", ">", "!=", ">=", "<=" };
        const dc_ops = [_]Str{ "=", ">", "<", "!=", "!>", "!<" };
        for (ops, dc_ops) |op, dc_op| if (try p.accept(op)) return p.join(&.{ lhs, (try p.expr(1)).code, dc_op });
        return p.join(&.{ lhs, " 0!=" });
    }
    fn control(p: *Compiler, kind: Str) !Str {
        try p.expect("(");
        const counted = eq(kind, "for");
        const loop = !eq(kind, "if");
        var initial: Str = "";
        if (counted) {
            initial = try p.join(&.{ (try p.expr(1)).code, "s." });
            try p.expect(";");
        }
        if (p.next_reg > 220) return error.Syntax;
        const register = try p.reg(p.next_reg);
        p.next_reg += 1;
        const test_code = try p.join(&.{ try p.condition(), register });
        var update: Str = "";
        if (counted) {
            try p.expect(";");
            update = try p.join(&.{ (try p.expr(1)).code, "s." });
        }
        try p.expect(")");
        const outer = p.loop_level;
        if (loop) p.loop_level = p.level;
        p.level += 1;
        const body = try p.statement(false);
        // Braces and standalone statements reduce without a lookahead.
        // Arithmetic expressions require one before emitting a register.
        if (!eq(p.token, ";") and !eq(p.token, "\n") and !eq(p.token, "}") and
            !eq(p.last_token, "}") and
            !eq(p.last_token, "break") and !eq(p.last_token, "di") and
            !std.mem.startsWith(u8, p.last_token, "\"")) return error.Syntax;
        p.level -= 1;
        p.loop_level = outer;
        try p.emit(&.{ "[", body, update, if (loop) test_code else "", "]s", register, "\n" });
        return p.join(&.{ initial, test_code, " " });
    }
    fn block(p: *Compiler) anyerror!Str {
        var body: std.ArrayList(u8) = .empty;
        while (!try p.accept("}")) {
            if (try p.tail()) continue;
            if (p.token.len == 0) return error.Syntax;
            try body.appendSlice(p.a, try p.statement(false));
            if (!eq(p.token, "}") and !try p.tail()) return error.Syntax;
        }
        return body.items;
    }
    fn statement(p: *Compiler, top: bool) anyerror!Str {
        if (p.depth >= 100) return error.Syntax;
        p.depth += 1;
        defer p.depth -= 1;
        if (p.token.len == 0 or eq(p.token, ";") or eq(p.token, "\n")) return "";
        if (try p.accept("{")) return p.block();
        if (eq(p.token, "for") or eq(p.token, "while") or eq(p.token, "if")) return p.control(try p.take());
        // ~a pops a register in an expression. Only the statement
        // ~a=e pushes a fresh value, without changing the previous one.
        if (eq(p.token, "~")) {
            var look = p.lexer;
            const name = try look.next();
            if (name.len == 1 and std.ascii.isLower(name[0]) and eq(try look.next(), "=")) {
                p.lexer = look;
                p.token = try p.lexer.next();
                return p.join(&.{ (try p.expr(1)).code, "S", name });
            }
        }
        if (try p.accept("di")) return "fY";
        if (try p.accept("print")) return p.join(&.{ (try p.expr(1)).code, "ps." });
        if (try p.accept("break")) return p.join(&.{ try p.decimal(p.level - p.loop_level), "Q" });
        if (try p.accept("return")) {
            const value = if (eq(p.token, ";") or eq(p.token, "\n") or eq(p.token, "}")) "0" else (try p.expr(1)).code;
            if (!p.in_function) return value;
            return p.join(&.{ value, p.restore, try p.decimal(p.level), "Q" });
        }
        if (p.token[0] == '"') {
            const text = try p.take();
            return p.join(&.{ "[", text[1 .. text.len - 1], "]P" });
        }
        const e = try p.expr(1);
        if (e.assigned) return if (e.setting) e.code else p.join(&.{ e.code, "s." });
        if (top) p.expression_result = true;
        if (top and !p.silent) return p.join(&.{ e.code, "ps." });
        if (!top and p.silent) return p.join(&.{ e.code, "s." });
        return e.code;
    }

    fn bind(p: *Compiler, pre: *Str, local: bool) !void {
        while (true) {
            var name = try p.letter();
            if (try p.accept("[")) {
                try p.expect("]");
                name = try p.reg(name[0] - 'a' + 221);
            }
            pre.* = try p.join(&.{ if (local) "0S" else "S", name, pre.* });
            p.restore = try p.join(&.{ p.restore, "L", name, "s." });
            if (!try p.accept(",")) return;
        }
    }
    fn definition(p: *Compiler) !void {
        const name = try p.letter();
        const register = try p.reg(name[0] - 'a' + 1);
        var pre: Str = "";
        try p.expect("(");
        if (!eq(p.token, ")")) try p.bind(&pre, false);
        try p.expect(")");
        try p.expect("{");
        if (!try p.tail()) return error.Syntax;
        while (try p.accept("auto")) {
            try p.bind(&pre, true);
            if (!try p.tail()) return error.Syntax;
        }
        p.level = 1;
        p.in_function = true;
        defer p.in_function = false;
        const body = try p.block();
        try p.emit(&.{ "[", pre, body, p.restore, "0 1Q]s", register, "\n\n" });
    }
};

const Session = struct {
    machine: *Machine,
    silent: bool = false,
    compile_only: bool = false,
    reserved: usize = 128,
    quit: bool = false,
    lineno: usize = 1,

    // getch in bc.y consumes files and then stdin as one byte stream.
    // Keep the unfinished statement, including partial delimiters, between
    // files. At the final EOF only terminated statements have been emitted.
    pending: std.ArrayList(u8) = .empty,
    state: enum { normal, slash, escaped, quoted, comment, star } = .normal,
    braces: usize = 0,
    parens: usize = 0,

    fn output(s: *Session, code: Str) !void {
        if (s.compile_only) try s.machine.out.writeAll(code) else try s.machine.program(code);
        try s.machine.out.flush();
    }
    fn compile(s: *Session, a: Allocator, text: *Str, source_len: usize, final: bool) !void {
        var p = Compiler{ .session = s, .source_len = source_len, .a = a, .lexer = .{ .text = text.*, .a = a, .final = final }, .silent = s.silent, .next_reg = s.reserved };
        errdefer text.* = p.lexer.digit_tail orelse p.lexer.text;
        s.parse(&p) catch |err| {
            if (final and err == error.Syntax and p.token.len == 0) return;
            return err;
        };
    }
    fn parse(s: *Session, p: *Compiler) !void {
        p.token = try p.lexer.next();
        while (p.token.len > 0) {
            if (try p.accept("define")) {
                try p.definition();
                s.reserved = p.next_reg;
                p.level = 0;
                p.restore = "";
            } else {
                p.expression_result = false;
                const code = try p.statement(true);
                if (!try p.tail()) return error.Syntax;
                try p.emit(&.{ code, if (s.silent and !p.expression_result) "0" else "", "\n" });
            }
            p.next_reg = s.reserved;
        }
    }

    fn deinit(s: *Session) void {
        s.pending.deinit(s.machine.gpa);
    }

    fn source(s: *Session, input: *Io.Reader, filename: Str) !void {
        return s.readSource(input, filename, false);
    }
    fn readSource(s: *Session, input: *Io.Reader, filename: Str, final: bool) !void {
        s.lineno = 1;
        var previous_len = s.pending.items.len;
        var scratch = std.heap.ArenaAllocator.init(s.machine.gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        while (!s.quit) {
            const c = input.takeByte() catch |err| switch (err) {
                error.EndOfStream => {
                    if (final and s.pending.items.len != 0) try s.reduce(&scratch, filename, previous_len, true);
                    return;
                },
                else => return err,
            };
            try s.pending.append(s.machine.gpa, c);
            switch (s.state) {
                .normal => {},
                .slash => {
                    s.state = .normal;
                    if (c == '*') {
                        s.state = .comment;
                        continue;
                    }
                },
                .escaped => {
                    s.state = .normal;
                    continue;
                },
                .quoted => {
                    if (c == '"') s.state = .normal;
                    continue;
                },
                .comment, .star => {
                    s.state = if (c == '*') .star else if (s.state == .star and c == '/') .normal else .comment;
                    continue;
                },
            }
            switch (c) {
                '/' => s.state = .slash,
                '\\' => s.state = .escaped,
                '"' => s.state = .quoted,
                '(' => {
                    s.parens += 1;
                    continue;
                },
                ')' => {
                    s.parens -|= 1;
                    continue;
                },
                '{' => {
                    s.braces += 1;
                    continue;
                },
                '}' => {
                    s.braces -|= 1;
                    if (s.braces != 0) continue;
                    // Definitions reduce at '}', while compound statements
                    // require a trailing semicolon or newline.
                    var lexer = Lexer{ .text = s.pending.items, .a = a };
                    try lexer.skip();
                    if (!std.mem.startsWith(u8, lexer.text, "de")) continue;
                },
                '\n', ';' => if (s.braces != 0 or (c == ';' and s.parens != 0)) {
                    continue;
                },
                else => continue,
            }
            if (s.state != .normal) continue;
            s.parens = 0;
            try s.reduce(&scratch, filename, previous_len, false);
            previous_len = 0;
        }
    }
    fn reduce(s: *Session, scratch: *std.heap.ArenaAllocator, filename: Str, previous_len: usize, final: bool) !void {
        const a = scratch.allocator();
        defer s.pending.clearRetainingCapacity();
        // bc.y restarts yyparse after an error, retaining any suffix
        // after the unexpected token, even on the same line.
        var rest: Str = s.pending.items;
        const source_len = rest.len - previous_len;
        while (rest.len != 0) {
            defer _ = scratch.reset(.retain_capacity);
            const before = rest.len;
            s.compile(a, &rest, source_len, final) catch |err| switch (err) {
                error.Quit => {
                    s.quit = true;
                    return;
                },
                error.Syntax => {
                    try s.output(try std.fmt.allocPrint(a, "c[syntax error:{d}, {s}]pc\n", .{ s.lineno, if (filename.len == 0) "<nil>" else filename }));
                    if (rest.len >= before) break;
                    continue;
                },
                else => return err,
            };
            break;
        }
    }
    fn file(s: *Session, io: Io, path: Str) !void {
        const f = Io.Dir.cwd().openFile(io, path, .{}) catch {
            std.debug.print("open {s}: cannot open input file\n", .{path});
            return;
        };
        defer f.close(io);
        var buf: [16384]u8 = undefined;
        var input = f.readerStreaming(io, &buf);
        try s.source(&input.interface, path);
    }
};

pub fn run(io: Io, gpa: Allocator, env: *const std.process.Environ.Map, argv: Args, out: *Io.Writer) !u8 {
    var buf: [16384]u8 = undefined;
    var stdin = Io.File.stdin().readerStreaming(io, &buf);
    var machine = Machine{ .io = io, .gpa = gpa, .env = env, .stdin = &stdin.interface, .out = out };
    defer machine.deinit();
    var s = Session{ .machine = &machine };
    defer s.deinit();
    var mathlib = false;
    var args = argv;
    while (args.len != 0 and args[0].len >= 2 and args[0][0] == '-') {
        const flag = args[0];
        args = args[1..];
        if (eq(flag, "--")) break;
        for (flag[1..]) |c| switch (c) {
            'c' => s.compile_only = true,
            's' => s.silent = true,
            'l' => mathlib = true,
            else => {
                std.debug.print("Usage: bc [-l] [-c] [file ...]\n", .{});
                return 1;
            },
        };
    }
    if (mathlib) {
        if (env.get("PLAN9")) |root| {
            const path = try std.fs.path.join(gpa, &.{ root, "lib", "bclib" });
            defer gpa.free(path);
            try s.file(io, path);
        } else {
            var in = Io.Reader.fixed(@embedFile("data/bclib"));
            try s.source(&in, "lib/bclib");
        }
    }
    for (args) |path| {
        if (s.quit) break;
        try s.file(io, path);
    }
    if (!s.quit) try s.readSource(&stdin.interface, if (args.len > 0) args[args.len - 1] else "", true);
    if (s.compile_only) try out.writeByte('q');
    return 0;
}

test "bc emits dc code and evaluates recursive functions and the math library" {
    const gpa = std.testing.allocator;
    var input = Io.Reader.fixed("");
    var out = Io.Writer.Allocating.init(gpa);
    defer out.deinit();
    var machine = Machine{ .io = std.testing.io, .gpa = gpa, .env = &std.process.Environ.Map.init(gpa), .stdin = &input, .out = &out.writer };
    defer machine.deinit();
    var s = Session{ .machine = &machine, .compile_only = true };
    defer s.deinit();
    var example = Io.Reader.fixed("x=2; x^3\n");
    try s.source(&example, "");
    try std.testing.expectEqualStrings(" 2 dsxs.\nlx 3 ^ps.\n", out.written());
    s.compile_only = false;
    var lib = Io.Reader.fixed(@embedFile("data/bclib"));
    try s.source(&lib, "");
    var math = Io.Reader.fixed("scale=10; s(1); j(2,1)\nscale=0\nfor(i=1;i<3;i++) print i\ndefine f(x) {\nif(x<=1) return 1\nreturn x*f(x-1)\n}\nf(10)\n");
    try s.source(&math, "");
    try std.testing.expectEqualStrings(" 2 dsxs.\nlx 3 ^ps.\n.8414709848\n.1149034849\n1\n2\n3628800\n", out.written());
}

test "bc copies array arguments and restores recursive automatic arrays" {
    const gpa = std.testing.allocator;
    var input = Io.Reader.fixed(
        \\define f(a[],i) {
        \\auto b[]
        \\b[0]=i
        \\a[i]=a[i]+10
        \\if(i<=1) return(a[i])
        \\return(f(a[],i-1)+a[b[0]])
        \\}
        \\x[1]=3
        \\x[2]=7
        \\b[0]=99
        \\f(x[],2)
        \\x[1]
        \\x[2]
        \\b[0]
        \\f(a[],2)
        \\a[1]
        \\
    );
    var out = Io.Writer.Allocating.init(gpa);
    defer out.deinit();
    var machine = Machine{ .io = std.testing.io, .gpa = gpa, .env = &std.process.Environ.Map.init(gpa), .stdin = &input, .out = &out.writer };
    defer machine.deinit();
    var s = Session{ .machine = &machine };
    defer s.deinit();
    try s.source(&input, "");
    try std.testing.expectEqualStrings("30\n3\n7\n99\n20\n0\n", out.written());
}

test "bc tokenizes reserved prefixes and constants over comments and escapes" {
    const t = std.testing;
    var input = Io.Reader.fixed("pr 1\nsc=3\nsq(9)\nle(99)\nba\nib\nob\n12/*x*/34\n1\\\n2\n1\\z2\n. 3\ndi\nquux\n99\n");
    var out = Io.Writer.Allocating.init(t.allocator);
    defer out.deinit();
    var machine = Machine{ .io = t.io, .gpa = t.allocator, .env = &std.process.Environ.Map.init(t.allocator), .stdin = &input, .out = &out.writer };
    defer machine.deinit();
    var s = Session{ .machine = &machine, .compile_only = true };
    defer s.deinit();
    try s.source(&input, "");
    try t.expectEqualStrings(" 1 ps.\n 3 k\n 9 vps.\n 99 Zps.\nIps.\nIps.\nOps.\n 1234 ps.\n 12 ps.\n 12 ps.\n .3 ps.\nfY\n", out.written());
    try t.expect(s.quit);
}

test "bc joins partial input files and emits only terminated statements" {
    const t = std.testing;
    var input = Io.Reader.fixed("2\\\n3;4+;5\n6+7");
    var out = Io.Writer.Allocating.init(t.allocator);
    defer out.deinit();
    var machine = Machine{ .io = t.io, .gpa = t.allocator, .env = &std.process.Environ.Map.init(t.allocator), .stdin = &input, .out = &out.writer };
    defer machine.deinit();
    var s = Session{ .machine = &machine, .compile_only = true };
    defer s.deinit();
    var first = Io.Reader.fixed("1/");
    var second = Io.Reader.fixed("*;\n{***/");
    try s.source(&first, "first");
    try s.source(&second, "second");
    try s.source(&input, "second");
    try t.expectEqualStrings(" 123 ps.\nc[syntax error:1, second]pc\n 5 ps.\n", out.written());
}

test "bc stacked assignments, quoted delimiters and lexical quit" {
    const t = std.testing;
    var input = Io.Reader.fixed("~a=3\n~a=4\n~a+1\n~a\nif(1) ~a=7\n~a\n\"{;/*quit*/\n}\"\nif(0) quit\n8\n");
    var out = Io.Writer.Allocating.init(t.allocator);
    defer out.deinit();
    var machine = Machine{ .io = t.io, .gpa = t.allocator, .env = &std.process.Environ.Map.init(t.allocator), .stdin = &input, .out = &out.writer };
    defer machine.deinit();
    var s = Session{ .machine = &machine };
    defer s.deinit();
    try s.source(&input, "");
    try t.expectEqualStrings("5\n3\n7\n{;/*quit*/\n}", out.written());
    try t.expect(s.quit);
}

test "bc syntax recovery retains same-line expressions and counts accepted newlines" {
    const t = std.testing;
    var input = Io.Reader.fixed("1<2\nabc\n3+\n1+*4\n1.2.3\n1 && 2\nx=+1\n1\r\n12\n2++3\n");
    var out = Io.Writer.Allocating.init(t.allocator);
    defer out.deinit();
    var machine = Machine{ .io = t.io, .gpa = t.allocator, .env = &std.process.Environ.Map.init(t.allocator), .stdin = &input, .out = &out.writer };
    defer machine.deinit();
    var s = Session{ .machine = &machine, .compile_only = true };
    defer s.deinit();
    try s.source(&input, "");
    try t.expectEqualStrings(
        \\c[syntax error:1, <nil>]pc
        \\ 2 ps.
        \\c[syntax error:2, <nil>]pc
        \\c[syntax error:2, <nil>]pc
        \\lcps.
        \\c[syntax error:3, <nil>]pc
        \\c[syntax error:3, <nil>]pc
        \\ 4 ps.
        \\c[syntax error:4, <nil>]pc
        \\ 3 ps.
        \\c[syntax error:5, <nil>]pc
        \\c[syntax error:5, <nil>]pc
        \\ 2 ps.
        \\c[syntax error:6, <nil>]pc
        \\ 1 ps.
        \\c[syntax error:7, <nil>]pc
        \\
        \\ 12 ps.
        \\c[syntax error:9, <nil>]pc
        \\ 3 ps.
        \\
    , out.written());
}

test "bc reduces tails and emits control registers before nested syntax errors" {
    const t = std.testing;
    var input = Io.Reader.fixed("if(1)2\n3+\n4\n}\n9\n");
    var out = Io.Writer.Allocating.init(t.allocator);
    defer out.deinit();
    var machine = Machine{ .io = t.io, .gpa = t.allocator, .env = &std.process.Environ.Map.init(t.allocator), .stdin = &input, .out = &out.writer };
    defer machine.deinit();
    var s = Session{ .machine = &machine, .compile_only = true };
    defer s.deinit();
    var first = Io.Reader.fixed("{\n1\n");
    try s.source(&first, "first");
    try s.source(&input, "second");
    try t.expectEqualStrings("[ 2 ]s<128>\nc[syntax error:2, second]pc\n 4 ps.\nc[syntax error:3, second]pc\n\n 9 ps.\n", out.written());
}

test "bc final EOF retains reduced registers and recovers inside an incomplete block" {
    const t = std.testing;
    var out = Io.Writer.Allocating.init(t.allocator);
    defer out.deinit();
    const cases = [_]struct { Str, Str }{
        .{ "if (1) 2", "" },
        .{ "if (1) { 2 }", "[ 2 ]s<128>\n" },
        .{ "while(2){\nif(1)2\n", "[ 2 ]s<129>\n" },
        .{ "if(1) 2 a b", "c[syntax error:1, <nil>]pc\n" },
        .{ "{1+\n4\n", "c[syntax error:1, <nil>]pc\n 4 ps.\n" },
        .{ "1+*", "" },
        .{ "1+*2", "c[syntax error:1, <nil>]pc\n" },
        .{ "define f(){\nif(1) 2\n", "[ 2 ]s<128>\n" },
    };
    for (cases) |case| {
        var input = Io.Reader.fixed(case[0]);
        var machine = Machine{ .io = t.io, .gpa = t.allocator, .env = &std.process.Environ.Map.init(t.allocator), .stdin = &input, .out = &out.writer };
        defer machine.deinit();
        var s = Session{ .machine = &machine, .compile_only = true };
        defer s.deinit();
        out.writer.end = 0;
        try s.readSource(&input, "", true);
        try t.expectEqualStrings(case[1], out.written());
    }
}
