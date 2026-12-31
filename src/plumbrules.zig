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
const Rule = struct { tests: std.ArrayList(Test) = .empty, port: Str = "" };
const Context = struct {
    msg: Message,
    file: Str = "",
    dir: Str = "",
    groups: [10]Str = @splat(""),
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
                    const dynamic = if (ctx) |context| context.get(key) else null;
                    try out.writer.writeAll(dynamic orelse r.vars.get(key) orelse "");
                    continue;
                }
            }
            try out.writer.writeByte(c);
        }
        return out.written();
    }
    fn port(r: *Rules, name: Str) !void {
        if (name.len == 0 or std.mem.findAny(u8, name, "/ \t") != null) return error.BadPort;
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
                if (rule.tests.items.len != 0 and rule.port.len != 0) try r.sets.append(r.a, rule);
                rule = .{};
                continue;
            }
            if (line[0] == '#') continue;
            if (std.mem.cutScalar(u8, line, '=')) |parts| {
                const key = trim(parts[0]);
                if (key.len != 0 and std.mem.findAny(u8, key, " \t") == null) {
                    try r.vars.put(r.a, key, try r.expand(r.a, trim(parts[1]), null));
                    continue;
                }
            }
            var it = std.mem.tokenizeAny(u8, line, " \t");
            const field = it.next().?;
            const op = it.next() orelse return error.BadRule;
            if (eq(field, "include")) {
                const path = if (std.fs.path.isAbsolute(op)) op else try std.fs.path.join(r.a, &.{ r.dir, op });
                try r.parse(try Io.Dir.cwd().readFileAlloc(r.io, path, r.a, .limited(8 * 1024 * 1024)), depth + 1);
                continue;
            }
            const arg = trim(it.rest());
            if (eq(field, "plumb")) {
                if (eq(op, "to")) {
                    rule.port = try r.expand(r.a, arg, null);
                    try r.port(rule.port);
                }
                continue;
            }
            try rule.tests.append(r.a, .{ .op = op, .field = field, .value = arg });
        }
        if (rule.tests.items.len != 0 and rule.port.len != 0) try r.sets.append(r.a, rule);
    }
    fn apply(r: *const Rules, a: Alloc, c: *Context, t: Test) !bool {
        const arg = try r.expand(a, t.value, c);
        const value = c.get(t.field) orelse "";
        if (eq(t.op, "is")) return eq(value, arg);
        if (eq(t.op, "matches")) {
            var regex = try @import("regexp.zig").compile(a, arg, .{});
            defer regex.deinit();
            const match = try regex.find(value, 0) orelse return false;
            const full = match.groups[0] orelse return false;
            if (full.start != 0 or full.end != value.len) return false;
            for (&c.groups, 0..) |*part, i| part.* = if (match.groups[i]) |g| value[g.start..g.end] else "";
            return true;
        }
        if (eq(t.op, "isfile") or eq(t.op, "isdir")) {
            const file = try std.fs.path.resolve(a, &.{ c.msg.wdir, if (arg.len != 0) arg else value });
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
            if (eq(t.field, "data")) c.msg.data = arg else if (eq(t.field, "wdir")) c.msg.wdir = arg else if (eq(t.field, "type")) c.msg.kind = arg else if (eq(t.field, "src")) c.msg.src = arg else if (eq(t.field, "dst")) c.msg.dst = arg else return false;
            return true;
        }
        if (eq(t.field, "attr")) {
            if (eq(t.op, "add")) try c.msg.addAttrs(a, arg) else if (eq(t.op, "delete")) {
                for (c.msg.attrs.items, 0..) |attr, i| {
                    if (eq(attr.name, arg)) {
                        _ = c.msg.attrs.orderedRemove(i);
                        break;
                    }
                }
            } else return false;
            return true;
        }
        return false;
    }
    pub fn route(r: *const Rules, a: Alloc, msg: Message) !Message {
        for (r.sets.items) |rule| {
            if (msg.dst.len != 0 and !eq(msg.dst, rule.port)) continue;
            var c = Context{ .msg = msg };
            c.msg.attrs = try msg.attrs.clone(a);
            for (rule.tests.items) |t| {
                if (!try r.apply(a, &c, t)) break;
            } else {
                if (c.msg.dst.len == 0) c.msg.dst = rule.port;
                return c.msg;
            }
        }
        if (msg.dst.len != 0) for (r.ports.items) |name| {
            if (eq(name, msg.dst)) return msg;
        };
        return error.NoMatch;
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
