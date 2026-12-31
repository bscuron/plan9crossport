// VAC filters match the full path, with the first matching rule winning.
const std = @import("std");
const Matcher = @import("regexp.zig").Matcher;
const Str = []const u8;
const Alloc = std.mem.Allocator;
const Pattern = struct { include: bool, matcher: Matcher };

pub const Rules = struct {
    a: Alloc,
    rules: std.ArrayList(Pattern) = .empty,

    pub fn deinit(r: *Rules) void {
        for (r.rules.items) |*rule| rule.matcher.deinit();
        r.rules.deinit(r.a);
    }

    pub fn add(r: *Rules, glob: Str, include: bool) !void {
        var pattern = std.Io.Writer.Allocating.init(r.a);
        defer pattern.deinit();
        const w = &pattern.writer;
        try w.writeByte('^');
        var first = true;
        var i: usize = 0;
        while (i < glob.len) : (i += 1) {
            const ch = glob[i];
            switch (ch) {
                '*' => try w.writeAll(if (first) "([^./][^/]*)?" else "[^/]*"),
                '?' => try w.writeAll(if (first) "[^./]" else "[^/]"),
                '[' => {
                    try w.writeByte('[');
                    i += 1;
                    if (i < glob.len and glob[i] == '~') {
                        try w.writeByte('^');
                        i += 1;
                    }
                    while (i < glob.len and glob[i] != ']') : (i += 1) {
                        if (glob[i] == '/') return error.BadGlob;
                        if (glob[i] == '^' or glob[i] == '\\') try w.writeByte('\\');
                        try w.writeByte(glob[i]);
                    }
                    if (i == glob.len) return error.BadGlob;
                    try w.writeByte(']');
                },
                '.' => if (std.mem.startsWith(u8, glob[i..], "...")) {
                    try w.writeAll(".*");
                    i += 2;
                } else try w.writeAll("\\."),
                else => {
                    if (std.mem.indexOfScalar(u8, "()|^$]+\\", ch) != null) try w.writeByte('\\');
                    try w.writeByte(ch);
                },
            }
            first = ch == '/';
        }
        try w.writeByte('$');
        try r.rules.ensureUnusedCapacity(r.a, 1);
        r.rules.appendAssumeCapacity(.{ .include = include, .matcher = try Matcher.init(r.a, pattern.written(), .{}) });
    }

    pub fn load(r: *Rules, bytes: Str) !void {
        var lines = std.mem.tokenizeScalar(u8, bytes, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trimEnd(u8, raw, " \t\r\x0b\x0c");
            if (line.len == 0 or line[0] == '#') continue;
            const include = std.mem.startsWith(u8, line, "include ");
            if (!include and !std.mem.startsWith(u8, line, "exclude ")) return error.BadRule;
            try r.add(line[8..], include);
        }
    }

    pub fn accept(r: *Rules, path: Str) !bool {
        if (r.rules.items.len == 0) return true;
        var name = path;
        while (std.mem.startsWith(u8, name, "./")) name = name[2..];
        if (@import("builtin").os.tag == .windows) {
            const normalized = try r.a.dupe(u8, name);
            defer r.a.free(normalized);
            std.mem.replaceScalar(u8, normalized, '\\', '/');
            return r.match(normalized);
        }
        return r.match(name);
    }
    fn match(r: *Rules, name: Str) !bool {
        for (r.rules.items) |*rule| if (try rule.matcher.matches(name)) return rule.include;
        return true;
    }
};

test "VAC ordered exceptions, dot names and recursive globs" {
    const t = std.testing;
    var r = Rules{ .a = t.allocator };
    defer r.deinit();
    try r.load("# comment\ninclude a/keep\r\nexclude a/*\nexclude b/...\nexclude c/[~a]*\nexclude d/?a*\nexclude e/.../b\n");
    for ([_]Str{ "a/keep", "./a/.dot", "a/dir/x", "c/abc", "d/.abc", "d/a", "e/b" }) |path| try t.expect(try r.accept(path));
    for ([_]Str{ "./a/abc", "b/.dot", "b/a/b", "c/zab", "d/za", "e/a/b", "e/a/c/b" }) |path| try t.expect(!try r.accept(path));
    try t.expectError(error.BadGlob, r.add("[abc", false));
    try t.expectError(error.BadRule, r.load("omit file"));
}
