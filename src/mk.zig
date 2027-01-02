// Plan 9 mkfile syntax and dependency evaluation. See LICENSE.mk.
const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const Env = std.process.Environ.Map;
const Words = std.ArrayList(Str);
const Alloc = std.mem.Allocator;
const Dir = Io.Dir;
fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}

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
const regexp = @import("regexp.zig");
const Match = struct {
    stem: Str = "",
    groups: [10]regexp.Resub = @splat(null),

    fn prerequisite(match: Match, a: Alloc, name: Str, dep: Str) !Str {
        if (match.groups[0] == null) return subst(a, dep, match.stem);
        var buf: [1000]u8 = undefined; // NAMEBLOCK in mk.h
        return a.dupe(u8, regexp.regsub(name, dep, &buf, &match.groups));
    }

    fn setStems(match: Match, env: *Env, name: Str) !void {
        try env.put("stem", match.stem);
        inline for (0..10) |i| {
            const value = if (match.groups[i]) |span|
                // rcopy keeps the rest of the target for stem0 only.
                name[span.start..if (i == 0) name.len else span.end]
            else
                "";
            try env.put(std.fmt.comptimePrint("stem{d}", .{i}), value);
        }
    }
};

const Rule = struct {
    targets: []const Str,
    deps: []const Str,
    attrs: Str,
    recipe: Words = .empty,
    patterns: ?[]regexp.Reprog = null,
    active: bool = false,

    fn matchTarget(r: *const Rule, name: Str, meta: bool) !?Match {
        if (r.patterns) |patterns| {
            if (!meta) return null;
            var result = Match{};
            for (patterns) |*pattern| {
                if (try regexp.regexec(pattern, name, &result.groups)) return result;
            }
        } else for (r.targets) |target| {
            if ((std.mem.findAny(u8, target, "%&") != null) != meta) continue;
            if (stem(target, name)) |part| return .{ .stem = part };
        }
        return null;
    }

    fn has(r: Rule, c: u8) bool {
        return find(r.attrs, c) != null;
    }
};
const Location = struct { file: Str, line: usize };
const State = struct { time: i64, rebuilt: bool = false };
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
    done: std.StringHashMapUnmanaged(State) = .empty,
    visiting: std.StringHashMapUnmanaged(void) = .empty,
    executions: usize = 0,
    // Skip a meta-rule when none of its prerequisites can be made.
    // Probe without running recipes. As in applyrules, a meta-rule may
    // only appear once along a path through the dependency graph.
    fn possible(m: *Mk, name: Str, depth: usize) anyerror!bool {
        if (m.done.contains(name) or m.visiting.contains(name)) return true;
        if (Dir.cwd().statFile(m.io, name, .{})) |_| return true else |_| {}
        if (depth > 256) return error.DependencyCycle;
        for (m.rules.items) |*rule| {
            if (try rule.matchTarget(name, false) != null) return true;
            if (rule.active) continue;
            const match = try rule.matchTarget(name, true) orelse continue;
            if (try m.viable(rule, name, match, depth)) return true;
        }
        return false;
    }

    fn viable(m: *Mk, rule: *Rule, name: Str, match: Match, depth: usize) !bool {
        if (rule.deps.len == 0) return rule.recipe.items.len != 0;
        rule.active = true;
        defer rule.active = false;
        for (rule.deps) |dep| {
            if (try m.possible(try match.prerequisite(m.a, name, dep), depth + 1)) return true;
        }
        return false;
    }

    fn make(m: *Mk, name: Str) anyerror!State {
        if (m.done.get(name)) |state| return state;
        if (m.visiting.contains(name) or m.visiting.count() > 256) return error.DependencyCycle;
        try m.visiting.put(m.a, name, {});
        defer _ = m.visiting.remove(name);
        var state = State{ .time = if (Dir.cwd().statFile(m.io, name, .{})) |st| st.mtime.toSeconds() else |_| -1 };
        var chosen: ?*Rule = null;
        var selected = Match{};
        var deps: Words = .empty;
        var newer: Words = .empty;
        var virtual = false;
        var found = false;
        for ([_]bool{ false, true }) |meta| {
            if (meta and chosen != null) break;
            for (m.rules.items) |*rule| {
                if (meta and rule.active) continue;
                const match = try rule.matchTarget(name, meta) orelse continue;
                if (meta and !try m.viable(rule, name, match, 0)) continue;
                found = true;
                virtual = virtual or rule.has('V');
                if (rule.recipe.items.len != 0) {
                    chosen = rule;
                    selected = match;
                }
                for (rule.deps) |dep| {
                    const file = if (meta) try match.prerequisite(m.a, name, dep) else dep;
                    for (deps.items) |prev| {
                        if (eq(prev, file)) break;
                    } else try deps.append(m.a, file);
                }
                if (meta and chosen != null) break;
            }
        }
        if (chosen) |rule| rule.active = true;
        defer if (chosen) |rule| {
            rule.active = false;
        };
        if (!found and state.time < 0) {
            std.debug.print("mk: don't know how to make '{s}' in {s}\n", .{ name, try std.process.currentPathAlloc(m.io, m.a) });
            return error.MissingTarget;
        }
        for (deps.items) |dep| {
            const child = try m.make(dep);
            if (child.rebuilt or child.time > state.time or virtual or m.force) try newer.append(m.a, dep);
        }
        if (found and (virtual or m.force or state.time < 0 or newer.items.len != 0)) {
            state.rebuilt = true;
            if (chosen) |rule| {
                try m.env.put("target", name);
                try selected.setStems(&m.env, name);
                try m.env.put("prereq", try std.mem.join(m.a, " ", deps.items));
                try m.env.put("newprereq", try std.mem.join(m.a, " ", newer.items));
                try m.env.put("alltarget", if (rule.patterns != null) name else try subst(m.a, try std.mem.join(m.a, " ", rule.targets), selected.stem));
                try m.env.put("nproc", "0");
                try m.env.put("newmember", "");
                const script = try std.mem.join(m.a, "\n", rule.recipe.items);
                if (m.dry or !rule.has('Q')) {
                    try m.out.print("{s}\n", .{try m.expand(script, null)});
                    try m.out.flush();
                }
                m.executions += 1;
                if (!m.dry) {
                    const status = if (@import("builtin").os.tag == .windows) try @import("rc.zig").run(m.io, m.a, &m.env, &.{ "-c", try m.a.dupeSentinel(u8, script, 0) }, m.out) else blk: {
                        var proc = try std.process.spawn(m.io, .{ .argv = &.{ "sh", if (rule.has('E')) "-c" else "-ec", script }, .environ_map = &m.env });
                        defer proc.kill(m.io);
                        break :blk switch (try proc.wait(m.io)) {
                            .exited => |code| code,
                            else => @as(u8, 1),
                        };
                    };
                    if (status != 0) return error.RecipeFailed;
                }
            }
        }
        try m.done.put(m.a, name, state);
        return state;
    }

    fn value(m: *Mk, expr: Str) !Str {
        const pair = std.mem.cutScalar(u8, expr, ':') orelse return m.env.get(expr) orelse "";
        const pat = std.mem.cutScalar(u8, pair[1], '=') orelse return error.BadSubstitution;
        var result: Words = .empty;
        for (try split(m.a, m.env.get(pair[0]) orelse "")) |w| {
            try result.append(m.a, if (stem(pat[0], w)) |part| try subst(m.a, pat[1], part) else w);
        }
        return std.mem.join(m.a, " ", result.items);
    }
    fn expand(m: *Mk, s: Str, location: ?Location) !Str {
        const display = location == null;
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
            if (c != '$') {
                try w.writeByte(c);
                continue;
            }
            if (i < s.len and s[i] == '{') {
                const end = i + (find(s[i..], '}') orelse return error.BadSubstitution);
                if (display) try w.writeAll(s[i - 1 .. end + 1]) else try w.writeAll(try m.value(s[i + 1 .. end]));
                i = end + 1;
                continue;
            }
            const start = i;
            while (i < s.len and (std.ascii.isAlphanumeric(s[i]) or s[i] == '_')) i += 1;
            if (i == start) {
                if (location) |loc| {
                    std.debug.print("mk: {s}:{d}: syntax error; missing variable name <{s}>\n", .{ loc.file, loc.line, s[start..] });
                } else try w.writeByte('$');
                continue;
            }
            if (display and m.env.get(s[start..i]) == null) try w.writeAll(s[start - 1 .. i]) else try w.writeAll(try m.value(s[start..i]));
        }
        return out.written();
    }
    fn parse(m: *Mk, data: Str, file: Str, depth: usize) anyerror!void {
        if (depth > 64) return error.IncludeDepth;
        var lines = std.mem.splitScalar(u8, data, '\n');
        var current: ?usize = null;
        var line_no: usize = 1;
        while (lines.next()) |raw| {
            if (lines.index != null) line_no += 1;
            if (raw.len == 0) continue;
            if (raw[0] == ' ' or raw[0] == '\t') {
                if (current) |idx| try m.rules.items[idx].recipe.append(m.a, raw[1..]);
                continue;
            }
            var line: Str = raw;
            while (std.mem.endsWith(u8, line, "\\")) {
                const next = lines.next() orelse break;
                if (lines.index != null) line_no += 1;
                line = try std.mem.concat(m.a, u8, &.{ line[0 .. line.len - 1], " ", trim(next) });
            }
            const location = Location{ .file = file, .line = line_no };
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
                const path = try m.expand(trim(line[1..]), location);
                try m.parse(try Dir.cwd().readFileAlloc(m.io, path, m.a, .unlimited), path, depth + 1);
                continue;
            }
            const sep = std.mem.findAny(u8, line, ":=") orelse return error.BadRule;
            const head = trim(line[0..sep]);
            var rest = line[sep + 1 ..];
            if (line[sep] == '=') {
                if (!m.fixed.contains(head)) try m.env.put(head, try m.expand(trim(rest), location));
                continue;
            }
            var attrs: Str = "";
            if (rest.len > 0 and !std.ascii.isWhitespace(rest[0])) {
                if (find(rest, ':')) |pos| {
                    attrs = rest[0..pos];
                    rest = rest[pos + 1 ..];
                }
            }
            const targets = try split(m.a, try m.expand(line[0..sep], location));
            if (targets.len == 0) continue;
            var patterns: ?[]regexp.Reprog = null;
            if (find(attrs, 'R') != null) {
                patterns = try m.a.alloc(regexp.Reprog, targets.len);
                for (patterns.?, targets) |*pattern, target| {
                    var message: Str = "";
                    pattern.* = regexp.compileDiagnostic(m.a, target, .{ .libregexp = true }, &message) catch |err| {
                        if (err == error.OutOfMemory) return err;
                        std.debug.print("mk: {s}:{d}: regular expression error; {s}\n", .{ file, line_no, message });
                        return error.BadRegexp;
                    };
                }
            } else if (m.default.len == 0) {
                for (targets) |target| {
                    if (std.mem.findAny(u8, target, "%&") != null) break;
                } else m.default = targets;
            }
            current = m.rules.items.len;
            try m.rules.append(m.a, .{ .targets = targets, .attrs = attrs, .patterns = patterns, .deps = try split(m.a, try m.expand(rest, location)) });
        }
    }
};
test "mk variable pattern substitution and rules" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var output = Io.Writer.Allocating.init(a);
    var m = Mk{ .a = a, .io = std.testing.io, .out = &output.writer, .env = Env.init(a) };
    try m.parse("O=a.o b.o\nall:V: ${O:%.o=%.c}\n\techo $O\n", "mkfile", 0);
    try std.testing.expectEqualStrings("b.c", m.rules.items[0].deps[1]);
    try std.testing.expectEqualStrings("echo a.o b.o", try m.expand(m.rules.items[0].recipe.items[0], null));
    try std.testing.expect(stem("&.c", "abc.def.c") == null);
}
fn usage() u8 {
    std.debug.print("Usage: mk [-f file] [-n] [-a] [-e] [-t] [-k] [-i] [-d[egp]] [targets ...]\n", .{});
    return 1;
}
pub fn run(io: Io, gpa: Alloc, env: *const Env, argv: []const [:0]const u8, out: *Io.Writer) !u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var m = Mk{ .a = a, .io = io, .env = Env.init(a), .out = out };
    try m.env.putAll(env);
    var files: Words = .empty;
    var names: Words = .empty;
    var args = argv;
    while (args.len != 0 and args[0].len >= 2 and args[0][0] == '-') {
        const flag = args[0][1];
        args = args[1..];
        switch (flag) {
            'n' => m.dry = true,
            'a' => m.force = true,
            's' => {},
            'f' => {
                if (args.len == 0) return usage();
                try files.append(a, args[0]);
                args = args[1..];
            },
            else => return usage(),
        }
    }
    for (args) |arg| {
        if (std.mem.cutScalar(u8, arg, '=')) |pair| {
            try m.env.put(pair[0], pair[1]);
            try m.fixed.put(a, pair[0], {});
        } else try names.append(a, arg);
    }
    const implicit = files.items.len == 0;
    if (implicit) try files.append(a, "mkfile");
    for (files.items) |file| {
        const data = Dir.cwd().readFileAlloc(io, file, a, .unlimited) catch |err| {
            if (implicit and err == error.FileNotFound) continue;
            std.debug.print("open {s}: {s}\n", .{ file, @import("metadata.zig").errorText(err) });
            return 1;
        };
        m.parse(data, file, 0) catch |err| switch (err) {
            error.BadRegexp => return 1,
            else => return err,
        };
    }
    const targets = if (names.items.len != 0) names.items else m.default;
    if (targets.len == 0) {
        std.debug.print("mk: nothing to mk\n", .{});
        return 1;
    }
    for (targets) |target| {
        const before = m.executions;
        _ = m.make(target) catch |err| {
            if (err != error.MissingTarget) std.debug.print("mk: {s}: {s}\n", .{ target, @errorName(err) });
            return 1;
        };
        if (before == m.executions) try out.print("mk: '{s}' is up to date\n", .{target});
    }
    return 0;
}

test "mk regexp rules substitute captures and reset them for explicit targets" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var output = Io.Writer.Allocating.init(a);
    var m = Mk{ .a = a, .io = std.testing.io, .out = &output.writer, .env = Env.init(a), .dry = true };
    try m.parse("'^(.*)\\.out$':RV: '\\1.in'\n\techo $stem0 $stem1 $prereq\n" ++
        "all:V: λ.out\n\techo $target [$stem1]\nλ.in:V:\n", "mkfile", 0);
    try std.testing.expectEqualStrings("all", m.default[0]);
    _ = try m.make("all");
    try std.testing.expectEqualStrings("echo λ.out λ λ.in\necho all []\n", output.written());
}
