const std = @import("std");
const path = std.fs.path;
const Str = []const u8;

pub fn execute(io: std.Io, env: *const std.process.Environ.Map, argv: []const Str) !u8 {
    var child = try std.process.spawn(io, .{ .argv = argv, .environ_map = env });
    defer child.kill(io);
    return switch (try child.wait(io)) {
        .exited => |status| status,
        .signal => |sig| 128 +% @as(u8, @truncate(@backingInt(sig))),
        else => 1,
    };
}

pub fn reorder(a: std.mem.Allocator, old: Str, bin: Str, unix: bool) !Str {
    var parts: std.ArrayList(Str) = .empty;
    if (!unix) {
        // bin/9 and bin/9.rc only inspect the first component. Later
        // occurrences and empty components are significant to the caller.
        var components = std.mem.splitScalar(u8, old, path.delimiter);
        if (std.mem.eql(u8, components.first(), bin)) return a.dupe(u8, old);
        return std.mem.join(a, &.{path.delimiter}, &.{ bin, old });
    }
    var dirs = std.mem.splitScalar(u8, old, path.delimiter);
    while (dirs.next()) |dir| {
        if (!std.mem.eql(u8, dir, bin)) try parts.append(a, dir);
    }
    try parts.append(a, bin);
    return std.mem.join(a, &.{path.delimiter}, parts.items);
}

pub fn prepare(init: std.process.Init, argv0: Str, unix: bool) !void {
    const a = init.arena.allocator();
    const env = init.environ_map;
    const io = init.io;
    const configured = env.get("PLAN9") orelse "";
    if (unix and configured.len == 0) return;
    const root = if (configured.len != 0) configured else blk: {
        const bin = std.process.executableDirPathAlloc(io, a) catch path.dirname(argv0) orelse ".";
        break :blk try path.resolve(a, &.{ bin, ".." });
    };
    if (configured.len == 0) try env.put("PLAN9", root);
    const bin = try path.join(a, &.{ root, "bin" });
    const old = env.get("PATH") orelse "";
    const adjusted = try reorder(a, old, bin, unix);
    try env.put("PATH", adjusted);
}

pub fn external(init: std.process.Init, argv0: Str, args: []const [:0]const u8, unix: bool) !u8 {
    if (args.len == 0) return 0;
    const a = init.arena.allocator();
    const env = init.environ_map;
    const io = init.io;
    try prepare(init, argv0, unix);
    const adjusted = env.get("PATH") orelse "";
    const argv = try a.alloc(Str, args.len);
    for (args, 0..) |arg, i| argv[i] = arg;
    // Spawn searches the parent PATH, so resolve the adjusted order first.
    if (path.dirname(args[0]) == null) {
        var dirs = std.mem.splitScalar(u8, adjusted, path.delimiter);
        var denied = false;
        while (dirs.next()) |dir| {
            argv[0] = try path.join(a, &.{ if (dir.len == 0) "." else dir, args[0] });
            if (execute(io, env, argv)) |code| return code else |err| switch (err) {
                error.FileNotFound, error.NotDir => continue,
                error.AccessDenied => {
                    denied = true;
                    continue;
                },
                else => return err,
            }
        }
        std.debug.print("{s}: {s}: {s}\n", .{ if (unix) @as(Str, "u") else "9", args[0], if (denied) @as(Str, "permission denied") else "not found" });
        return if (denied) 126 else 127;
    }
    return execute(io, env, argv) catch |err| {
        std.debug.print("9: {s}: {s}\n", .{ args[0], @errorName(err) });
        return if (err == error.FileNotFound) 127 else 126;
    };
}

test "move the Plan 9 bin directory without duplicating it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const sep = &[_]u8{path.delimiter};
    const old = try std.mem.join(arena.allocator(), sep, &.{ "p", "u", "p", "local" });
    try std.testing.expectEqualStrings(old, try reorder(arena.allocator(), old, "p", false));
    const prepend = try std.mem.join(arena.allocator(), sep, &.{ "local", old });
    try std.testing.expectEqualStrings(prepend, try reorder(arena.allocator(), old, "local", false));
    const next = try reorder(arena.allocator(), old, "p", true);
    try std.testing.expectEqualStrings(try std.mem.join(arena.allocator(), sep, &.{ "u", "local", "p" }), next);
}
