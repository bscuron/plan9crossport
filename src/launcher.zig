const std = @import("std");
const path = std.fs.path;
const Str = []const u8;

fn execute(io: std.Io, env: *const std.process.Environ.Map, argv: []const Str) !u8 {
    var child = try std.process.spawn(io, .{ .argv = argv, .environ_map = env });
    defer child.kill(io);
    return switch (try child.wait(io)) {
        .exited => |status| status,
        .signal => |sig| 128 +% @as(u8, @truncate(@backingInt(sig))),
        else => 1,
    };
}

pub fn external(init: std.process.Init, argv0: Str, args: []const [:0]const u8) !u8 {
    const a = init.arena.allocator();
    const env = init.environ_map;
    const io = init.io;
    const configured = env.get("PLAN9") orelse "";
    const root = if (configured.len != 0) configured else blk: {
        const bin = std.process.executableDirPathAlloc(io, a) catch path.dirname(argv0) orelse ".";
        break :blk try path.resolve(a, &.{ bin, ".." });
    };
    if (configured.len == 0) try env.put("PLAN9", root);
    const bin = try path.join(a, &.{ root, "bin" });
    const old = env.get("PATH") orelse "";
    var dirs = std.mem.splitScalar(u8, old, path.delimiter);
    if (!std.mem.eql(u8, dirs.first(), bin)) {
        try env.put("PATH", try std.fmt.allocPrint(a, "{s}{c}{s}", .{ bin, path.delimiter, old }));
    }
    const argv = try a.alloc(Str, args.len);
    for (args, 0..) |arg, i| argv[i] = arg;
    // Zig searches the parent PATH. Try the added directory explicitly.
    if (path.dirname(args[0]) == null) {
        argv[0] = try path.join(a, &.{ bin, args[0] });
        if (execute(io, env, argv)) |code| return code else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }
        argv[0] = args[0];
    }
    return execute(io, env, argv) catch |err| {
        std.debug.print("9: {s}: {s}\n", .{ args[0], @errorName(err) });
        return if (err == error.FileNotFound) 127 else 126;
    };
}
