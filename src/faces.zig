const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const Alloc = std.mem.Allocator;
const Env = std.process.Environ.Map;
const Args = []const [:0]const u8;
const mem = @import("memdraw.zig");
const draw = @import("draw.zig");
fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}
fn entry(line: Str) ?struct { Str, Str } {
    if (line.len == 0 or line[0] == '#') return null;
    const end = std.mem.findAny(u8, line, " \t") orelse return null;
    if (end == 0) return null;
    return .{ line[0..end], std.mem.trim(u8, line[end..], " \t\r") };
}
fn translate(a: Alloc, domain: Str, source: Str) !Str {
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |line| {
        const kv = entry(line) orelse continue;
        const expr = try std.mem.concat(a, u8, &.{ if (kv[0][0] == '^') "" else "^", kv[0], if (kv[0][kv[0].len - 1] == '$') "" else "$" });
        var re = try @import("regexp.zig").compile(a, expr, .{});
        defer re.deinit();
        if (try re.find(domain, 0) != null) return kv[1];
    }
    return domain;
}
const Database = struct {
    a: Alloc,
    io: Io,
    roots: [2]Str,
    default_domain: Str,
    fn init(io: Io, a: Alloc, env: *const Env) !Database {
        const home = env.get("HOME") orelse env.get("USERPROFILE") orelse ".";
        const root = env.get("PLAN9") orelse try std.fs.path.resolve(a, &.{ try std.process.executableDirPathAlloc(io, a), ".." });
        return .{ .io = io, .a = a, .roots = .{ try std.fs.path.join(a, &.{ home, "lib", "face" }), try std.fs.path.join(a, &.{ root, "face" }) }, .default_domain = env.get("facedom") orelse "astro" };
    }
    fn directory(db: Database, path: Str, domain: Str, user: Str, depth: usize) anyerror!?Str {
        if (depth > 32) return error.FaceNesting;
        const dir = Io.Dir.cwd().openDir(db.io, path, .{ .iterate = true }) catch return null;
        defer dir.close(db.io);
        const list = dir.readFileAlloc(db.io, ".machinelist", db.a, .unlimited) catch "";
        const dom = try translate(db.a, domain, list);
        if (dir.readFileAlloc(db.io, ".dict", db.a, .unlimited)) |source| {
            const key = try std.mem.concat(db.a, u8, &.{ dom, "/", user });
            var lines = std.mem.splitScalar(u8, source, '\n');
            while (lines.next()) |line| {
                const kv = entry(line) orelse continue;
                if (eq(kv[0], key)) return try std.fs.path.join(db.a, &.{ path, kv[1] });
            }
            return null;
        } else |_| {}
        var it = dir.iterate();
        while (try it.next(db.io)) |e| {
            if (e.kind != .directory or std.mem.startsWith(u8, e.name, "48x48x")) continue;
            if (try db.directory(try std.fs.path.join(db.a, &.{ path, e.name }), dom, user, depth + 1)) |file| return file;
        }
        for ([_]Str{ "48x48x8", "48x48x4", "48x48x2", "48x48x1" }) |name| {
            if (try db.directory(try std.fs.path.join(db.a, &.{ path, name }), dom, user, depth + 1)) |file| return file;
        }
        return null;
    }
    fn lookup(db: Database, domain: Str, user: Str) !?Str {
        var d = domain;
        while (d.len != 0) {
            for (db.roots) |root| if (try db.directory(root, d, user, 0)) |file| return file;
            d = (std.mem.cutScalar(u8, d, '.') orelse break)[1];
        }
        return null;
    }
    fn find(db: Database, domain: Str, user: Str) !?Str {
        const d = if (domain.len != 0) domain else db.default_domain;
        if (try db.lookup(d, user)) |file| return file;
        if (try db.lookup(d, "unknown")) |file| return file;
        return if (eq(d, db.default_domain)) null else try db.lookup("unknown", "unknown");
    }
};
pub fn dblook(io: Io, gpa: Alloc, env: *const Env, args: Args, out: *Io.Writer) !u8 {
    if (args.len != 2) return error.Usage;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const db = try Database.init(io, arena.allocator(), env);
    try out.print("{s}\n", .{try db.find(args[1], args[0]) orelse "<nil>"});
    return 0;
}
test "machine aliases are anchored before dictionary lookup" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const data = "test\\.example local\n.*\\.example other\n";
    try std.testing.expectEqualStrings("local", try translate(arena.allocator(), "test.example", data));
    try std.testing.expectEqualStrings("other", try translate(arena.allocator(), "other.example", data));
    try std.testing.expectEqualStrings("test.example.com", try translate(arena.allocator(), "test.example.com", data));
}
