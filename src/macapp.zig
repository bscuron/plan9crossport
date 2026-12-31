// The app bundles contain the same Zig executable as bin/9. The parent
// directory of mac/ is the installation root unless PLAN9 is set.
const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const Args = []const [:0]const u8;
const Alloc = std.mem.Allocator;
const Cocoa = @import("cocoa.zig");
const Kind = enum { terminal, plumb };
fn kind(path: Str) ?Kind {
    if (std.mem.endsWith(u8, path, "/9term.app/Contents/MacOS/9term")) return .terminal;
    if (std.mem.endsWith(u8, path, "/Plumb.app/Contents/MacOS/plumb")) return .plumb;
    return null;
}
pub fn launch(init: std.process.Init, argv: Args) !?u8 {
    if (argv.len == 0) return null;
    const mode = kind(argv[0]) orelse return null;
    const a = init.arena.allocator();
    const io = init.io;
    const env = init.environ_map;
    const bin = try std.process.executableDirPathAlloc(io, a);
    const root = env.get("PLAN9") orelse try std.fs.path.resolve(a, &.{ bin, "../../../.." });
    if (env.get("PLAN9") == null) try env.put("PLAN9", root);
    const path = try std.fmt.allocPrint(a, "{s}/bin:{s}", .{ root, env.get("PATH") orelse "/usr/bin:/bin" });
    try env.put("PATH", path);
    if (env.get("PLAN9_DISPLAY") == null) try env.put("PLAN9_DISPLAY", "cocoa");
    var args = argv[1..];
    if (args.len != 0 and std.mem.startsWith(u8, args[0], "-psn_")) args = args[1..];
    switch (mode) {
        .terminal => {
            if (env.get("HOME")) |home| try std.process.setCurrentPath(io, home);
            const shell = try a.dupeSentinel(u8, env.get("SHELL") orelse "/bin/zsh", 0);
            const command: Args = if (args.len != 0) args else &.{ "-W600x800", shell, "-l" };
            return try @import("term.zig").run(io, init.gpa, env, argv[0], command);
        },
        .plumb => {
            const files = if (args.len > 0) args else try Cocoa.documents(a);
            const user = env.get("USER") orelse "none";
            for (files) |file| {
                const status = try @import("plumb.zig").macedit(io, init.gpa, user, env, &.{file});
                if (status != 0) return status;
            }
            return 0;
        },
    }
}
pub fn macargv(gpa: Alloc, args: Args, out: *Io.Writer) !u8 {
    if (args.len != 0) return error.Usage;
    if (@import("builtin").os.tag != .macos) return error.UnsupportedPlatform;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    for (try Cocoa.documents(arena.allocator())) |path| try out.print("{s}\n", .{path});
    return 0;
}
test "only bundled launchers receive Finder startup handling" {
    try std.testing.expectEqual(Kind.terminal, kind("/Applications/Plan 9/mac/9term.app/Contents/MacOS/9term").?);
    try std.testing.expectEqual(Kind.plumb, kind("/mac/Plumb.app/Contents/MacOS/plumb").?);
    try std.testing.expectEqual(null, kind("/usr/local/plan9/bin/plumb"));
}
