// System-wide aliases under $PLAN9/mail/lib. Preserve the spelling of an
// alias target while matching input names and local hostnames without case.
const std = @import("std");
const Io = std.Io;
const Alloc = std.mem.Allocator;
const Env = std.process.Environ.Map;
const Str = []const u8;
const eq = std.ascii.eqlIgnoreCase;
fn unescape(a: Alloc, name: Str) !Str {
    const lower = try std.ascii.allocLowerString(a, name);
    var i: usize = 0;
    var n: usize = 0;
    while (i < lower.len) : (i += 1) {
        if (i + 4 <= lower.len and std.mem.startsWith(u8, lower[i..], "%%") and std.ascii.isHex(lower[i + 2]) and std.ascii.isHex(lower[i + 3])) {
            lower[n] = try std.fmt.parseInt(u8, lower[i + 2 .. i + 4], 16);
            i += 3;
        } else lower[n] = lower[i];
        n += 1;
    }
    return lower[0..n];
}
fn loop(name: Str, target: Str, hosts: []const Str) bool {
    if (eq(name, target)) return true;
    const pair = if (std.mem.cutScalar(u8, target, '!')) |v| v else if (std.mem.cutScalar(u8, target, '@')) |v| .{ v[1], v[0] } else return false;
    if (!eq(name, pair[1])) return false;
    for (hosts) |h| if (h.len != 0 and eq(h, pair[0])) return true;
    return false;
}
const Files = struct {
    io: Io,
    a: Alloc,
    dir: Io.Dir,
    tables: std.ArrayList(Str) = .empty,
    debug: bool = false,
    out: *Io.Writer,
    fn read(f: *Files, path: Str, listing: bool, depth: usize) !void {
        if (depth > 32) return error.IncludeLoop;
        const data = f.dir.readFileAlloc(f.io, path, f.a, .unlimited) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        var lines = std.mem.tokenizeAny(u8, data, "\n\r");
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t");
            if (line.len == 0) continue;
            if (std.mem.startsWith(u8, line, "#include ")) {
                const include = std.mem.trim(u8, line[9..], " \t\"'");
                try f.read(include, listing, depth + 1);
                continue;
            }
            if (line[0] == '#') continue;
            if (listing) {
                var names = std.mem.tokenizeAny(u8, line, " \t");
                while (names.next()) |file| {
                    if (file[0] == '#') break;
                    if (f.debug) try f.out.print("file {s}\n", .{file});
                    try f.read(file, false, depth + 1);
                }
            } else try f.tables.append(f.a, line);
        }
    }
    fn translate(f: *Files, name: Str, hosts: []const Str, from: bool) !void {
        if (std.mem.findScalar(u8, name, '!') == null) for (f.tables.items) |line| {
            var fields = std.mem.tokenizeAny(u8, line, " \t");
            const key = fields.next() orelse continue;
            if (f.debug) try f.out.print("comparing {s} to {s}\n", .{ key, name });
            if (!eq(key, name)) continue;
            var found = false;
            while (fields.next()) |token| {
                if (token[0] == '#') break;
                const target = if (loop(name, token, hosts)) try std.mem.concat(f.a, u8, &.{ "local!", name }) else token;
                if (from) {
                    const domain = if (std.mem.cutScalar(u8, target, '!')) |v| v[0] else if (std.mem.cutScalar(u8, target, '@')) |v| v[1] else target;
                    return f.out.writeAll(domain);
                }
                try f.out.print("{s}\n", .{target});
                found = true;
            }
            if (found) return;
            break;
        };
        if (!from) try f.out.print("local!{s}\n", .{name});
    }
};
pub fn run(io: Io, gpa: Alloc, env: *const Env, argv: []const [:0]const u8, out: *Io.Writer) !u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const root = env.get("PLAN9") orelse try std.fs.path.resolve(a, &.{ try std.process.executableDirPathAlloc(io, a), ".." });
    const dir = try Io.Dir.cwd().openDir(io, try std.fs.path.join(a, &.{ root, "mail", "lib" }), .{});
    defer dir.close(io);
    var files = Files{ .a = a, .io = io, .dir = dir, .out = out };
    var args = argv;
    var listing: Str = "namefiles";
    var from = false;
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        const arg = args[0];
        args = args[1..];
        switch (arg[1]) {
            'f' => from = true,
            'd' => files.debug = true,
            'n' => {
                if (args.len == 0) return error.Usage;
                listing = args[0];
                args = args[1..];
            },
            else => return error.Usage,
        }
    }
    try files.read(if (from) "fromfiles" else listing, true, 0);
    const hosts = [_]Str{ env.get("sysname") orelse "", env.get("HOSTNAME") orelse "", env.get("COMPUTERNAME") orelse "" };
    for (args) |name| try files.translate(try unescape(a, name), &hosts, from);
    return 0;
}
test "self aliases and escaped input" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("name!user", try unescape(arena.allocator(), "Name%%21USER"));
    try std.testing.expect(loop("name", "HOST!Name", &.{"host"}));
    try std.testing.expect(!loop("name", "name@other", &.{"host"}));
}
