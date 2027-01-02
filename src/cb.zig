const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const Allocator = std.mem.Allocator;
fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}
fn any(s: Str, set: []const Str) bool {
    for (set) |key| if (eq(s, key)) return true;
    return false;
}
fn word(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c >= 128;
}

const Token = struct {
    text: Str,
    gap: Str,
    kind: enum { atom, comment, directive, operator, subscript, unfinished_comment, unfinished_quote, unfinished_subscript, unfinished_directive },
};

fn scan(a: Allocator, input: Str) ![]Token {
    var tokens: std.ArrayList(Token) = .empty;
    var i: usize = 0;
    while (i < input.len) {
        const start = i;
        // The main cb scanner handles only spaces, tabs and LF as layout.
        // CR, vertical tab and form feed pass through as ordinary bytes.
        while (i < input.len and std.mem.findScalar(u8, " \t\n", input[i]) != null) i += 1;
        if (i == input.len) break;
        const begin = i;
        const rest = input[begin..];
        const c = input[i];
        i += 1;
        var kind: @FieldType(Token, "kind") = .operator;
        if (c == '#' or std.mem.startsWith(u8, rest, "//")) {
            kind = if (c == '#') .directive else .comment;
            while (i < input.len) : (i += 1) {
                if (input[i] == '\n' and (c != '#' or input[i - 1] != '\\')) break;
            }
            if (c == '#' and i == input.len) kind = .unfinished_directive;
        } else if (c == '[') {
            // cb copies subscripts literally, counting nested brackets.
            var level: usize = 1;
            while (i < input.len and level != 0) : (i += 1) {
                if (input[i] == '[') level += 1;
                if (input[i] == ']') level -= 1;
            }
            kind = if (level == 0) .subscript else .unfinished_subscript;
        } else if (std.mem.startsWith(u8, rest, "/*")) {
            kind = .comment;
            if (std.mem.find(u8, rest[2..], "*/")) |end| {
                i = begin + end + 4;
            } else {
                kind = .unfinished_comment;
                i = input.len;
            }
        } else if (c == '"' or c == '\'') {
            kind = .unfinished_quote;
            while (i < input.len) {
                const next = input[i];
                i += 1;
                if (next == c) {
                    // At physical EOF cb's getnl pushes back the closing
                    // quote, which the scanner takes as another opening.
                    if (i < input.len) kind = .atom;
                    break;
                }
                if (next == '\\' and i < input.len) i += 1;
            }
        } else if (word(c)) {
            kind = .atom;
            while (i < input.len and word(input[i])) i += 1;
        } else {
            for ([_]Str{ "<<=", ">>=", "+=", "-=", "*=", "/=", "%=", "&=", "|=", "^=", "<<", ">>", "<=", ">=", "==", "!=", "&&", "||", "++", "--", "->" }) |op| {
                if (std.mem.startsWith(u8, rest, op)) {
                    i = begin + op.len;
                    break;
                }
            }
        }
        try tokens.append(a, .{ .text = input[begin..i], .gap = input[start..begin], .kind = kind });
    }
    return tokens.items;
}

fn control(s: Str) bool {
    return any(s, &.{ "if", "for", "while", "switch" });
}
fn dataType(s: Str) bool {
    return any(s, &.{ "int", "float", "double", "long", "short", "char", "unsigned" });
}
fn typeKeyword(s: Str) bool {
    return dataType(s) or any(s, &.{ "extern", "register", "static", "typedef" });
}
fn binary(s: Str, prev: Str, in_expression: bool) bool {
    if (any(s, &.{ "*", "&", "-" })) return in_expression and prev.len > 0 and (word(prev[0]) or (eq(prev, ")") or prev[0] == '['));
    return any(s, &.{ "+", "/", "%", "|", "^", "=", "<", ">", "?", "<<=", ">>=", "+=", "-=", "*=", "/=", "%=", "&=", "|=", "^=", "<<", ">>", "<=", ">=", "==", "!=", "&&", "||" });
}

const Style = struct {
    strict: bool = false,
    join: bool = false,
    limit: usize = 2048,
    max_tabs: usize = 8,

    const Block = enum { code, aggregate, enumeration, initializer };

    fn opening(parent: Block, before: Str, prev: Str) Block {
        if (eq(prev, "=")) return .initializer;
        if (parent == .initializer) return .initializer;
        if (eq(prev, "enum") or eq(before, "enum")) return .enumeration;
        if (any(before, &.{ "struct", "union" }) or any(prev, &.{ "struct", "union" })) return .aggregate;
        return .code;
    }

    // In strict mode cb leaves two blank lines after top-level bodies.
    // When it consumes a pair of braces, the final newline remains unread.
    fn lineBreaks(lines: usize, top_level: bool, paired: bool) usize {
        const minimum: usize = if (top_level) 3 else 1;
        return @max(minimum, lines + @as(usize, @intFromBool(paired)));
    }

    fn format(style: Style, a: Allocator, input: Str, out: *Io.Writer) !?Str {
        const tokens = try scan(a, input);
        const leading = if (tokens.len == 0) input else tokens[0].gap;
        try out.splatByteAll('\n', std.mem.countScalar(u8, leading, '\n'));
        if (tokens.len == 0) return null;
        const last = tokens[tokens.len - 1];
        const trailing = input[@intFromPtr(last.text.ptr) - @intFromPtr(input.ptr) + last.text.len ..];
        const trailing_lines = std.mem.countScalar(u8, trailing, '\n');
        // cb leaves an unfinished line in its local buffer at EOF. Only
        // stage output for inputs that can end with such a partial line.
        const diagnostic: ?Str = switch (last.kind) {
            .unfinished_quote => "saw EOF while looking for \" or '\n",
            .unfinished_subscript => "saw EOF while looking for ]\n",
            .unfinished_directive => "saw EOF while looking for newline\n",
            else => null,
        };
        const pending = diagnostic != null or last.kind == .unfinished_comment or
            (trailing_lines == 0 and last.kind != .comment and !any(last.text, &.{ ";", "{", "}", ":" }));
        var staging = Io.Writer.Allocating.init(a);
        const w = if (pending) &staging.writer else out;
        var committed: usize = 0;
        var blocks: std.ArrayList(Block) = .empty;
        var depth: usize = 0;
        // cb hides the second of two opening braces, then consumes
        // adjacent closing braces together while in its SINIT state.
        // Text indentation can therefore differ from syntactic depth.
        var hidden_open = false;
        var hidden_close = false;
        var sinit = false;
        var declaration = false;
        var paired_end = false;
        var after_initializer = false;
        var folded = false;
        var extra: usize = 0;
        var parens: usize = 0;
        var do_depth: std.ArrayList(usize) = .empty;
        const If = struct { depth: usize, extra: usize };
        var ifs: std.ArrayList(If) = .empty;
        var cond = false;
        var in_case = false;
        var conditional = false;
        var column: usize = 0;
        var prev: Str = "";
        var prev_binary = false;
        var break_line = false;
        var more_tabs = false;
        var previous_function = false;
        var paired_separator = false;
        for (tokens, 0..) |t, index| {
            const s = t.text;
            const next = if (index + 1 < tokens.len) tokens[index + 1].text else "";
            const newlines = std.mem.countScalar(u8, t.gap, '\n');
            const gap = t.gap[0 .. std.mem.findScalar(u8, t.gap, '\n') orelse t.gap.len];
            if (t.kind == .unfinished_directive and newlines != 0 and any(prev, &.{ ";", "}", ")" })) {
                // getnext scans a following preprocessor line into its
                // lookahead buffer before finishing the current line.
                try out.writeAll(if (eq(prev, "}")) staging.written()[0..committed] else staging.written());
                return "can't look past huge comment - quiting\n";
            }
            const before = if (index >= 2) tokens[index - 2].text else "";
            const cast = eq(prev, ")") and dataType(before);
            const struct_type = any(before, &.{ "struct", "union", "enum" }) and prev.len != 0 and word(prev[0]);
            if (parens == 0 and gap.len != 0 and (typeKeyword(prev) or any(prev, &.{ "struct", "union", "enum" }))) declaration = true;
            const op = (binary(s, prev, depth > 0 and !declaration) and !(cast or struct_type)) or (eq(s, ":") and conditional);
            const brace = eq(s, "{");
            const closing = eq(s, "}");
            const parent = blocks.getLastOrNull() orelse .code;
            const block = if (brace) opening(parent, before, prev) else parent;
            const row_open = brace and parent == .initializer and ((eq(prev, "{") and !hidden_open) or (eq(prev, ",") and eq(before, "}") and hidden_close));
            const paired = closing and eq(prev, "}") and hidden_close;
            const row_close = closing and block == .initializer and !paired and (eq(next, ",") or (sinit and eq(next, "}")));
            const case = any(s, &.{ "case", "default" });
            const after_tag = eq(prev, "}") and declaration and !break_line;
            const continued = (parens != 0 or (!declaration and !typeKeyword(prev))) and newlines > 0 and !break_line and depth > 0 and !brace and !eq(prev, "else") and !eq(prev, "do");
            var split = break_line or newlines != 0;
            if (continued and style.join and (!closing or parent == .code)) split = false;
            if ((style.strict and struct_type) or (after_tag and newlines == 1)) split = false;
            if (style.strict and brace and depth > 0 and eq(prev, ")")) split = false;
            if (closing) {
                while (ifs.getLastOrNull()) |item| {
                    if (item.depth < depth) break;
                    _ = ifs.pop();
                }
                _ = blocks.pop();
                if (!row_close) depth -|= 1;
                extra = 0;
                // Only a completed statement forces a line break before
                // the brace. Unfinished statements are flushed in place.
                if (eq(prev, "}")) split = true;
                if (row_close) split = eq(prev, "}");
            }
            if (t.kind == .comment and newlines == 0) split = false;
            if (split and column != 0) {
                // getnl discards horizontal space only when a newline follows.
                const trimmed = newlines != 0 and any(prev, &.{ ";", "{", "}", ")" });
                if (style.strict and prev_binary and newlines != 0) try w.writeByte(' ');
                if (!trimmed and (break_line or !style.strict) and !(index > 0 and tokens[index - 1].kind == .comment) and !any(prev, &.{ "else", "do" })) try w.writeAll(gap);
                try w.splatByteAll('\n', lineBreaks(newlines, previous_function, paired_separator));
                if (style.strict and closing and block == .initializer and eq(prev, ",") and eq(before, "}") and newlines != 0) try w.writeByte('\n');
                committed = w.end;
                column = 0;
            }
            if (more_tabs and !brace and !closing) extra += 1;
            if (eq(s, "if")) try ifs.append(a, .{ .depth = depth, .extra = extra });
            if (eq(s, "else")) {
                if (ifs.getLastOrNull()) |item| if (item.depth == depth) {
                    extra = item.extra;
                    _ = ifs.pop();
                };
            }
            more_tabs = false;
            previous_function = false;
            paired_separator = false;
            break_line = false;
            const label = eq(next, ":") and !conditional and !in_case and parent != .aggregate;
            const indent = if (t.kind == .directive) 0 else (depth + extra) -| @as(usize, @intFromBool(case or label));
            var spacing: Str = "";
            if (column != 0) {
                spacing = if (after_tag and newlines == 1) t.gap[gap.len + 1 ..] else if (newlines != 0) " " else gap;
                if (eq(prev, "}") and (eq(s, "else") or (style.strict and eq(s, "while")))) spacing = " ";
                if (style.strict and t.kind != .comment) {
                    if (typeKeyword(prev) and gap.len != 0 and !eq(s, ")")) {
                        spacing = if (parens == 0 and dataType(prev) and !typeKeyword(s)) "\t" else " ";
                    } else if (struct_type or any(prev, &.{ "struct", "union", "enum" })) {
                        spacing = " ";
                    } else if (control(prev) or any(prev, &.{ "else", "do", ";" })) {
                        spacing = " ";
                    } else if (newlines == 0) {
                        // gotop consumes at most one literal space. Binary
                        // operators and commas emit one back. putspace
                        // before an operator skips only an existing space.
                        const pad = prev_binary or eq(prev, ",");
                        if (spacing.len > 0 and spacing[0] == ' ') {
                            if (!pad and any(prev, &.{ "*", "&", "-", "++", "--", "!", "~", "->" })) spacing = spacing[1..];
                        } else if (pad) {
                            spacing = if (spacing.len == 0) " " else try std.mem.concat(a, u8, &.{ " ", spacing });
                        }
                        if ((op or brace) and !std.mem.endsWith(u8, spacing, " ")) {
                            spacing = if (spacing.len == 0) " " else try std.mem.concat(a, u8, &.{ spacing, " " });
                        }
                    }
                }
                if (style.strict and (row_close or (hidden_open and eq(prev, "{")) or (eq(prev, "}") and (t.kind == .atom or eq(s, "*"))))) spacing = " ";
                // putch tests the current column at a breakable character.
                // An operator is emitted before breaking, a space is dropped.
                const boundary = if (style.strict) prev_binary or (op and gap.len == 0) or eq(prev, ",") else spacing.len != 0 or prev_binary;
                if (!folded and boundary and column >= style.limit and column > indent * 8) {
                    try w.writeByte('\n');
                    try w.splatByteAll('\t', indent);
                    if (indent > 0) try w.writeAll("    ");
                    if (!(prev_binary and column > style.limit)) spacing = "";
                    column = indent * 8;
                }
            } else {
                if ((indent > style.max_tabs) != folded) {
                    folded = !folded;
                    try w.writeAll(if (folded) "/* code folded from here */\n" else "/* unfolding */\n");
                }
                try w.splatByteAll('\t', if (folded) indent - style.max_tabs else indent);
                column = indent * 8;
                if (style.strict and parent == .initializer and ((brace and !row_open) or row_close)) spacing = " ";
                if (style.strict and op and newlines != 0) spacing = " ";
                if (continued and !style.join and !closing) {
                    try w.writeAll("    ");
                    column += 4;
                }
            }
            try w.writeAll(spacing);
            // outs writes the unfinished statement before ptabs emits
            // the enclosing indentation on the same line.
            if (closing and !row_close and !split and index > 0) try w.splatByteAll('\t', indent);
            try w.writeAll(s);
            column += spacing.len + s.len;
            if (pending and (t.kind == .unfinished_quote or t.kind == .unfinished_comment)) {
                var escaped = false;
                for (s, 0..) |byte, pos| {
                    if (!escaped and byte == '\n') committed = w.end - s.len + pos + 1;
                    escaped = t.kind == .unfinished_quote and !escaped and byte == '\\';
                }
            }
            if (case) in_case = true;
            if (eq(s, "?")) conditional = true;
            if (eq(s, "(")) {
                if (parens == 0) cond = control(prev);
                parens += 1;
            } else if (eq(s, ")")) {
                committed = w.end;
                parens -|= 1;
                if (parens == 0) {
                    if (style.strict and depth == 0 and !any(next, &.{ ";", ",", "(" }) and !std.mem.startsWith(u8, next, "[")) break_line = true;
                    if (cond and !eq(next, "{") and !eq(next, ";") and (style.strict or (index + 1 < tokens.len and std.mem.findScalar(u8, tokens[index + 1].gap, '\n') != null))) {
                        break_line = true;
                        more_tabs = true;
                    }
                    cond = false;
                }
            } else if (brace) {
                try blocks.append(a, block);
                hidden_open = row_open;
                // In non-strict mode DATADEF survives a same-line function
                // brace until the first statement or control keyword.
                if (block == .code and (style.strict or newlines != 0 or depth != 0)) declaration = false;
                // A row following a comma inherits the existing state.
                if (block == .initializer and (!row_open or eq(prev, "{"))) sinit = row_open;
                if (!row_open) depth += 1;
                if (eq(prev, "do")) try do_depth.append(a, depth);
                break_line = !row_open;
            } else if (closing) {
                declaration = block == .aggregate or block == .enumeration;
                hidden_close = row_close;
                if (row_close and eq(next, "}")) sinit = false;
                paired_end = paired;
                const loop = do_depth.getLastOrNull() == depth + 1;
                if (loop) _ = do_depth.pop();
                break_line = !any(next, &.{ ";", ",", "else" }) and !(loop and eq(next, "while"));
                if ((block == .aggregate or block == .enumeration) and next.len != 0 and (word(next[0]) or eq(next, "*"))) break_line = false;
                after_initializer = block == .initializer and depth == 0;
                previous_function = style.strict and depth == 0 and break_line;
            } else if (eq(s, ",") and eq(prev, "}") and parent == .initializer) {
                break_line = !hidden_close or eq(next, "{") or style.strict;
            } else if (eq(s, ";") and parens == 0) {
                declaration = false;
                previous_function = style.strict and after_initializer;
                paired_separator = after_initializer and paired_end;
                after_initializer = false;
                break_line = true;
                extra = 0;
            } else if (eq(s, ":")) {
                if (!conditional and parent != .aggregate) {
                    break_line = true;
                    in_case = false;
                }
                conditional = false;
            } else if ((eq(s, "else") and !any(next, &.{ "if", "{" }) and style.strict) or (eq(s, "do") and !eq(next, "{"))) {
                try w.writeByte(' ');
                break_line = true;
                more_tabs = true;
            } else if (t.kind == .directive or t.kind == .comment) break_line = true;
            prev = s;
            prev_binary = op and !in_case;
        }
        if (pending) {
            try out.writeAll(staging.written()[0..committed]);
            if (break_line and eq(prev, ")")) try out.writeByte('\n');
            return diagnostic;
        }
        if (trailing_lines == 0 and break_line) try w.writeAll(trailing);
        // At EOF cb emits another line if strict initializer lookahead
        // runs out of newlines before the usual two blank lines.
        if (previous_function and eq(prev, ";") and trailing_lines < @as(usize, if (paired_separator) 2 else 3)) try w.writeByte('\n');
        try w.splatByteAll('\n', lineBreaks(trailing_lines, previous_function, paired_separator));
        return null;
    }
};

pub fn run(io: Io, alloc: Allocator, argv: []const [:0]const u8, out: *Io.Writer) !u8 {
    var style = Style{};
    var args = argv;
    while (args.len > 0 and args[0].len >= 2 and args[0][0] == '-') {
        const arg = args[0];
        args = args[1..];
        switch (arg[1]) {
            's' => style.strict = true,
            'j' => style.join = true,
            'l' => {
                const value = if (arg.len > 2) arg[2..] else blk: {
                    if (args.len == 0) return error.Usage;
                    const v = args[0];
                    args = args[1..];
                    break :blk v;
                };
                const n = @import("filesystem.zig").number(value, 10);
                style.max_tabs = n / 8 -| 2;
                style.limit = n - (n +| 5) / 10;
            },
            else => {
                std.debug.print("cb: illegal option {c}\n", .{arg[1]});
                return 1;
            },
        }
    }
    var buf: [8192]u8 = undefined;
    for (0..@max(args.len, 1)) |i| {
        const f = if (args.len == 0) Io.File.stdin() else Io.Dir.cwd().openFile(io, args[i], .{}) catch {
            std.debug.print("cb: cannot open input file {s}\n", .{args[i]});
            return 1;
        };
        defer if (args.len != 0) f.close(io);
        var r = f.readerStreaming(io, &buf);
        const data = try r.interface.allocRemaining(alloc, .unlimited);
        defer alloc.free(data);
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        if (try style.format(arena.allocator(), data, out)) |message| {
            std.debug.print("{s}", .{message});
            return 1;
        }
    }
    return 0;
}

test "cb preserves braces in string literals while indenting blocks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var buf: [256]u8 = undefined;
    var w = Io.Writer.fixed(&buf);
    _ = try (Style{}).format(arena.allocator(), "void f(){puts(\"};\");return;}\n", &w);
    try std.testing.expectEqualStrings("void f(){\n\tputs(\"};\");\n\treturn;\n}\n", w.buffered());
}
