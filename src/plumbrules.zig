const std = @import("std");
const Alloc = std.mem.Allocator;
const Str = []const u8;
const Io = std.Io;
const Message = @import("plumb.zig").Message;
fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}
fn trim(v: Str) Str {
    return std.mem.trim(u8, v, " \r\t");
}
const Vars = std.StringHashMapUnmanaged(Str);
const Test = struct { field: Str, op: Str, value: Str };
const Rule = struct { actions: std.ArrayList(Test) = .empty, tests: std.ArrayList(Test) = .empty, port: Str = "" };
const Context = struct {
    msg: Message,
    click: ?@import("regexp.zig").Span = null,
    consumed: bool = false,
    file: Str = "",
    dir: Str = "",
    groups: [10]Str = @splat(""),
    fn drop(c: *Context, key: Str) bool {
        for (c.msg.attrs.items, 0..) |attr, i| if (eq(attr.name, key)) {
            _ = c.msg.attrs.orderedRemove(i);
            return true;
        };
        return false;
    }
    fn get(c: *const Context, key: Str) ?Str {
        if (eq(key, "src")) return c.msg.src;
        if (eq(key, "dst")) return c.msg.dst;
        if (eq(key, "wdir")) return c.msg.wdir;
        if (eq(key, "type")) return c.msg.kind;
        if (eq(key, "data")) return c.msg.data;
        if (eq(key, "file")) return c.file;
        if (eq(key, "dir")) return c.dir;
        if (key.len == 1 and std.ascii.isDigit(key[0])) return c.groups[key[0] - '0'];
        return null;
    }
};
pub const Rules = struct {
    a: Alloc,
    io: Io,
    dir: Str,
    vars: Vars = .empty,
    defs: std.ArrayList(Definition) = .empty,
    ports: std.ArrayList(Str) = .empty,
    sets: std.ArrayList(Rule) = .empty,
    fn expand(r: *const Rules, a: Alloc, value: Str, ctx: ?*const Context) !Str {
        var out = Io.Writer.Allocating.init(a);
        var quoted = false;
        var i: usize = 0;
        while (i < value.len) {
            const c = value[i];
            i += 1;
            if (c == '\'') {
                if (quoted and i < value.len and value[i] == '\'') i += 1 else {
                    quoted = !quoted;
                    continue;
                }
            }
            if (c == '$' and !quoted and i < value.len) {
                const begin = i;
                while (i < value.len and (std.ascii.isAlphanumeric(value[i]) or value[i] == '_')) i += 1;
                if (i != begin) {
                    const key = value[begin..i];
                    if (ctx) |context| {
                        if (eq(key, "attr")) {
                            try context.msg.packAttrs(&out.writer);
                            continue;
                        }
                        if ((eq(key, "file") and context.file.len == 0) or (eq(key, "dir") and context.dir.len == 0)) {
                            try out.writer.writeAll(try std.fs.path.resolve(a, &.{ context.msg.wdir, context.msg.data }));
                            continue;
                        }
                    }
                    const dynamic = if (ctx) |context| context.get(key) else null;
                    try out.writer.writeAll(dynamic orelse r.vars.get(key) orelse "");
                    continue;
                }
            }
            try out.writer.writeByte(c);
        }
        return out.written();
    }
    const Definition = struct { key: Str, raw: Str };
    fn define(r: *Rules, key: Str, raw: Str) !void {
        // The plumber supplies plan9 on every ruleset. Reading the live
        // rules and writing them back must not add a second declaration.
        if (eq(key, "plan9") and r.vars.contains("plan9")) return;
        try r.vars.put(r.a, key, try r.expand(r.a, raw, null));
        for (r.defs.items) |*item| if (eq(item.key, key)) {
            item.raw = raw;
            return;
        };
        try r.defs.append(r.a, .{ .key = key, .raw = raw });
    }

    pub fn describe(r: *const Rules, out: *Io.Writer, clear: bool) !void {
        for (r.defs.items) |var_| try out.print("{s}={s}\n\n", .{ var_.key, var_.raw });
        for (r.ports.items) |name| try out.print("plumb to {s}\n", .{name});
        try out.writeByte('\n');
        if (clear) return;
        for (r.sets.items) |rule| {
            for (rule.tests.items) |t| try out.print("{s}\t{s}\t{s}\n", .{ t.field, t.op, t.value });
            for (rule.actions.items) |t| try out.print("plumb\t{s}\t{s}\n", .{ t.op, t.value });
            try out.writeByte('\n');
        }
    }

    fn finish(r: *Rules, rule: *Rule) !void {
        if (rule.tests.items.len != 0) {
            if (rule.actions.items.len == 0) return error.BadRule;
            try r.sets.append(r.a, rule.*);
        } else {
            for (rule.actions.items) |t| {
                if (!eq(t.op, "to")) return error.BadRule;
                try r.port(try r.expand(r.a, t.value, null));
            }
        }
        rule.* = .{};
    }
    fn port(r: *Rules, name: Str) !void {
        if (eq(name, ".") or eq(name, "..") or eq(name, "send") or name.len == 0 or std.mem.findAny(u8, name, "/ \t") != null) return error.BadPort;
        for (r.ports.items) |known| if (eq(known, name)) return;
        try r.ports.append(r.a, name);
    }
    pub fn parse(r: *Rules, text: Str, depth: u32) anyerror!void {
        if (depth >= 32) return error.IncludeCycle;
        var lines = std.mem.splitScalar(u8, text, '\n');
        var rule = Rule{};
        while (lines.next()) |raw| {
            const line = trim(raw);
            if (line.len == 0) {
                try r.finish(&rule);
                continue;
            }
            if (line[0] == '#') continue;
            if (std.mem.cutScalar(u8, line, '=')) |parts| {
                const key = trim(parts[0]);
                if (key.len != 0 and std.mem.findAny(u8, key, " \t") == null) {
                    try r.define(key, trim(parts[1]));
                    continue;
                }
            }
            var it = std.mem.tokenizeAny(u8, line, " \t");
            const word = it.next().?;
            const field: Str = if (eq(word, "kind")) "type" else word;
            const op = it.next() orelse return error.BadRule;
            if (eq(field, "include")) {
                const path = if (std.fs.path.isAbsolute(op)) op else try std.fs.path.join(r.a, &.{ r.dir, op });
                try r.parse(try Io.Dir.cwd().readFileAlloc(r.io, path, r.a, .limited(8 * 1024 * 1024)), depth + 1);
                continue;
            }
            const arg = trim(it.rest());
            if (arg.len == 0) return error.BadRule;
            const t = Test{ .op = op, .field = field, .value = arg };
            if (eq(field, "plumb")) {
                if (eq(op, "to")) {
                    if (rule.tests.items.len > 0 and rule.port.len != 0) return error.BadRule;
                    rule.port = try r.expand(r.a, arg, null);
                } else if (eq(op, "start") or eq(op, "client")) {
                    for (rule.actions.items) |prev| if (!eq(prev.op, "to")) return error.BadRule;
                } else return error.BadRule;
                try rule.actions.append(r.a, t);
                continue;
            }
            for ([_]Str{ "arg", "attr", "data", "dst", "src", "type", "wdir" }) |known| {
                if (eq(field, known)) break;
            } else return error.BadRule;
            if (eq(op, "add") or eq(op, "delete")) {
                if (!eq(field, "attr")) return error.BadRule;
            } else if (eq(op, "matches")) {
                var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
                defer scratch.deinit();
                const a = scratch.allocator();
                var regex = try @import("regexp.zig").compile(a, try r.expand(a, arg, null), .{});
                regex.deinit();
            } else if (!eq(op, "is") and !eq(op, "isdir") and !eq(op, "isfile") and !eq(op, "set")) return error.BadRule;
            try rule.tests.append(r.a, t);
        }
        try r.finish(&rule);
        if (depth == 0) for (r.sets.items) |set| {
            if (set.port.len != 0) try r.port(set.port);
        };
    }
    fn matchData(a: Alloc, c: *Context, value: Str, pattern: Str, click: ?Str) !bool {
        var matcher = try @import("regexp.zig").EditorMatcher.init(a, pattern, .{});
        defer matcher.deinit();
        var offset: usize = 0;
        // The installed plumber advances byte offsets by whole UTF-8
        // characters until it reaches or passes the supplied click.
        var point: usize = 0;
        if (click) |raw| {
            const target = std.fmt.parseInt(usize, raw, 10) catch 0;
            while (point < value.len and point < target) point += @import("utf.zig").decode(value[point..]).?.width;
        }
        while (offset <= point) {
            const match = try matcher.find(value[offset..], 0) orelse return false;
            const full = match.groups[0] orelse return false;
            const start = offset + full.start;
            const end = offset + full.end;
            if (click != null) {
                if (start > point) return false;
                if (end < point) {
                    offset = start + @import("utf.zig").decode(value[start..]).?.width;
                    continue;
                }
                if (c.click) |old| if (old.start != start or old.end != end) return false;
                c.click = .{ .start = start, .end = end };
                c.consumed = true;
            } else if (start != 0 or end != value.len) return false;
            for (&c.groups, 0..) |*part, i| part.* = if (match.groups[i]) |g| value[offset + g.start .. offset + g.end] else "";
            return true;
        }
        return false;
    }
    fn apply(r: *const Rules, a: Alloc, c: *Context, t: Test) !bool {
        const arg = try r.expand(a, t.value, if (eq(t.op, "is") or eq(t.op, "matches")) null else c);
        const value = c.get(t.field) orelse "";
        if (eq(t.op, "is")) return eq(value, arg);
        if (eq(t.op, "matches")) return matchData(a, c, value, arg, if (eq(t.field, "data")) c.msg.lookup("click") else null);
        if (eq(t.op, "isfile") or eq(t.op, "isdir")) {
            const path = if (eq(t.field, "arg")) arg else if (eq(t.field, "data") or eq(t.field, "wdir")) value else return false;
            const file = try std.fs.path.resolve(a, &.{ c.msg.wdir, path });
            const stat = Io.Dir.cwd().statFile(r.io, file, .{}) catch return false;
            if (eq(t.op, "isdir")) {
                if (stat.kind != .directory) return false;
                c.dir = file;
            } else {
                if (stat.kind == .directory) return false;
                c.file = file;
            }
            return true;
        }
        if (eq(t.op, "set")) {
            if (eq(t.field, "data")) {
                c.msg.data = arg;
                c.click = null;
            } else if (eq(t.field, "wdir")) c.msg.wdir = arg else if (eq(t.field, "type")) c.msg.kind = arg else if (eq(t.field, "src")) c.msg.src = arg else if (eq(t.field, "dst")) c.msg.dst = arg else return false;
            return true;
        }
        if (eq(t.field, "attr")) {
            if (eq(t.op, "add")) try c.msg.addAttrs(a, arg) else if (eq(t.op, "delete")) return c.drop(arg) else return false;
            return true;
        }
        return false;
    }
    pub const Decision = struct {
        context: Context,
        command: Str = "",
        hold: bool = false,

        // Split the rule's words before expansion. In particular, spaces
        // or quotes in message data never split an argument or invoke a shell.
        pub fn arguments(d: Decision, r: *const Rules, a: Alloc) ![]const Str {
            var result: std.ArrayList(Str) = .empty;
            var rest = trim(d.command);
            while (rest.len != 0) {
                var end: usize = 0;
                var quoted = false;
                while (end < rest.len) : (end += 1) {
                    const ch = rest[end];
                    if (ch == '\'') quoted = !quoted;
                    if (!quoted and (ch == ' ' or ch == '\t')) break;
                }
                const value = try r.expand(a, rest[0..end], &d.context);
                if (std.mem.findScalar(u8, value, 0) != null) return error.InvalidArgument;
                try result.append(a, value);
                rest = trim(rest[end..]);
            }
            return result.items;
        }
    };

    pub fn decide(r: *const Rules, a: Alloc, msg: Message) !Decision {
        for (r.sets.items) |rule| {
            if (msg.dst.len != 0 and rule.port.len != 0 and !eq(msg.dst, rule.port)) continue;
            var c = Context{ .msg = msg };
            c.msg.attrs = try msg.attrs.clone(a);
            for (rule.tests.items) |t| {
                if (!try r.apply(a, &c, t)) break;
            } else {
                if (c.msg.dst.len == 0) c.msg.dst = rule.port;
                if (c.consumed) _ = c.drop("click");
                if (c.click) |span| c.msg.data = c.msg.data[span.start..span.end];
                for (rule.actions.items) |action| {
                    if (!eq(action.op, "to")) return .{ .context = c, .command = action.value, .hold = eq(action.op, "client") };
                }
                return .{ .context = c };
            }
        }
        if (msg.dst.len != 0) for (r.ports.items) |name| {
            if (eq(name, msg.dst)) return .{ .context = .{ .msg = msg } };
        };
        return error.NoMatch;
    }
    pub fn route(r: *const Rules, a: Alloc, msg: Message) !Message {
        return (try r.decide(a, msg)).context.msg;
    }
};
test "plumbing rules expand file addresses and keep failed rewrites local" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var rules = Rules{ .a = a, .io = std.testing.io, .dir = "plumb" };
    try rules.parse("include basic\n", 0);
    const url = try rules.route(a, .{ .data = "https://example.org/abc" });
    try std.testing.expectEqualStrings("web", url.dst);
    const m = try rules.route(a, .{ .data = "README.md:12", .wdir = try std.process.currentPathAlloc(std.testing.io, a) });
    try std.testing.expectEqualStrings("edit", m.dst);
    try std.testing.expectEqualStrings("12", m.lookup("addr").?);
}

test "client arguments preserve spaces and apostrophes from captures" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var rules = Rules{ .a = a, .io = std.testing.io, .dir = "" };
    try rules.parse("data matches 'path (.*)'\nplumb to edit\nplumb client editor 'one word' 'it''s' $1\n", 0);
    const choice = try rules.decide(a, .{ .data = "path two words 'quoted'" });
    try std.testing.expect(choice.hold);
    const args = try choice.arguments(&rules, a);
    try std.testing.expectEqual(4, args.len);
    for (args, [_]Str{ "editor", "one word", "it's", "two words 'quoted'" }) |got, want| try std.testing.expectEqualStrings(want, got);
}

test "successive click matches agree on a span and explicit data set wins" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var rules = Rules{ .a = a, .io = std.testing.io, .dir = "" };
    try rules.parse("data matches '[a-z]+'\ndata matches 'ight'\nplumb to wrong\n\n" ++
        "data matches '[a-z]+'\ndata matches '(right)'\ndata set new:$1\nplumb to edit\n", 0);
    var m = Message{ .data = "left,right" };
    try m.addAttrs(a, "click=8 old=keep");
    const result = try rules.route(a, m);
    try std.testing.expectEqualStrings("edit", result.dst);
    try std.testing.expectEqualStrings("new:right", result.data);
    try std.testing.expectEqualStrings("keep", result.lookup("old").?);
    try std.testing.expect(result.lookup("click") == null);
    try std.testing.expectEqualStrings("8", m.lookup("click").?);
}

test "installed plumber advances the click to a complete rune boundary" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var rules = Rules{ .a = a, .io = std.testing.io, .dir = "" };
    try rules.parse("data matches '[a-z]+'\nplumb to edit\n", 0);
    var m = Message{ .data = "ééé,right" };
    try m.addAttrs(a, "click=5");
    try std.testing.expectError(error.NoMatch, rules.route(a, m));
    m.attrs.items[0].value = "7";
    try std.testing.expectEqualStrings("right", (try rules.route(a, m)).data);
}
