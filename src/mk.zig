// Plan 9 mkfile syntax and dependency evaluation. See LICENSE.mk.
const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const Env = std.process.Environ.Map;
const Words = std.ArrayList(Str);
const Alloc = std.mem.Allocator;
const Dir = Io.Dir;
const eq = struct {
    fn same(a: Str, b: Str) bool {
        return std.mem.eql(u8, a, b);
    }
}.same;
fn trim(s: Str) Str {
    return std.mem.trim(u8, s, " \t\r");
}
fn find(s: Str, c: u8) ?usize {
    return std.mem.findScalar(u8, s, c);
}
fn stem(pattern: Str, name: Str) ?Str {
    const i = std.mem.findAny(u8, pattern, "%&") orelse return if (eq(pattern, name)) "" else null;
    const suffix = pattern[i + 1 ..];
    if (name.len < i + suffix.len or !std.mem.startsWith(u8, name, pattern[0..i]) or !std.mem.endsWith(u8, name, suffix)) return null;
    const part = name[i .. name.len - suffix.len];
    if (pattern[i] == '&' and std.mem.findAny(u8, part, "./") != null) return null;
    return part;
}
fn subst(a: Alloc, s: Str, part: Str) !Str {
    var w: std.ArrayList(u8) = .empty;
    for (s) |c| if (c == '%' or c == '&') {
        try w.appendSlice(a, part);
    } else try w.append(a, c);
    return w.items;
}
fn split(a: Alloc, s: Str) ![]const Str {
    var words: Words = .empty;
    var it = std.mem.tokenizeAny(u8, s, " \t\r\n");
    while (it.next()) |word| try words.append(a, word);
    return words.items;
}
const Rule = struct {
    targets: []const Str,
    deps: []const Str,
    attrs: Str,
    recipe: Words = .empty,
    fn has(r: Rule, c: u8) bool {
        return find(r.attrs, c) != null;
    }
};
const Mk = struct {
    a: Alloc,
    io: Io,
    out: *Io.Writer,
    env: Env,
    fixed: std.StringHashMapUnmanaged(void) = .empty,
    rules: std.ArrayList(Rule) = .empty,
    default: []const Str = &.{},
    dry: bool = false,
    force: bool = false,
    fn value(m: *Mk, expr: Str) !Str {
        const pair = std.mem.cutScalar(u8, expr, ':') orelse return m.env.get(expr) orelse "";
        const pat = std.mem.cutScalar(u8, pair[1], '=') orelse return error.BadSubstitution;
        var result: Words = .empty;
        for (try split(m.a, m.env.get(pair[0]) orelse "")) |w| {
            try result.append(m.a, if (stem(pat[0], w)) |part| try subst(m.a, pat[1], part) else w);
        }
        return std.mem.join(m.a, " ", result.items);
    }
    fn expand(m: *Mk, s: Str, display: bool) !Str {
        var out = Io.Writer.Allocating.init(m.a);
        const w = &out.writer;
        var i: usize = 0;
        while (i < s.len) {
            const c = s[i];
            i += 1;
            if (c == '\\' and i < s.len) {
                if (display) try w.writeByte(c);
                try w.writeByte(s[i]);
                i += 1;
                continue;
            }
            if (c == '\'' or c == '"') {
                if (display) try w.writeByte(c);
                while (i < s.len and s[i] != c) : (i += 1) try w.writeByte(s[i]);
                if (i < s.len) i += 1;
                if (display) try w.writeByte(c);
                continue;
            }
            if (c != '$' or i == s.len) {
                try w.writeByte(c);
                continue;
            }
            if (s[i] == '{') {
                const end = i + (find(s[i..], '}') orelse return error.BadSubstitution);
                if (display) try w.writeAll(s[i - 1 .. end + 1]) else try w.writeAll(try m.value(s[i + 1 .. end]));
                i = end + 1;
                continue;
            }
            const start = i;
            while (i < s.len and (std.ascii.isAlphanumeric(s[i]) or s[i] == '_')) i += 1;
            if (i == start or (display and m.env.get(s[start..i]) == null)) try w.writeAll(s[start - 1 .. i]) else try w.writeAll(try m.value(s[start..i]));
        }
        return out.written();
    }
    fn parse(m: *Mk, data: Str, depth: usize) anyerror!void {
        if (depth > 64) return error.IncludeDepth;
        var lines = std.mem.splitScalar(u8, data, '\n');
        var current: ?usize = null;
        while (lines.next()) |raw| {
            if (raw.len == 0) continue;
            if (raw[0] == ' ' or raw[0] == '\t') {
                if (current) |idx| try m.rules.items[idx].recipe.append(m.a, raw[1..]);
                continue;
            }
            var line: Str = raw;
            while (std.mem.endsWith(u8, line, "\\")) {
                const next = lines.next() orelse break;
                line = try std.mem.concat(m.a, u8, &.{ line[0 .. line.len - 1], " ", trim(next) });
            }
            var quote: u8 = 0;
            for (line, 0..) |c, i| {
                if (quote != 0) {
                    if (c == quote) quote = 0;
                } else if (c == '\'' or c == '"') {
                    quote = c;
                } else if (c == '#') {
                    line = line[0..i];
                    break;
                }
            }
            line = trim(line);
            if (line.len == 0) continue;
            current = null;
            if (line[0] == '<') {
                const path = try m.expand(trim(line[1..]), false);
                try m.parse(try Dir.cwd().readFileAlloc(m.io, path, m.a, .unlimited), depth + 1);
                continue;
            }
            const sep = std.mem.findAny(u8, line, ":=") orelse return error.BadRule;
            const head = trim(line[0..sep]);
            var rest = line[sep + 1 ..];
            if (line[sep] == '=') {
                if (!m.fixed.contains(head)) try m.env.put(head, try m.expand(trim(rest), false));
                continue;
            }
            var attrs: Str = "";
            if (rest.len > 0 and !std.ascii.isWhitespace(rest[0])) {
                if (find(rest, ':')) |pos| {
                    attrs = rest[0..pos];
                    rest = rest[pos + 1 ..];
                }
            }
            const targets = try split(m.a, try m.expand(head, false));
            if (targets.len == 0) continue;
            if (m.default.len == 0 and std.mem.findAny(u8, targets[0], "%&") == null) m.default = targets;
            current = m.rules.items.len;
            try m.rules.append(m.a, .{ .targets = targets, .attrs = attrs, .deps = try split(m.a, try m.expand(rest, false)) });
        }
    }
};
test "mk variable pattern substitution and rules" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var output = Io.Writer.Allocating.init(a);
    var m = Mk{ .a = a, .io = std.testing.io, .out = &output.writer, .env = Env.init(a) };
    try m.parse("O=a.o b.o\nall:V: ${O:%.o=%.c}\n\techo $O\n", 0);
    try std.testing.expectEqualStrings("b.c", m.rules.items[0].deps[1]);
    try std.testing.expectEqualStrings("echo a.o b.o", try m.expand(m.rules.items[0].recipe.items[0], true));
    try std.testing.expect(stem("&.c", "abc.def.c") == null);
}
