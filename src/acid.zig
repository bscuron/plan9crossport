// Acid's expression language. Values retain a display format independently of their type.
const std = @import("std");
const Io = std.Io;
const W = Io.Writer;
const Alloc = std.mem.Allocator;
const Str = []const u8;
fn eq(x: Str, y: Str) bool {
    return std.mem.eql(u8, x, y);
}
const Value = struct {
    data: union(enum) { integer: i64, real: f64, string: Str, list: []const Value, none } = .none,
    fmt: u8 = 'X',
    fn int(n: i64) Value {
        return .{ .data = .{ .integer = n } };
    }
    fn decimal(n: i64) Value {
        return .{ .data = .{ .integer = n }, .fmt = 'D' };
    }
    fn real(n: f64) Value {
        return .{ .data = .{ .real = n } };
    }
    fn string(s: Str) Value {
        return .{ .data = .{ .string = s } };
    }
    fn list(s: []const Value) Value {
        return .{ .data = .{ .list = s } };
    }
    fn number(v: Value) !i64 {
        return switch (v.data) {
            .integer => |n| n,
            else => error.ExpectedInteger,
        };
    }
    fn float(v: Value) !f64 {
        return switch (v.data) {
            .real => |n| n,
            .integer => |n| @floatFromInt(n),
            else => error.ExpectedNumber,
        };
    }
    fn elements(v: Value) ![]const Value {
        return switch (v.data) {
            .list => |l| l,
            else => error.ExpectedList,
        };
    }
    fn truth(v: Value) bool {
        return switch (v.data) {
            .integer => |n| n != 0,
            .real => |n| n != 0,
            .list => |l| l.len != 0,
            .string => |s| s.len != 0,
            .none => false,
        };
    }
    fn show(v: Value, w: *W, quoted: bool) anyerror!void {
        switch (v.data) {
            .none => {},
            .list => |xs| {
                try w.writeByte('{');
                for (xs, 0..) |x, i| {
                    if (i != 0) try w.writeAll(", ");
                    try x.show(w, true);
                }
                try w.writeByte('}');
            },
            .string => |s| if (quoted) try w.print("\"{f}\"", .{std.zig.fmtString(s)}) else try w.writeAll(s),
            .real => |n| try w.print("{d}", .{n}),
            .integer => |n| {
                const u: u64 = @bitCast(n);
                switch (v.fmt) {
                    'b', 'x', 'X', 'Y' => {
                        const value = if (v.fmt == 'b') u & 255 else if (v.fmt == 'x') u & 65535 else u;
                        const width: usize = switch (v.fmt) {
                            'b' => 2,
                            'x' => 4,
                            'X' => 8,
                            else => 16,
                        };
                        if (value != 0) try w.writeAll("0x");
                        try w.print("{x:0>[1]}", .{ value, width });
                    },
                    'D' => try w.print("{d}", .{@as(i32, @truncate(n))}),
                    'd', 'u' => try w.print("{d}", .{u & 65535}),
                    'U' => try w.print("{d}", .{u & 0xffffffff}),
                    'V' => try w.print("{d}", .{n}),
                    'c' => try w.writeByte(@truncate(u)),
                    'o' => try w.print("{o:0>11}", .{u & 0xffffffff}),
                    'O' => try w.print("{o:0>6}", .{u & 65535}),
                    else => return error.InvalidFormat,
                }
            },
        }
    }
};
const Ops = enum {
    @"=",
    @"||",
    @"&&",
    @"|",
    @"^",
    @"&",
    @"==",
    @"!=",
    @"<",
    @">",
    @"<=",
    @">=",
    @"<<",
    @">>",
    @"+",
    @"-",
    @"*",
    @"/",
    @"%",
    fn prec(op: Ops) u8 {
        return switch (op) {
            .@"=" => 1,
            .@"||" => 3,
            .@"&&" => 4,
            .@"|" => 5,
            .@"^" => 6,
            .@"&" => 7,
            .@"==", .@"!=" => 8,
            .@"<", .@">", .@"<=", .@">=" => 9,
            .@"<<", .@">>" => 10,
            .@"+", .@"-" => 11,
            else => 12,
        };
    }
    fn apply(op: Ops, a: Alloc, x: Value, y: Value) !Value {
        if (op == .@"||") return .int(@intFromBool(x.truth() or y.truth()));
        if (op == .@"&&") return .int(@intFromBool(x.truth() and y.truth()));
        if (x.data == .string and y.data == .string) {
            const s = x.data.string;
            const t = y.data.string;
            switch (op) {
                .@"+" => return .string(try std.mem.concat(a, u8, &.{ s, t })),
                .@"==" => return .int(@intFromBool(eq(s, t))),
                .@"!=" => return .int(@intFromBool(!eq(s, t))),
                else => return error.InvalidOperator,
            }
        }
        if (op == .@"+" and x.data == .list and y.data == .list) return .list(try std.mem.concat(a, Value, &.{ x.data.list, y.data.list }));
        if (x.data == .real or y.data == .real) {
            const l = try x.float();
            const r = try y.float();
            return switch (op) {
                .@"+" => .real(l + r),
                .@"-" => .real(l - r),
                .@"*" => .real(l * r),
                .@"/" => if (r == 0) error.DivideByZero else .real(l / r),
                .@"==" => .int(@intFromBool(l == r)),
                .@"!=" => .int(@intFromBool(l != r)),
                .@"<" => .int(@intFromBool(l < r)),
                .@">" => .int(@intFromBool(l > r)),
                .@"<=" => .int(@intFromBool(l <= r)),
                .@">=" => .int(@intFromBool(l >= r)),
                else => error.InvalidOperator,
            };
        }
        const l = try x.number();
        const r = try y.number();
        const shift: u6 = @truncate(@as(u64, @bitCast(r)));
        var result = Value.int(switch (op) {
            .@"+" => l +% r,
            .@"-" => l -% r,
            .@"*" => l *% r,
            .@"/", .@"%" => blk: {
                if (r == 0) return error.DivideByZero;
                if (l == std.math.minInt(i64) and r == -1) break :blk if (op == .@"/") l else 0;
                break :blk if (op == .@"/") @divTrunc(l, r) else @rem(l, r);
            },
            .@"<<" => l << shift,
            .@">>" => l >> shift,
            .@"&" => l & r,
            .@"|" => l | r,
            .@"^" => l ^ r,
            .@"==" => @intFromBool(l == r),
            .@"!=" => @intFromBool(l != r),
            .@"<" => @intFromBool(l < r),
            .@">" => @intFromBool(l > r),
            .@"<=" => @intFromBool(l <= r),
            .@">=" => @intFromBool(l >= r),
            else => return error.InvalidOperator,
        });
        result.fmt = x.fmt;
        return result;
    }
};

fn identifier(b: u8) bool {
    return std.ascii.isAlphanumeric(b) or b == '_' or b == '$';
}
fn token(source: *Str) Str {
    var s = std.mem.trimStart(u8, source.*, " \t\r\n");
    while (std.mem.startsWith(u8, s, "//")) {
        const i = std.mem.indexOfScalar(u8, s, '\n') orelse s.len;
        s = std.mem.trimStart(u8, s[i..], " \t\r\n");
    }
    if (s.len == 0) {
        source.* = "";
        return "";
    }
    var n: usize = 1;
    if (s[0] == '"' or s[0] == '\'') {
        while (n < s.len) {
            const c = s[n];
            n += 1;
            if (c == s[0]) break;
            if (c == '\\' and n < s.len) n += 1;
        }
    } else if (identifier(s[0])) {
        while (n < s.len and (identifier(s[n]) or (std.ascii.isDigit(s[0]) and s[n] == '.'))) n += 1;
    } else if (s.len >= 2 and (s[0] == '\\' or eq(s[0..2], "++") or eq(s[0..2], "--") or std.meta.stringToEnum(Ops, s[0..2]) != null)) n = 2;
    source.* = s[n..];
    return s[0..n];
}

const Function = struct { names: []const Str, body: Str };
const Member = struct { format: Str, nested: Str, offset: u64, name: Str };
const Session = struct {
    aggregates: std.StringHashMapUnmanaged([]const Member) = .empty,
    declarations: std.StringHashMapUnmanaged(Str) = .empty,
    functions: std.StringHashMapUnmanaged(Function) = .empty,
    depth: usize = 0,
    a: Alloc,
    w: *W,
    variables: std.StringHashMapUnmanaged(Value) = .empty,
    io: ?Io = null,

    fn initSource(s: *Session, machine: Str) !void {
        const cpu = try std.fmt.allocPrint(s.a, "/sys/src/libc/{s}/", .{machine});
        const paths = try s.a.dupe(Value, &.{ .string("./"), .string("/sys/src/libc/port/"), .string("/sys/src/libc/9sys/"), .string(cpu) });
        try s.variables.put(s.a, "srcpath", .list(paths));
        try s.variables.put(s.a, "srcfiles", .list(&.{}));
        try s.variables.put(s.a, "srctext", .list(&.{}));
    }
    fn sourceList(s: *Session, key: Str) ![]const Value {
        const value = s.variables.get(key) orelse return error.UndefinedVariable;
        return value.elements();
    }
    fn readLines(s: *Session, path: Str) !Value {
        const data = Io.Dir.cwd().readFileAlloc(s.io orelse return error.NoFileIO, path, s.a, .unlimited) catch return .list(&.{});
        var lines: std.ArrayList(Value) = .empty;
        var split = std.mem.splitScalar(u8, data, '\n');
        while (split.next()) |line| {
            if (line.len == 0 and split.peek() == null) break;
            try lines.append(s.a, .string(line));
        }
        return .list(lines.items);
    }
    fn source(s: *Session, name: Str, args: []const Value) !Value {
        if (eq(name, "source")) {
            if (args.len != 0) return error.ArgumentCount;
            for ([_]Str{ "srcpath", "srcfiles" }, 0..) |key, i| {
                for (try s.sourceList(key)) |v| {
                    if (i != 0) try s.w.writeByte('\t');
                    try v.show(s.w, false);
                    try s.w.writeByte('\n');
                }
            }
            return .{};
        }
        if (args.len != 1 or args[0].data != .string) return error.ExpectedFilename;
        const file = args[0].data.string;
        if (eq(name, "file")) return s.readLines(file);
        const paths = try s.sourceList("srcpath");
        if (eq(name, "addsrcdir")) {
            const dir = try std.mem.concat(s.a, u8, &.{ file, "/" });
            for (paths) |v| if (v.data == .string and eq(v.data.string, dir)) {
                try s.w.writeAll("already in srcpath\n");
                return .{};
            };
            try s.variables.put(s.a, "srcpath", .list(try std.mem.concat(s.a, Value, &.{ &.{.string(dir)}, paths })));
            return .{};
        }
        var result: Value = .list(&.{});
        if (std.fs.path.isAbsolute(file) or std.mem.startsWith(u8, file, "/")) {
            result = try s.readLines(file);
        } else {
            for (paths) |v| {
                if (v.data != .string) return error.ExpectedFilename;
                result = try s.readLines(try std.mem.concat(s.a, u8, &.{ v.data.string, file }));
                if (result.truth()) break;
            }
        }
        if (result.truth()) {
            const files = try s.sourceList("srcfiles");
            const texts = try s.sourceList("srctext");
            try s.variables.put(s.a, "srcfiles", .list(try std.mem.concat(s.a, Value, &.{ files, args })));
            try s.variables.put(s.a, "srctext", .list(try std.mem.concat(s.a, Value, &.{ texts, &.{result} })));
        }
        return result;
    }
    fn statement(s: *Session, line: Str) !void {
        var p: Parser = .{ .s = s, .rest = line };
        while (p.peek().len != 0) {
            if (p.eat(";")) continue;
            if (p.eat("aggr") or p.eat("complex") or p.eat("union") or p.eat("adt")) {
                try p.declaration();
                continue;
            }
            if (p.eat("whatis")) {
                try p.describe();
                continue;
            }
            if (p.eat("defn")) {
                const name = token(&p.rest);
                if (name.len == 0) return error.MissingName;
                try p.expect("(");
                var names: std.ArrayList(Str) = .empty;
                if (!p.eat(")")) while (true) {
                    const id = token(&p.rest);
                    if (id.len == 0 or !identifier(id[0])) return error.InvalidParameter;
                    try names.append(s.a, id);
                    if (p.eat(")")) break;
                    try p.expect(",");
                };
                try p.expect("{");
                const body = p.rest;
                var nesting: usize = 1;
                while (nesting != 0) {
                    const t = token(&p.rest);
                    if (t.len == 0) return error.MissingBrace;
                    if (eq(t, "{")) nesting += 1;
                    if (eq(t, "}")) nesting -= 1;
                }
                try s.functions.put(s.a, name, .{ .names = names.items, .body = body[0 .. body.len - p.rest.len - 1] });
                continue;
            }
            if (try p.execute(true, 0) != null) return error.ReturnOutsideFunction;
        }
    }
};
const Parser = struct {
    s: *Session,
    rest: Str,
    silent: bool = false,
    locals: std.StringHashMapUnmanaged(Value) = .empty,
    fn peek(p: *Parser) Str {
        var tmp = p.rest;
        return token(&tmp);
    }
    fn eat(p: *Parser, word: Str) bool {
        var tmp = p.rest;
        if (!eq(token(&tmp), word)) return false;
        p.rest = tmp;
        return true;
    }
    fn expect(p: *Parser, word: Str) !void {
        if (!p.eat(word)) return error.Syntax;
    }
    fn declaration(p: *Parser) !void {
        const name = token(&p.rest);
        if (name.len == 0 or !identifier(name[0])) return error.ExpectedType;
        if (!p.eat("{")) {
            const variable = token(&p.rest);
            if (variable.len == 0) return error.MissingName;
            var key = variable;
            if (p.eat(":")) {
                const local = token(&p.rest);
                key = try std.mem.concat(p.s.a, u8, &.{ variable, ":", local });
            }
            try p.s.declarations.put(p.s.a, key, name);
            _ = p.eat(";");
            return;
        }
        var members: std.ArrayList(Member) = .empty;
        while (!p.eat("}")) {
            const format = token(&p.rest);
            if (format.len == 0) return error.MissingBrace;
            var offset = token(&p.rest);
            const nested = if (format[0] == '\'' and offset.len != 0 and !std.ascii.isDigit(offset[0])) offset else "";
            if (nested.len != 0) offset = token(&p.rest);
            const value = try std.fmt.parseInt(u64, offset, 0);
            const field = token(&p.rest);
            if (field.len == 0 or !identifier(field[0])) return error.MissingName;
            try p.expect(";");
            try members.append(p.s.a, .{ .format = format, .nested = nested, .offset = value, .name = field });
        }
        _ = p.eat(";");
        try p.s.aggregates.put(p.s.a, name, members.items);
    }

    fn describe(p: *Parser) !void {
        const name = token(&p.rest);
        if (name.len == 0) return error.MissingName;
        _ = p.eat(";");
        const w = p.s.w;
        var found = false;
        if (p.s.aggregates.get(name)) |fields| {
            try w.print("complex {s} {{\n", .{name});
            for (fields) |f| {
                try w.print("\t{s} ", .{f.format});
                if (f.nested.len != 0) try w.print("{s} ", .{f.nested});
                try w.print("{d} {s};\n", .{ f.offset, f.name });
            }
            try w.writeAll("};\n");
            found = true;
        }
        if (p.s.variables.get(name)) |v| {
            switch (v.data) {
                .integer => try w.print("integer variable format {c}\n", .{v.fmt}),
                .string => try w.writeAll("string variable\n"),
                .list => try w.writeAll("list variable\n"),
                .real => try w.writeAll("float variable\n"),
                .none => {},
            }
            found = true;
        }
        if (p.s.functions.get(name)) |f| {
            try w.print("defn {s}(", .{name});
            for (f.names, 0..) |arg, i| {
                if (i != 0) try w.writeByte(',');
                try w.writeAll(arg);
            }
            try w.writeAll(") {\n");
            var lines = std.mem.splitScalar(u8, f.body, '\n');
            while (lines.next()) |line| {
                const trimmed = std.mem.trim(u8, line, " \t\r");
                if (trimmed.len == 0) continue;
                try w.writeByte('\t');
                var rest = trimmed;
                while (rest.len != 0) {
                    const word = token(&rest);
                    try w.writeAll(word);
                    if (!eq(word, ",") and rest.len != 0 and std.ascii.isWhitespace(rest[0])) try w.writeByte(' ');
                }
                try w.writeByte('\n');
            }
            try w.writeAll("}\n");
            found = true;
        }
        if (!found) try w.print("{s} is undefined\n", .{name});
    }
    fn sequence(p: *Parser, closing: Str, depth: u16, active: bool) anyerror![]const Value {
        var xs: std.ArrayList(Value) = .empty;
        if (!p.eat(closing)) while (true) {
            const x = try p.expr(1, depth + 1, active);
            if (active) try xs.append(p.s.a, x);
            if (p.eat(closing)) break;
            try p.expect(",");
            if (eq(closing, "}") and p.eat(closing)) break;
        };
        return xs.items;
    }
    fn call(p: *Parser, name: Str, args: []const Value) !Value {
        if (eq(name, "source") or eq(name, "addsrcdir") or eq(name, "findsrc") or eq(name, "file")) return p.s.source(name, args);
        if (eq(name, "print")) {
            for (args) |arg| try arg.show(p.s.w, false);
            if (p.s.depth == 0) try p.s.w.writeByte('\n');
            return .{};
        }
        if (eq(name, "match") and args.len == 2) {
            for (try args[1].elements(), 0..) |x, i| {
                if ((try Ops.@"==".apply(p.s.a, args[0], x)).truth()) return .decimal(@intCast(i));
            }
            return .decimal(-1);
        }
        if (eq(name, "fmt") and args.len == 2) {
            var result = args[0];
            result.fmt = @truncate(@as(u64, @bitCast(try args[1].number())));
            return result;
        }
        const f = p.s.functions.get(name) orelse return error.UnknownFunction;
        if (f.names.len != args.len) return error.ArgumentCount;
        if (p.s.depth >= 32) return error.CallDepth;
        p.s.depth += 1;
        defer p.s.depth -= 1;
        var frame: Parser = .{ .s = p.s, .rest = f.body };
        defer frame.locals.deinit(p.s.a);
        for (f.names, args) |key, v| try frame.locals.put(p.s.a, key, v);
        while (frame.peek().len != 0) {
            if (try frame.execute(true, 0)) |result| return result;
        }
        return .{};
    }
    // Revisit the source of a loop on each iteration. In skipped branches
    // consume the same grammar without evaluating expressions or assignments.
    fn execute(p: *Parser, active: bool, depth: u8) anyerror!?Value {
        if (depth > 64) return error.TooDeep;
        if (p.eat(";")) return null;
        if (depth != 0 and p.eat("{")) {
            while (!p.eat("}")) {
                if (try p.execute(active, depth + 1)) |result| return result;
            }
            return null;
        }
        if (p.eat("if")) {
            const condition = try p.expr(1, 0, active);
            try p.expect("then");
            if (try p.execute(active and condition.truth(), depth + 1)) |result| return result;
            if (p.eat("else")) return p.execute(active and !condition.truth(), depth + 1);
            return null;
        }
        if (p.eat("while")) {
            const start = p.rest;
            while (true) {
                p.rest = start;
                const condition = try p.expr(1, 0, active);
                try p.expect("do");
                const run_body = active and condition.truth();
                if (try p.execute(run_body, depth + 1)) |result| return result;
                if (!run_body) return null;
            }
        }
        if (p.eat("loop")) {
            const lo = try p.expr(1, 0, active);
            try p.expect(",");
            const hi = try p.expr(1, 0, active);
            try p.expect("do");
            var i: i64 = if (active) try lo.number() else 1;
            const end: i64 = if (active) try hi.number() else 0;
            const start = p.rest;
            while (true) {
                p.rest = start;
                if (try p.execute(i <= end, depth + 1)) |result| return result;
                if (i >= end) break;
                i += 1;
            }
            return null;
        }
        if (p.eat("local")) {
            while (true) {
                const key = token(&p.rest);
                if (key.len == 0 or !identifier(key[0])) return error.Syntax;
                if (active) try p.locals.put(p.s.a, key, .{});
                if (!p.eat(",")) break;
            }
            _ = p.eat(";");
            return null;
        }
        const ret = p.eat("return");
        const first = p.peek();
        p.silent = false;
        const result = try p.expr(1, 0, active);
        if (p.peek().len != 0 and !p.eat(";")) return error.ExpectedSemicolon;
        if (!active) return null;
        if (ret) return result;
        const fn_call = result.data == .none or p.s.functions.contains(first);
        if (p.s.depth == 0 and !p.silent and !fn_call and !eq(first, "findsrc") and !eq(first, "file") and !(result.data == .list and result.data.list.len == 0)) {
            try result.show(p.s.w, false);
            try p.s.w.writeByte('\n');
        }
        return null;
    }
    fn increment(p: *Parser, name: Str, op: Str, prefix: bool, active: bool) !Value {
        if (name.len == 0 or !identifier(name[0]) or std.ascii.isDigit(name[0])) return error.InvalidAssignment;
        if (!active) return .{};
        const ptr = p.locals.getPtr(name) orelse p.s.variables.getPtr(name) orelse return error.UndefinedVariable;
        const original = ptr.*;
        const sign: i64 = if (op[0] == '+') 1 else -1;
        switch (ptr.data) {
            .real => |*n| n.* += @floatFromInt(sign),
            .integer => |*n| {
                // Acid increments integer addresses by the current display width.
                const width: i64 = switch (ptr.fmt) {
                    'C', 'b', 'c' => 1,
                    'd', 'o', 'q', 'r', 'u', 'x' => 2,
                    'F', 'G', 'V', 'Y', 'W', 'Z' => 8,
                    'A', 'B', 'D', 'O', 'Q', 'R', 'S', 'U', 'X', 'a', 'f', 'g', 's' => 4,
                    else => return error.InvalidFormat,
                };
                n.* +%= sign * width;
            },
            else => return error.ExpectedNumber,
        }
        return if (prefix) ptr.* else original;
    }
    fn primary(p: *Parser, word: Str, depth: u16, active: bool) anyerror!Value {
        if (word.len == 0) return error.MissingExpression;
        if (eq(word, "++") or eq(word, "--")) return p.increment(token(&p.rest), word, true, active);
        if (eq(word, "(")) {
            const x = try p.expr(1, depth + 1, active);
            try p.expect(")");
            return x;
        }
        if (eq(word, "{")) return .list(try p.sequence("}", depth, active));
        if (eq(word, "-") or eq(word, "+") or eq(word, "!") or eq(word, "~")) {
            const v = try p.expr(13, depth + 1, active);
            if (!active) return .{};
            if (eq(word, "!")) return .int(@intFromBool(!v.truth()));
            if (eq(word, "+")) return v;
            if (eq(word, "~")) return .int(~try v.number());
            if (v.data == .real) return .real(-v.data.real);
            return .int(-%try v.number());
        }
        if (word[0] == '"' or word[0] == '\'') {
            if (word.len < 2 or word[word.len - 1] != word[0]) return error.UnterminatedString;
            var buf: std.ArrayList(u8) = .empty;
            var i: usize = 1;
            while (i < word.len - 1) : (i += 1) {
                var c = word[i];
                if (c == '\\') {
                    i += 1;
                    c = switch (word[i]) {
                        'n' => '\n',
                        't' => '\t',
                        'r' => '\r',
                        '0' => 0,
                        else => word[i],
                    };
                }
                try buf.append(p.s.a, c);
            }
            if (word[0] == '\'') return if (buf.items.len == 1) .int(buf.items[0]) else error.InvalidCharacter;
            return .string(buf.items);
        }
        if (std.ascii.isDigit(word[0])) {
            if (std.mem.indexOfScalar(u8, word, '.') != null) return .real(try std.fmt.parseFloat(f64, word));
            const radix: u8 = if (word.len > 1 and word[0] == '0' and std.ascii.isDigit(word[1])) 8 else 0;
            return .int(@bitCast(try std.fmt.parseInt(u64, word, radix)));
        }
        if (eq(word, "head") or eq(word, "tail") or eq(word, "append") or eq(word, "delete")) {
            const first = try p.expr(13, depth + 1, active);
            const pair = eq(word, "append") or eq(word, "delete");
            if (pair) try p.expect(",");
            const other: Value = if (pair) try p.expr(1, depth + 1, active) else .{};
            if (!active) return .{};
            const l = try first.elements();
            if (eq(word, "append")) return .list(try std.mem.concat(p.s.a, Value, &.{ l, &.{other} }));
            if (eq(word, "delete")) {
                const pos = std.math.cast(usize, try other.number()) orelse return error.Bounds;
                if (pos >= l.len) return error.Bounds;
                return .list(try std.mem.concat(p.s.a, Value, &.{ l[0..pos], l[pos + 1 ..] }));
            }
            if (l.len == 0) return .list(&.{});
            return if (eq(word, "head")) l[0] else .list(l[1..]);
        }
        if (!identifier(word[0])) return error.Syntax;
        if (p.eat("(")) {
            const args = try p.sequence(")", depth, active);
            return if (active) p.call(word, args) else .{};
        }
        if (!active or eq(p.peek(), "=")) return .{};
        return p.locals.get(word) orelse p.s.variables.get(word) orelse error.UndefinedVariable;
    }
    fn expr(p: *Parser, min: u8, depth: u16, active: bool) anyerror!Value {
        if (depth > 96) return error.TooDeep;
        const name = token(&p.rest);
        var v = try p.primary(name, depth, active);
        var assignable = identifier(name[0]) and !std.ascii.isDigit(name[0]);
        while (true) {
            const next = p.peek();
            if (eq(next, "++") or eq(next, "--")) {
                if (!assignable) return error.InvalidAssignment;
                v = try p.increment(name, token(&p.rest), false, active);
                assignable = false;
                continue;
            }
            if (p.eat("[")) {
                const idx = try p.expr(1, depth + 1, active);
                try p.expect("]");
                assignable = false;
                if (!active) continue;
                const i = std.math.cast(usize, try idx.number()) orelse return error.Bounds;
                v = switch (v.data) {
                    .list => |l| if (i < l.len) l[i] else return error.Bounds,
                    .string => |s| if (i < s.len) Value{ .data = .{ .integer = s[i] }, .fmt = 'c' } else return error.Bounds,
                    else => return error.NotIndexable,
                };
                continue;
            }
            if (next.len == 2 and next[0] == '\\' and min <= 2) {
                v.fmt = token(&p.rest)[1];
                assignable = false;
                continue;
            }
            const op = std.meta.stringToEnum(Ops, next) orelse break;
            if (op.prec() < min) break;
            _ = token(&p.rest);
            const skip = (op == .@"&&" and !v.truth()) or (op == .@"||" and v.truth());
            const rhs = try p.expr(if (op == .@"=") 1 else op.prec() + 1, depth + 1, active and !skip);
            if (active) {
                if (op == .@"=") {
                    if (!assignable) return error.InvalidAssignment;
                    if (p.locals.getPtr(name)) |ptr| ptr.* = rhs else try p.s.variables.put(p.s.a, name, rhs);
                    if (depth == 0) p.silent = true;
                    v = rhs;
                } else v = try op.apply(p.s.a, v, rhs);
            }
            assignable = false;
        }
        return v;
    }
};

test "Acid display formats, short circuit and list expressions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var w = Io.Writer.Allocating.init(a);
    var s: Session = .{ .a = a, .w = &w.writer };
    try s.statement("x=1+2*3; x; x\\D; print(\"hello\",x\\x); 0 && 1/0; head {2,3}; \"ab\"[1]");
    try std.testing.expectEqualStrings("0x00000007\n7\nhello0x0007\n00000000\n0x00000002\nb\n", w.written());
}

fn usage() u8 {
    std.debug.print("usage: acid [-c core] [-l module] [-m machine] [-qrw] [-k] [pid] [file]\n", .{});
    return 1;
}

pub fn run(io: Io, gpa: Alloc, args: []const [:0]const u8, w: *W) !u8 {
    // Function bodies, parameters, and variable names refer to their input text.
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var session = Session{ .a = a, .w = w, .io = io };
    try session.initSource("386");
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (eq(arg, "-q") or eq(arg, "-r")) continue;
        if (eq(arg, "-m")) {
            i += 1;
            if (i >= args.len) return usage();
            try session.initSource(args[i]);
            continue;
        }
        if (eq(arg, "-l")) {
            i += 1;
            if (i >= args.len) return usage();
            const source = Io.Dir.cwd().readFileAlloc(io, args[i], a, .unlimited) catch {
                std.debug.print("acid: cannot open {s}\n", .{args[i]});
                return 1;
            };
            session.statement(source) catch |err| {
                std.debug.print("acid: {s}: {s}\n", .{ args[i], @errorName(err) });
                return 1;
            };
            continue;
        }
        if (std.mem.startsWith(u8, arg, "-")) return usage();
        std.debug.print("acid: target debugging is not yet implemented\n", .{});
        return 1;
    }
    var buf: [65536]u8 = undefined;
    var input = Io.File.stdin().readerStreaming(io, &buf);
    var row: usize = 0;
    var block: std.ArrayList(u8) = .empty;
    var nesting: usize = 0;
    while (true) {
        if (nesting == 0) try w.writeAll("acid; ");
        try w.flush();
        const line = try input.interface.takeDelimiter('\n') orelse break;
        row += 1;
        var rest: Str = line;
        while (true) {
            const word = token(&rest);
            if (word.len == 0) break;
            if (eq(word, "{")) nesting += 1;
            if (eq(word, "}") and nesting != 0) nesting -= 1;
        }
        try block.appendSlice(a, line);
        try block.append(a, '\n');
        if (nesting != 0) continue;
        session.statement(block.items) catch |err| try w.print("<stdin>:{d}: {s}\n", .{ row, @errorName(err) });
        block = .empty;
    }
    if (nesting != 0) try w.print("<stdin>:{d}: missing closing brace\n", .{row});
    try w.writeByte('\n');
    return 0;
}

test "Acid function arguments and locals shadow global variables" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var w = Io.Writer.Allocating.init(a);
    var s: Session = .{ .a = a, .w = &w.writer };
    try s.statement("x=7;defn sq(x){local y; y=x*x; return y;}");
    try s.statement("print(sq(5),x)");
    try std.testing.expectEqualStrings("0x000000190x00000007\n", w.written());
}

test "Acid stops at return, skips inactive branches and includes both loop endpoints" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var w = Io.Writer.Allocating.init(a);
    var s: Session = .{ .a = a, .w = &w.writer };
    try s.statement("defn f(n){if n<=1 then return 1; return n*f(n-1);}");
    try s.statement("i=0;while i<3 do {i=i+1;} loop 2,4 do i=i+1; if 0 then unknown(); else print(f(i));");
    try std.testing.expectEqualStrings("0x000002d0\n", w.written());
}

test "Acid reads generated enum tables and uses the fallback for unknown values" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var w = Io.Writer.Allocating.init(a);
    var s: Session = .{ .a = a, .w = &w.writer };
    try s.statement("vals_E={0,7,}; names_E={\"A\",\"B\",}; defn E(v){local i; i=match(v,vals_E); if i>=0 then return names_E[i]; return \"???\";};");
    try s.statement("print(E(7),E(6))");
    try std.testing.expectEqualStrings("B???\n", w.written());
}
