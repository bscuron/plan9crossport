// upas/filterkit/list.c and readaddrs.c.
const std = @import("std");
const Io = std.Io;
const Alloc = std.mem.Allocator;
const Str = []const u8;

/// The caller's arena owns the address strings and the returned slice.
/// Double quotes protect spaces and tabs but are part of the address.
pub fn readAddresses(io: Io, a: Alloc, path: Str) ![]const Str {
    const file = Io.Dir.cwd().openFile(io, path, .{}) catch return &.{};
    defer file.close(io);
    var buf: [8191]u8 = undefined;
    const n = file.readStreaming(io, &.{&buf}) catch return &.{};
    const data = std.mem.sliceTo(buf[0..n], 0);
    var fields: [128]Str = undefined;
    var count: usize = 0;
    var quoted = false;
    var start: usize = 0;
    for (0..data.len + 1) |i| {
        const ch = if (i == data.len) 0 else data[i];
        if (ch == '"') quoted = !quoted;
        if (ch == 0 or ch == '\n' or (!quoted and (ch == ' ' or ch == '\t'))) {
            if (i != start) {
                fields[count] = try a.dupe(u8, data[start..i]);
                count += 1;
                if (count == fields.len) break;
            }
            start = i + 1;
        }
    }
    return a.dupe(Str, fields[0..count]);
}

test "filterkit address reads preserve quoting and stop at the first NUL" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try std.fs.path.join(a, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path, "from" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "from", .data = "  \"a b\"@x\tfoo\nbar\x00baz" });
    const addresses = try readAddresses(t.io, a, path);
    try t.expectEqual(3, addresses.len);
    try t.expectEqualStrings("\"a b\"@x", addresses[0]);
    try t.expectEqualStrings("bar", addresses[2]);
}

const regexp = @import("regexp.zig");
const quote = @import("quote.zig");

const Pattern = struct {
    exclude: bool,
    match: union(enum) { exact: Str, re: regexp.Reprog },
};

const Rules = struct {
    a: Alloc,
    patterns: std.ArrayList(Pattern) = .empty,
    includes: [64]Str = undefined,

    fn insert(self: *Rules, token: Str) !void {
        const exclude = std.mem.startsWith(u8, token, "!");
        const text = token[@intFromBool(exclude)..];
        if (text.len == 0) return;
        const rule: Pattern = switch (text[0]) {
            '=' => .{ .exclude = exclude, .match = .{ .exact = text[1..] } },
            '~' => blk: {
                const anchored = try std.mem.concat(self.a, u8, &.{ "^", text[1..], "$" });
                const re = regexp.regcomp(self.a, anchored) catch return;
                break :blk .{ .exclude = exclude, .match = .{ .re = re } };
            },
            else => return,
        };
        try self.patterns.append(self.a, rule);
    }

    fn read(self: *Rules, io: Io, path: Str, depth: usize) !void {
        if (depth == self.includes.len) return;
        for (self.includes[0..depth]) |parent| if (std.mem.eql(u8, parent, path)) return;
        self.includes[depth] = path;
        const input = try self.a.create(@import("bio.zig").Input);
        defer self.a.destroy(input);
        input.open(io, .cwd(), path) catch return;
        defer input.term();
        while (input.bio.rdline('\n') catch null) |line| {
            var fields: [2]Str = undefined;
            const data = try self.a.dupe(u8, std.mem.sliceTo(line[0 .. line.len - 1], 0));
            const n = @import("fields.zig").tokenize(data, &fields);
            if (n == 0) continue;
            const key = try std.ascii.allocLowerString(self.a, fields[0]);
            if (n == 2 and std.mem.eql(u8, key, "#include"))
                try self.read(io, fields[1], depth + 1)
            else
                try self.insert(key);
        }
    }

    // An exclusion suppresses later patterns for this address only.
    fn check(self: *Rules, address: Str) !?bool {
        for (self.patterns.items) |*p| {
            const matches = switch (p.match) {
                .exact => |s| std.mem.eql(u8, s, address),
                .re => |*re| try regexp.regexec(re, address, &.{}),
            };
            if (matches) return !p.exclude;
        }
        return null;
    }
};

fn escape(a: Alloc, buf: *std.ArrayList(u8), text: Str) !void {
    for (text) |ch| {
        if (std.mem.indexOfScalar(u8, ".*+?(|)\\[]^$", ch) != null) try buf.append(a, '\\');
        try buf.append(a, ch);
    }
}

fn simplify(a: Alloc, addr: Str) !Str {
    const at = std.mem.indexOfScalar(u8, addr, '@') orelse return std.mem.concat(a, u8, &.{ "=", addr });
    var buf: std.ArrayList(u8) = .empty;
    try buf.append(a, '~');
    try escape(a, &buf, addr[0 .. at + 1]);
    try buf.appendSlice(a, "(.*\\.)?");
    const domain = addr[at + 1 ..];
    var start: usize = 0;
    if (std.mem.lastIndexOfScalar(u8, domain, '.')) |last| {
        if (std.mem.lastIndexOfScalar(u8, domain[0..last], '.')) |prev| {
            if (prev != 0) start = prev + 1;
        }
    }
    try escape(a, &buf, domain[start..]);
    return buf.items;
}

pub fn run(io: Io, alloc: Alloc, name: Str, args: []const [:0]const u8) !u8 {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var rest = args;
    while (rest.len != 0 and rest[0].len > 1 and rest[0][0] == '-') {
        const end = std.mem.eql(u8, rest[0], "--");
        rest = rest[1..];
        if (end) break;
    }
    if (rest.len < 3 or !(std.mem.eql(u8, rest[0], "check") or std.mem.eql(u8, rest[0], "add"))) {
        std.debug.print("usage: {s} 'check|add' patternfile addr [addr*]\n", .{name});
        return 1;
    }
    var rules = Rules{ .a = a };
    try rules.read(io, rest[1], 0);
    const adding = std.mem.eql(u8, rest[0], "add");
    var pending: std.ArrayList(Str) = .empty;
    for (rest[2..]) |path| {
        for (try readAddresses(io, a, path)) |raw| {
            const addr = try std.ascii.allocLowerString(a, raw);
            if (adding) {
                try pending.append(a, addr);
            } else if (try rules.check(addr) orelse false) return 0;
        }
    }
    if (!adding) return 1;
    const file = Io.Dir.cwd().openFile(io, rest[1], .{ .mode = .write_only }) catch return 0;
    defer file.close(io);
    var offset = file.length(io) catch return 0;
    for (pending.items) |addr| {
        if (try rules.check(addr) != null) continue;
        const pattern = try simplify(a, addr);
        const line = try std.mem.concat(a, u8, &.{ try quote.quotestrdup(a, pattern, null), "\t", try quote.quotestrdup(a, addr, null), "\n" });
        file.writePositionalAll(io, line, offset) catch return 0;
        offset += line.len;
        try rules.insert(pattern);
    }
    return 0;
}

test "ordered exclusions, include files and duplicate domain additions" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try std.fs.path.join(a, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path });
    const rules = try std.fs.path.joinZ(a, &.{ dir, "rules" });
    const input = try std.fs.path.joinZ(a, &.{ dir, "input" });
    const extra = try std.fs.path.joinZ(a, &.{ dir, "More" });
    const initial = try std.mem.concat(a, u8, &.{ "#Include '", extra, "'\n=blocked\n" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "More", .data = "!=Blocked\n" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "rules", .data = initial });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "input", .data = "Blocked A+b@Sub.Ex.Org a+b@ex.org" });
    const args: []const [:0]const u8 = &.{ "check", rules, input };
    try t.expectEqual(1, try run(t.io, t.allocator, "list", args));
    try t.expectEqual(0, try run(t.io, t.allocator, "list", &.{ "add", rules, input }));
    try t.expectEqual(0, try run(t.io, t.allocator, "list", args));
    const contents = try tmp.dir.readFileAlloc(t.io, "rules", a, .limited(1024));
    try t.expectEqualStrings(try std.mem.concat(a, u8, &.{ initial, "~a\\+b@(.*\\.)?ex\\.org\ta+b@sub.ex.org\n" }), contents);
}
