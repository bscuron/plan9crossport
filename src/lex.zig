// Lex grammar reader and C scanner generator. The pattern compiler is shared
// with libregexp. Scanner programs keep byte-oriented transitions as in lex.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Str = []const u8;
const regex = @import("regexp.zig");

fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}
fn starts(a: Str, b: Str) bool {
    return std.mem.startsWith(u8, a, b);
}
fn has(s: Str, c: u8) bool {
    return std.mem.findScalar(u8, s, c) != null;
}
fn literal(w: *Io.Writer, c: u8) !void {
    if (has("\\^$[]().*?+|-", c)) try w.writeByte('\\');
    try @import("utf.zig").write(w, c);
}
fn escaped(s: *Str) !u8 {
    if (s.len == 0) return error.MissingEscape;
    const c = s.*[0];
    s.* = s.*[1..];
    if (c >= '0' and c <= '7') {
        var n: u8 = c - '0';
        for (0..2) |_| {
            if (s.len == 0 or s.*[0] < '0' or s.*[0] > '7') break;
            n = n *% 8 +% (s.*[0] - '0');
            s.* = s.*[1..];
        }
        return n;
    }
    return switch (c) {
        'n' => '\n',
        'r' => '\r',
        't' => '\t',
        'b' => 8,
        'f' => 12,
        else => c,
    };
}
// Lex has a byte alphabet. Reserve a non-byte rune for a zero-width
// trailing-context marker in the intermediate regexp.
const marker = "\u{100}";
const Context = struct {
    begin: usize,
    cut: usize,
    closed: bool = false,
    dollar: bool = false,

    // Finish the marker when its parenthesized expression closes, so
    // counted repetition can duplicate the marker along with the operand.
    fn close(ctx: *?Context, begin: usize, w: *Io.Writer.Allocating, a: Allocator) !void {
        const c = if (ctx.*) |*value| value else return;
        if (c.closed or c.begin != begin) return;
        const body = try a.dupe(u8, w.written()[begin..]);
        const cut = c.cut - begin;
        w.writer.end = begin;
        if (!c.dollar) try w.writer.writeByte('(');
        try w.writer.writeAll(body[0..cut]);
        try w.writer.writeAll(if (c.dollar) marker else ")" ++ marker ++ "(");
        try w.writer.writeAll(body[cut..]);
        if (!c.dollar) try w.writer.writeByte(')');
        c.closed = true;
    }
};
const Rule = struct { re: regex.Regex, start: usize, states: u64, bol: bool, trailing: bool, action: Str };
// cpyact accepts either a compound statement or a single statement.
const Action = struct {
    started: bool = false,
    shared: bool = false,
    depth: i32 = 0,
    comment: bool = false,
    quote: u8 = 0,
    fn scan(b: *Action, s: Str) ?usize {
        var i: usize = 0;
        while (i < s.len) : (i += 1) {
            const c = s[i];
            if (b.comment) {
                if (starts(s[i..], "*/")) {
                    b.comment = false;
                    i += 1;
                }
                continue;
            }
            if (b.quote != 0) {
                if (c == '\\') i += 1 else if (c == b.quote) b.quote = 0;
                continue;
            }
            if (has(" \t", c)) continue;
            if (!b.started and c == '|') {
                b.shared = true;
                return i;
            }
            b.started = true;
            if (c == ';' and b.depth == 0) return i;
            if (starts(s[i..], "/*")) {
                b.comment = true;
                i += 1;
                continue;
            }
            if (c == '"' or c == '\'') {
                b.quote = c;
                continue;
            }
            if (c == '{') b.depth += 1;
            if (c == '}') {
                b.depth -= 1;
                if (b.depth == 0) return i;
            }
        }
        return null;
    }
};
const Generator = struct {
    a: Allocator,
    defs: std.StringHashMapUnmanaged(Str) = .empty,
    states: std.StringHashMapUnmanaged(u6) = .empty,
    rules: std.ArrayList(Rule) = .empty,
    condition_bytes: usize = 0,
    condition_lists: std.StringHashMapUnmanaged(void) = .empty,
    nodes: usize = 0,
    tree_limit: usize = 1000,
    tree_used: usize = 0,
    tree_discarded: usize = 0,
    line: usize = 0,
    warnings: ?*Io.Writer = null,
    output_started: bool = false,

    // lgate opens lex.yy.c only when a directive or the rules need it.
    fn beginOutput(g: *Generator, w: *Io.Writer, nine: bool) !void {
        if (g.output_started) return;
        g.output_started = true;
        if (nine) try w.writeAll("#include <u.h>\n#include <libc.h>\n");
        try w.writeAll(preamble);
    }

    fn diagnostic(g: *Generator, comptime fmt: Str, args: anytype) !void {
        if (g.warnings) |out| try out.print(fmt ++ "\n", args) else std.debug.print(fmt ++ "\n", args);
    }

    fn mark(g: *Generator, ctx: *?Context, begin: usize, cut: usize, dollar: bool) !void {
        if (ctx.*) |old| {
            try g.diagnostic("{d}: (Warning) Extra slash removed", .{g.line + 1});
            // Slash is left-associative and has lower precedence than
            // alternation, dollar and operations inside parentheses.
            if (old.closed or (begin <= old.begin and !dollar)) return;
        }
        ctx.* = .{ .begin = begin, .cut = cut, .dollar = dollar };
    }

    // The C generator allocates nodes numbered 0 through %e inclusive.
    // Track that tree separately from our more compact NFA.
    fn charge(g: *Generator, n: usize) !void {
        if (n > g.tree_limit + 1 - g.tree_used - g.tree_discarded) return error.ParseTreeTooBig;
        g.tree_used += n;
    }

    // ITER has lower precedence than implicit concatenation in parser.y.
    // For example, ab{2} repeats ab, while ab+ repeats only b.
    fn iterate(g: *Generator, w: *Io.Writer.Allocating, start: usize, tree_start: usize, key: Str, suffix: Str) !void {
        const atoi = @import("strtol.zig").atoi;
        var parts = std.mem.splitScalar(u8, key, ',');
        const first = parts.next().?;
        const second = parts.next();
        if (parts.next() != null or !digits(first) or (second != null and !digits(second.?))) return error.InvalidRepetition;
        var lo = atoi(first);
        const unlimited = second != null and second.?.len == 0;
        var hi = lo;
        var seed = false;
        if (second != null and !unlimited) {
            hi = atoi(second.?);
            if (lo > hi) std.mem.swap(i32, &lo, &hi);
            if (hi <= 0) {
                try g.diagnostic("{d}: (Warning) Iteration range must be positive", .{g.line});
                return;
            }
            // The finite-range production seeds its alternatives with
            // one copy even when the lower endpoint is zero.
            seed = lo == 0;
            lo = @max(1, lo);
        } else if (lo < 0) {
            try g.diagnostic("{d}: (Warning) Can't have negative iteration", .{g.line});
            return;
        }
        if (start == w.written().len) return error.InvalidRepetition;
        // parser.y builds a separate concatenation for each length,
        // joined by BAR nodes. Each extra copy therefore costs the
        // operand subtree plus one node, even across alternatives.
        const upper: u64 = @intCast(hi);
        var copies = @max(1, upper);
        if (second != null and !unlimited) {
            const lower: u64 = @intCast(lo);
            copies = (upper + lower) * (upper - lower + 1) / 2;
            if (seed) copies += 1;
        }
        const width = g.tree_used - tree_start;
        const extra = (copies - 1) *| (width + 1) +| @as(u64, @intFromBool(unlimited or upper == 0));
        try g.charge(std.math.cast(usize, extra) orelse return error.ParseTreeTooBig);
        if (hi > 1024) return error.InvalidRepetition;
        const count: usize = @intCast(if (unlimited) @max(1, hi) else hi);
        const atom = try g.a.dupe(u8, w.written()[start..]);
        if (atom.len * count > 1024 * 1024) return error.InvalidRepetition;
        w.writer.end = start;
        if (count == 0) {
            // The replaced operand still occupies slots but is no
            // longer part of a subtree duplicated by a later ITER.
            g.tree_discarded += width;
            g.tree_used -= width;
            // An optional empty character class represents the empty word.
            try w.writer.writeAll("[]?");
            return;
        }
        const wrap = suffix.len != 0 and has("*+?", suffix[0]);
        if (wrap) try w.writer.writeByte('(');
        for (0..count) |i| {
            const tail = unlimited and i + 1 == count;
            if (tail or i >= lo) try w.writer.writeByte('(');
            try w.writer.writeAll(atom);
            if (tail) {
                try w.writer.writeAll(if (lo == 0) ")*" else ")+");
            } else if (i >= lo) try w.writer.writeAll(")?");
        }
        if (wrap) try w.writer.writeByte(')');
    }

    fn digits(text: Str) bool {
        for (text) |ch| if (!std.ascii.isDigit(ch)) return false;
        return true;
    }

    fn classByte(s: *Str) !u8 {
        if (s.len == 0) return error.InvalidPattern;
        const c = s.*[0];
        s.* = s.*[1..];
        return if (c == '\\') try escaped(s) else c;
    }

    fn characterClass(g: *Generator, w: *Io.Writer, s: *Str) !void {
        try w.writeByte('[');
        if (starts(s.*, "^")) {
            s.* = s.*[1..];
            try w.writeByte('^');
        }
        while (!starts(s.*, "]")) {
            const first = try classByte(s);
            if (!starts(s.*, "-") or starts(s.*, "-]")) {
                try literal(w, first);
                continue;
            }
            s.* = s.*[1..];
            const last = try classByte(s);
            const lo = @min(first, last);
            const hi = @max(first, last);
            if (!(('A' <= lo and hi <= 'Z') or ('a' <= lo and hi <= 'z') or ('0' <= lo and hi <= '9'))) {
                try g.diagnostic("{d}: (Warning) Non-portable Character Class", .{g.line});
            }
            // parser.y marks the original first byte, swaps reversed
            // endpoints, then fills from lo+1 through hi inclusively.
            try literal(w, if (first > last) lo + 1 else lo);
            try w.writeByte('-');
            try literal(w, hi);
        }
        s.* = s.*[1..];
        try w.writeByte(']');
    }

    fn translate(g: *Generator, w: *Io.Writer.Allocating, input: Str, boundary: *?Context, depth: u8) anyerror!void {
        if (depth >= 32) return error.RecursiveDefinition;
        var s = input;
        var quote = false;
        const begin = w.written().len;
        var sequence = begin;
        var tree_start = g.tree_used;
        var letters = false;
        var quote_start: usize = 0;
        var groups: [128]struct { begin: usize, sequence: usize, tree_start: usize } = undefined;
        var group: usize = 0;
        while (s.len > 0) {
            if (w.written().len > 1024 * 1024) return error.PatternTooLarge;
            const c = s[0];
            s = s[1..];
            // RSTR extends an alphabetic or quoted string with one node.
            // Separate atoms require an additional concatenation node.
            const extending = letters and std.ascii.isAlphabetic(c) and !(s.len > 0 and has("*+?", s[0]));
            letters = !quote and std.ascii.isAlphabetic(c);
            if (c == '"') {
                quote = !quote;
                if (quote) {
                    if (g.tree_used > tree_start) try g.charge(1);
                    quote_start = w.written().len;
                } else if (quote_start == w.written().len) {
                    try g.charge(1);
                    try w.writer.writeAll("[]?");
                } else if (s.len != 0 and has("*+?", s[0])) {
                    const text = try g.a.dupe(u8, w.written()[quote_start..]);
                    w.writer.end = quote_start;
                    try w.writer.print("({s})", .{text});
                }
                continue;
            }
            if (!quote and c == '/') {
                try g.charge(if (boundary.* == null) 3 else 1);
                tree_start = g.tree_used;
                try g.mark(boundary, if (group == 0) begin else groups[group - 1].begin, w.written().len, false);
                sequence = w.written().len;
                continue;
            }
            if (!quote and c == '{' and s.len > 0) {
                const close = std.mem.findScalar(u8, s, '}') orelse return error.BadDefinition;
                const key = s[0..close];
                s = s[close + 1 ..];
                if (key.len != 0 and std.ascii.isDigit(key[0])) {
                    try g.iterate(w, sequence, tree_start, key, s);
                } else if (g.defs.get(key)) |definition| {
                    if (g.tree_used > tree_start) try g.charge(1);
                    try w.writer.writeByte('(');
                    try g.translate(w, definition, boundary, depth + 1);
                    try w.writer.writeByte(')');
                } else {
                    try g.diagnostic("{d}: (Warning) Definition {s} not found", .{ g.line, key });
                }
                continue;
            }
            if (quote) {
                try g.charge(1);
            } else if (c == '|') {
                try g.charge(1);
                tree_start = g.tree_used;
            } else if (has("*+?", c)) {
                try g.charge(1);
            } else if (c == '$' and (s.len == 0 or has("|/", s[0]))) {
                try g.charge(if (boundary.* == null) 4 else 2);
            } else if (c != ')') {
                if (!extending and g.tree_used > tree_start) try g.charge(1);
                if (c != '(') try g.charge(1);
            }
            if (c == '\\') {
                try literal(&w.writer, try escaped(&s));
                continue;
            }
            if (quote) {
                try literal(&w.writer, c);
                continue;
            }
            if (c == '[') {
                try g.characterClass(&w.writer, &s);
                continue;
            }
            if (c == '(') {
                if (group == groups.len) return error.TooManyGroups;
                groups[group] = .{ .begin = w.written().len + 1, .sequence = sequence, .tree_start = tree_start };
                tree_start = g.tree_used;
                sequence = groups[group].begin;
                group += 1;
            }
            if (c == ')' and group > 0) {
                group -= 1;
                sequence = groups[group].sequence;
                tree_start = groups[group].tree_start;
                try Context.close(boundary, groups[group].begin, w, g.a);
            }
            if (c == '$' and (s.len == 0 or has("|/", s[0]))) {
                try g.mark(boundary, if (group == 0) begin else groups[group - 1].begin, w.written().len, true);
                try w.writer.writeByte('\n');
                continue;
            }
            if (c == '|') sequence = w.written().len + 1;
            if (c == '^' or c == '$') try w.writer.writeByte('\\');
            try @import("utf.zig").write(&w.writer, c);
        }
        if (quote) return error.InvalidPattern;
        try Context.close(boundary, begin, w, g.a);
    }
    // A start list is read before pattern whitespace is significant.
    // Lex stores ordered lists of state numbers terminated by a zero,
    // sharing identical lists but charging for repeated names in a list.
    fn conditions(g: *Generator, line: *Str) !u64 {
        if (!starts(line.*, "<")) return std.math.maxInt(u64);
        line.* = line.*[1..];
        var mask: u64 = 0;
        var ids: [256]u8 = undefined;
        var n: usize = 0;
        while (true) {
            const end = std.mem.findAny(u8, line.*, ",>") orelse return error.UnknownState;
            // An empty entry returns its delimiter as a literal character.
            if (end == 0) return std.math.maxInt(u64);
            const key = line.*[0..end];
            if (g.states.get(key)) |state| {
                mask |= @as(u64, 1) << state;
                if (n == ids.len) return error.TooManyConditionsUsed;
                ids[n] = @as(u8, state) + 1;
                n += 1;
            } else {
                try g.diagnostic("{d}: (Warning) Undefined start condition {s}", .{ g.line, key });
            }
            const done = line.*[end] == '>';
            line.* = line.*[end + 1 ..];
            if (done) break;
        }
        if (!g.condition_lists.contains(ids[0..n])) {
            g.condition_bytes += n + 1;
            if (g.condition_bytes > ids.len) return error.TooManyConditionsUsed;
            try g.condition_lists.put(g.a, try g.a.dupe(u8, ids[0..n]), {});
        }
        return mask;
    }
    fn rule(g: *Generator, pattern: Str, action: Str, mask: u64) !void {
        var s = pattern;
        const bol = starts(s, "^");
        if (bol) s = s[1..];
        var pattern_out = Io.Writer.Allocating.init(g.a);
        var boundary: ?Context = null;
        try g.translate(&pattern_out, s, &boundary, 0);
        // NEWE consumes the action and newline before joining rules.
        var finish: usize = 2;
        if (g.rules.items.len != 0) finish += 1;
        if (bol) finish += 1;
        if (mask != std.math.maxInt(u64)) finish += 1;
        g.charge(finish) catch |err| {
            g.line += 1;
            return err;
        };
        const re = try regex.compile(g.a, pattern_out.written(), .{});
        try g.rules.append(g.a, .{ .re = re, .states = mask, .start = g.nodes, .bol = bol, .trailing = boundary != null, .action = action });
        g.nodes += re.code.items.len;
        if (g.nodes > 100000) return error.ScannerTooLarge;
    }
    fn tables(g: *Generator, w: *Io.Writer) !void {
        try w.print("#define YY_NODES {d}\n#define YY_RULES {d}\n", .{ g.nodes, g.rules.items.len });
        try w.writeAll("static const struct yyentry {int pc, bol; unsigned long long mask;} yyentries[] = {\n");
        for (g.rules.items) |r| try w.print("{{{d},{d},0x{x}ULL}},\n", .{ r.start + r.re.start, @intFromBool(r.bol), r.states });
        try w.writeAll("};\nstatic const struct yynode {int next, branch; unsigned char bits[32];} yynodes[] = {\n");
        for (g.rules.items, 1..) |r, id| {
            for (r.re.code.items) |inst| {
                switch (inst.op) {
                    .accept => try w.print("{{-{d},-1,{{0}}}},\n", .{id}),
                    .split => |alt| try w.print("{{{d},{d},{{0}}}},\n", .{ r.start + inst.next, r.start + alt }),
                    .jump, .open, .close => try w.print("{{{d},{d},{{0}}}},\n", .{ r.start + inst.next, r.start + inst.next }),
                    else => {
                        if (inst.op == .char and inst.op.char == 0x100) {
                            try w.print("{{{d},-2,{{0}}}},\n", .{r.start + inst.next});
                            continue;
                        }
                        var bits: [32]u8 = @splat(0);
                        for (0..256) |c| {
                            const ok = switch (inst.op) {
                                .char => |ch| ch == c,
                                .dot => c != '\n',
                                .class => |cl| blk: {
                                    for (r.re.ranges.items[cl.start..cl.end]) |range| if (c >= range.lo and c <= range.hi) break :blk !cl.negated;
                                    break :blk cl.negated;
                                },
                                else => return error.UnsupportedPattern,
                            };
                            if (ok) bits[c / 8] |= @as(u8, 1) << @intCast(c % 8);
                        }
                        try w.print("{{{d},-1,{{", .{r.start + inst.next});
                        for (bits) |v| try w.print("{d},", .{v});
                        try w.writeAll("}},\n");
                    },
                }
            }
        }
        try w.writeAll("};\n");
    }
    fn generate(g: *Generator, input: Str, w: *Io.Writer, nine: bool) !void {
        var lines = std.mem.splitScalar(u8, input, '\n');
        var definition_count: usize = 0;
        var definition_bytes: usize = 0;
        var state_count: usize = 1;
        var state_bytes: usize = "INITIAL".len + 1;
        try g.states.put(g.a, "INITIAL", 0);
        var embedded = false;
        var section: u8 = 0;
        var local = Io.Writer.Allocating.init(g.a);
        var trailer = Io.Writer.Allocating.init(g.a);
        while (lines.next()) |raw| {
            g.line += 1;
            var line = std.mem.trimEnd(u8, raw, "\r");
            if (section == 2) {
                try trailer.writer.print("{s}\n", .{line});
                continue;
            }
            if (starts(line, "%{")) {
                try g.beginOutput(w, nine);
                embedded = true;
                continue;
            }
            if (starts(line, "%}")) {
                embedded = false;
                continue;
            }
            if (embedded) {
                try w.print("{s}\n", .{line});
                continue;
            }
            if (starts(line, "%%")) {
                try g.beginOutput(w, nine);
                section += 1;
                continue;
            }
            if (line.len == 0) continue;
            if (has(" \t", line[0])) {
                try g.beginOutput(w, nine);
                const target = if (section == 0) w else &local.writer;
                try target.print("{s}\n", .{line});
                continue;
            }
            if (section == 0) {
                if (starts(line, "%s") or starts(line, "%S")) {
                    try g.beginOutput(w, nine);
                    var states = std.mem.tokenizeAny(u8, line, " \t,");
                    _ = states.next();
                    while (states.next()) |key| {
                        state_bytes += key.len + 1;
                        if (state_bytes >= 100) return error.StartConditionsTooLong;
                        // Each condition reserves two scanner states (normal
                        // and beginning-of-line), but only one mask bit.
                        _ = try g.states.getOrPutValue(g.a, key, @intCast(state_count));
                        try w.print("#define {s} {d}\n", .{ key, state_count * 2 });
                        state_count += 1;
                    }
                } else if (starts(line, "%e") or starts(line, "%E")) {
                    if (std.mem.findAny(u8, line, "0123456789")) |i| {
                        g.tree_limit = @intCast(@max(0, @import("strtol.zig").atoi(line[i..])));
                    }
                } else if (line[0] != '%') {
                    const n = std.mem.findAny(u8, line, " \t") orelse continue;
                    const value = std.mem.trimStart(u8, line[n..], " \t");
                    if (std.ascii.isDigit(line[0])) try g.diagnostic("{d}: (Warning) Substitution strings may not begin with digits", .{g.line + 1});
                    if (value.len == 0) try g.diagnostic("{d}: (Warning) No translation given - null string assumed", .{g.line + 1});
                    // Every entry consumes the two terminated strings,
                    // even when lookup keeps an earlier definition.
                    definition_count += 1;
                    definition_bytes += n + value.len + 2;
                    if (definition_count >= 40) return error.TooManyDefinitions;
                    if (definition_bytes >= 1000) return error.DefinitionsTooLong;
                    _ = try g.defs.getOrPutValue(g.a, line[0..n], value);
                } else if (line.len < 2 or !has("pPnNeEoOaAkK", line[1])) {
                    try g.diagnostic("{d}: (Warning) Invalid request {s}", .{ g.line + 1, line });
                }
                continue;
            }
            const mask = try g.conditions(&line);
            var quote = false;
            var cls = false;
            var i: usize = 0;
            while (i < line.len) : (i += 1) {
                const c = line[i];
                if (c == '\\' and i + 1 < line.len) {
                    i += 1;
                    continue;
                }
                if (!cls and c == '"') quote = !quote;
                if (!quote and c == '[') cls = true;
                if (!quote and c == ']') cls = false;
                if (!cls and !quote and has(" \t", c)) break;
            }
            const opening = g.line;
            var action: Str = "";
            if (i < line.len) {
                var state = Action{};
                var part = line[i + 1 ..];
                var more = Io.Writer.Allocating.init(g.a);
                while (true) {
                    if (state.scan(part)) |end| {
                        if (state.shared) {
                            action = "|";
                        } else if (opening == g.line) {
                            action = part[0 .. end + 1];
                        } else {
                            try more.writer.writeAll(part[0 .. end + 1]);
                            action = more.written();
                        }
                        break;
                    }
                    const next = lines.next() orelse {
                        if (state.comment) return error.IncompleteComment;
                        if (state.quote != 0) return error.IncompleteQuote;
                        return error.IncompleteAction;
                    };
                    if (state.quote != 0) return error.UnterminatedQuote;
                    try more.writer.print("{s}\n", .{part});
                    g.line += 1;
                    part = std.mem.trimEnd(u8, next, "\r");
                }
            }
            // Pattern diagnostics refer to the opening line even when
            // collecting the action consumed more physical lines.
            const last = g.line;
            g.line = opening;
            try g.rule(line[0..i], action, mask);
            g.line = last;
        }
        if (embedded) return error.PrematureEof;
        if (section == 0) return error.NoRules;
        // The reference scanner consumes input silently for an empty
        // rules section. A negated empty class includes newlines in lex.
        if (g.rules.items.len == 0) try g.rule("[^]", ";", std.math.maxInt(u64));
        try g.tables(w);
        if (std.mem.find(u8, input, "yywrap") == null) try w.writeAll("#define yywrap() 1\n");
        try w.writeAll(scanner_start);
        try w.writeAll(local.written());
        try w.writeAll(scanner_loop);
        for (g.rules.items, 1..) |r, id| {
            if (r.action.len == 0) {
                try w.print("case {d}: fprintf(yyout,\"bad switch yylook {d}\"); break;\n", .{ id, id });
                continue;
            }
            try w.print("case {d}:\n", .{id});
            if (eq(r.action, "|")) continue;
            try w.print("{s}\nbreak;\n", .{r.action});
        }
        try w.writeAll(scanner_end);
        try w.writeAll(trailer.written());
    }
};
const preamble =
    \\#include <stdio.h>
    \\#include <string.h>
    \\#ifndef YYLMAX
    \\#define YYLMAX 200
    \\#endif
    \\#define INITIAL 0
    \\static int yysvec[129], *yybgin=yysvec+1, *yyestate=yysvec+1;
    \\#define BEGIN yybgin = yysvec + 1 +
    \\#define YYSTATE (yyestate-yysvec-1)
    \\#define ECHO fprintf(yyout,"%s",yytext)
    \\#define yymore() (yymorfg=1)
    \\#define REJECT goto yy_reject
    \\#define YYNEWLINE 10
    \\#define NLSTATE (yyprevious=YYNEWLINE)
    \\#define output(c) putc(c,yyout)
    \\typedef unsigned char Uchar;
    \\FILE *yyin, *yyout;
    \\char yytext[YYLMAX+1];
    \\int yyleng, yylineno=1, yyprevious='\n';
    \\int yymorfg, yytchar;
    \\Uchar yysbuf[YYLMAX], *yysptr=yysbuf;
    \\int yywrap(void);
    \\static int yy_input(void) {
    \\    yytchar=yysptr>yysbuf ? *--yysptr : fgetc(yyin);
    \\    if(yytchar=='\n') yylineno++;
    \\    return yytchar==EOF ? 0 : yytchar;
    \\}
    \\static void yy_unput(int ch) {
    \\    if(yysptr>=yysbuf+YYLMAX) return;
    \\    yytchar=ch;
    \\    if(ch=='\n') yylineno--;
    \\    *yysptr++=(Uchar)ch;
    \\}
    \\#define input() yy_input()
    \\#define unput(c) yy_unput(c)
    \\
;
const scanner_start =
    \\/* After the user declarations, which can replace input and unput. */
    \\int yyinput(void) { if(!yyin) yyin=stdin; return input(); }
    \\void yyoutput(int c) { if(!yyout) yyout=stdout; output(c); }
    \\void yyunput(int c) { unput(c); }
    \\static void yyless(int n) {
    \\    if(n<0 || n>yyleng) return;
    \\    while(yyleng>n) unput((unsigned char)yytext[--yyleng]);
    \\    yytext[n]=0;
    \\    if(n) yyprevious=(unsigned char)yytext[n-1];
    \\}
    \\
    \\/* yy_tag[pc] is 0 for inactive, 1 before trailing context, and
    \\ * 2+head length after the context marker. Prefer the longest head
    \\ * when alternative paths meet at the same instruction. */
    \\static int yy_tag[YY_NODES];
    \\static int yy_closure(int *set, int *tags, int count) {
    \\    int i,n=0,again;
    \\    memset(yy_tag,0,sizeof yy_tag);
    \\    for(i=0;i<count;i++) {
    \\        int pc=set[i];
    \\        if(!yy_tag[pc]) set[n++]=pc;
    \\        if(tags[i]>yy_tag[pc]) yy_tag[pc]=tags[i];
    \\    }
    \\    do {
    \\        again=0;
    \\        for(i=0;i<n;i++) {
    \\            const struct yynode *p=&yynodes[set[i]];
    \\            int target,tag,j;
    \\            if(p->next<0 || p->branch==-1) continue;
    \\            tag=p->branch==-2 ? yyleng+2 : yy_tag[set[i]];
    \\            for(j=0;j<(p->branch==-2 ? 1 : 2);j++) {
    \\                target=j ? p->branch : p->next;
    \\                if(yy_tag[target]>=tag) continue;
    \\                if(!yy_tag[target]) set[n++]=target;
    \\                else again=1;
    \\                yy_tag[target]=tag;
    \\            }
    \\        }
    \\    } while(again);
    \\    return n;
    \\}
    \\int yylex(void) {
    \\    static int yy_a[YY_NODES],yy_b[YY_NODES];
    \\    int yy_i,yy_ch,yy_n,yy_m,yy_best,yy_end,yy_base;
    \\    int yy_limit,yy_skipped,yy_full,yy_prev,yy_mode,yy_canread;
    \\    if(!yyin) yyin=stdin;
    \\    if(!yyout) yyout=stdout;
    \\
;
const scanner_loop =
    \\    for(;;) {
    \\        yy_base=yymorfg ? yyleng : 0;
    \\        yy_limit=YYLMAX+1; yy_skipped=0;
    \\        yyestate=yybgin; yy_prev=yyprevious; yy_mode=(int)YYSTATE/2;
    \\yy_retry:
    \\        yyleng=yy_base; yymorfg=0; yy_n=0;
    \\        for(yy_i=0;yy_i<YY_RULES;yy_i++) {
    \\            const struct yyentry *r=&yyentries[yy_i];
    \\            if((r->mask & (1ULL << (yy_mode&63))) && (!r->bol || yy_prev=='\n')) {
    \\                yy_b[yy_n]=1; yy_a[yy_n++]=r->pc;
    \\            }
    \\        }
    \\        yy_best=0; yy_end=yy_base+1; yy_full=yy_base;
    \\        for(;;) {
    \\            yy_canread=0;
    \\            yy_n=yy_closure(yy_a,yy_b,yy_n);
    \\            for(yy_i=0;yy_i<yy_n;yy_i++) {
    \\                int pc=yy_a[yy_i],id=-yynodes[pc].next;
    \\                int end=yy_tag[pc]==1 ? yyleng : yy_tag[pc]-2;
    \\                if(id<=0 && yynodes[pc].branch==-1) yy_canread=1;
    \\                if(id<=0 || end<=yy_base) continue;
    \\                if(yyleng==yy_limit && id<=yy_skipped) continue;
    \\                if(yyleng>yy_full || id<yy_best) {
    \\                    yy_best=id; yy_end=end; yy_full=yyleng;
    \\                }
    \\            }
    \\            if((!yy_canread && yyleng>yy_base) || yyleng==yy_limit) break;
    \\            if(yyleng==YYLMAX) { fputs("lex: token too long\n",stderr); return 0; }
    \\            yy_ch=input();
    \\            /* Preserve the zero sentinel for input() after a match. */
    \\            if(yy_ch<=0) {
    \\                if(yyleng>yy_base) yytext[yyleng++]=0;
    \\                break;
    \\            }
    \\            yy_ch=(unsigned char)yy_ch;
    \\            yytext[yyleng++]=(char)yy_ch;
    \\            yy_m=0;
    \\            for(yy_i=0;yy_i<yy_n;yy_i++) {
    \\                int pc=yy_a[yy_i];
    \\                const struct yynode *p=&yynodes[pc];
    \\                if(p->bits[yy_ch/8] & (1u << (yy_ch%8))) {
    \\                    yy_b[yy_m]=yy_tag[pc]; yy_a[yy_m++]=p->next;
    \\                }
    \\            }
    \\            yy_n=yy_m;
    \\        }
    \\        if(yyleng==yy_base) { yysptr=yysbuf; if(yywrap()) return 0; continue; }
    \\        yyless(yy_end);
    \\        switch(yy_best) {
    \\
;
const scanner_end =
    \\        default: output((Uchar)yytext[yy_base]); break;
    \\        }
    \\        continue;
    \\yy_reject:
    \\        /* Re-scan only after REJECT, skipping accepted rules of the
    \\         * same full length before considering shorter matches. */
    \\        yy_limit=yy_full; yy_skipped=yy_best;
    \\        yyless(yy_base); yyprevious=yy_prev;
    \\        goto yy_retry;
    \\    }
    \\}
    \\
;
pub fn run(io: Io, alloc: Allocator, args: []const [:0]const u8, out: *Io.Writer) !u8 {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var g = Generator{ .a = a, .warnings = out };
    var verbose = false;
    var terminal = false;
    var nine = false;
    var input = Io.Writer.Allocating.init(a);
    var files = false;
    var options = true;
    for (args) |arg| {
        if (options and eq(arg, "--")) {
            options = false;
            continue;
        }
        if (options and arg.len > 1 and arg[0] == '-') {
            for (arg[1..]) |flag| switch (std.ascii.toLower(flag)) {
                't' => {
                    terminal = true;
                    g.warnings = null;
                },
                'v' => verbose = true,
                'n' => verbose = false,
                '9' => nine = true,
                else => try g.diagnostic("0: (Warning) Unknown option {c}", .{flag}),
            };
        } else {
            options = false;
            const bytes = Io.Dir.cwd().readFileAlloc(io, arg, a, .unlimited) catch {
                try g.diagnostic("0: (Error) Can't read input file {s}", .{arg});
                return 1;
            };
            if (!files and bytes.len == 0) return 0;
            files = true;
            try input.writer.writeAll(bytes);
        }
    }
    if (!files) {
        var buf: [8192]u8 = undefined;
        var r = Io.File.stdin().readerStreaming(io, &buf);
        _ = try r.interface.streamRemaining(&input.writer);
    }
    if (input.written().len == 0) return 0;
    var source = Io.Writer.Allocating.init(a);
    var status: u8 = 0;
    g.generate(input.written(), &source.writer, nine) catch |err| {
        switch (err) {
            error.ParseTreeTooBig => try g.diagnostic("{d}: (Error) Parse tree too big {s}", .{ g.line, if (g.tree_limit == 1000) "\nTry using %e num" else "" }),
            error.IncompleteAction => try g.diagnostic("(Error) Action does not terminate", .{}),
            error.IncompleteComment => try g.diagnostic("(Error) EOF inside comment", .{}),
            error.IncompleteQuote => try g.diagnostic("(Error) EOF in string or character constant", .{}),
            error.UnterminatedQuote => try g.diagnostic("{d}: (Error) Non-terminated string or character constant", .{g.line}),
            error.TooManyConditionsUsed => try g.diagnostic("{d}: (Error) Too many start conditions used", .{g.line}),
            error.StartConditionsTooLong => try g.diagnostic("{d}: (Error) Start conditions too long", .{g.line + 1}),
            error.TooManyDefinitions => try g.diagnostic("{d}: (Error) Too many definitions", .{g.line + 1}),
            error.DefinitionsTooLong => try g.diagnostic("{d}: (Error) Definitions too long", .{g.line + 1}),
            error.PrematureEof => try g.diagnostic("(Error) Premature eof", .{}),
            else => return err,
        }
        status = 1;
    };
    if (!g.output_started) return status;
    if (terminal) try out.writeAll(source.written()) else Io.Dir.cwd().writeFile(io, .{ .sub_path = "lex.yy.c", .data = source.written() }) catch {
        try g.diagnostic("{d}: (Error) Can't open lex.yy.c", .{g.line});
        return 1;
    };
    if (verbose) std.debug.print("{d} rules, {d} start conditions, {d} NFA states\n", .{ g.rules.items.len, g.states.count(), g.nodes });
    return status;
}
test "definitions, start conditions, repetitions and multiline actions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var g = Generator{ .a = a };
    var w = Io.Writer.Allocating.init(a);
    try g.generate("%s BODY\nD [0-9]\n%%\n^abc BEGIN BODY;\n<BODY>{D}{2,4} {\nreturn 123;\n}\n[ ]+$ ;\n%%\n", &w.writer, false);
    try std.testing.expectEqual(@as(usize, 3), g.rules.items.len);
    try std.testing.expectEqual(@as(u64, 2), g.rules.items[1].states);
    try std.testing.expect(g.rules.items[2].trailing);
    try std.testing.expect(std.mem.find(u8, w.written(), "return 123;") != null);
}

test "nested trailing context emits a single marker and preserves literal slashes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diagnostics = Io.Writer.Allocating.init(a);
    var g = Generator{ .a = a, .warnings = &diagnostics.writer };
    var source = Io.Writer.Allocating.init(a);
    try g.generate(
        \\D a/b
        \\%%
        \\a/(b/c) ;
        \\{D}c ;
        \\a(b/c|d)e ;
        \\"a/b" ;
        \\a\/b ;
        \\[/] ;
        \\%%
    , &source.writer, false);
    try std.testing.expectEqualStrings("4: (Warning) Extra slash removed\n", diagnostics.written());
    try std.testing.expectEqual(3, std.mem.count(u8, source.written(), ",-2,{0}}"));
    for (g.rules.items, 0..) |r, i| try std.testing.expectEqual(i < 3, r.trailing);
}

test "lex repeats the current concatenation and retains the finite range minimum" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var g = Generator{ .a = a };
    const Case = struct { pattern: Str, input: Str, length: ?usize };
    for ([_]Case{
        .{ .pattern = "ab{2}", .input = "abb", .length = null },
        .{ .pattern = "ab{2}", .input = "abab", .length = 4 },
        .{ .pattern = "a(b{2})", .input = "abb", .length = 3 },
        .{ .pattern = "a{0}b", .input = "b", .length = 1 },
        .{ .pattern = "a{0,2}b", .input = "b", .length = null },
        .{ .pattern = "a{0,}b", .input = "b", .length = 1 },
        .{ .pattern = "a{3,1}", .input = "aaaa", .length = 3 },
        .{ .pattern = "a{2}+", .input = "aaaaa", .length = 4 },
        .{ .pattern = "\"ab\"+", .input = "abab", .length = 4 },
    }) |case| {
        try g.rule(case.pattern, "", std.math.maxInt(u64));
        const found = try g.rules.getLast().re.find(case.input, 0);
        try std.testing.expectEqual(case.length, if (found) |m| m.groups[0].?.end else null);
    }
}

test "lex charges alternatives, prior rules and discarded operands against %e" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var g = Generator{ .a = a };
    try g.rule("a{2,31}", ";", std.math.maxInt(u64));
    try std.testing.expectEqual(991, g.tree_used);
    try g.rule("b{4}", ";", std.math.maxInt(u64));
    try std.testing.expectEqual(1001, g.tree_used);
    try std.testing.expectError(error.ParseTreeTooBig, g.rule("c", ";", std.math.maxInt(u64)));

    var small = Generator{ .a = a, .tree_limit = 10 };
    try small.rule("(abc{0}){3}", ";", std.math.maxInt(u64));
    try std.testing.expectEqual(3, small.tree_discarded);
    try std.testing.expectEqual(7, small.tree_used);
}
