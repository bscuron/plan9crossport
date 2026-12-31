const std = @import("std");
const Io = std.Io;
const Alloc = std.mem.Allocator;
const Str = []const u8;
const Args = []const [:0]const u8;
const Env = std.process.Environ.Map;
const os = @import("builtin").os.tag;
fn contains(s: Str, part: Str) bool {
    return std.mem.indexOf(u8, s, part) != null;
}
fn launch(io: Io, env: *const Env, args: []const Str) bool {
    var child = std.process.spawn(io, .{ .argv = args, .environ_map = env }) catch return false;
    defer child.kill(io);
    const status = child.wait(io) catch return false;
    return status == .exited and status.exited == 0;
}
fn url(io: Io, a: Alloc, arg: Str) !Str {
    if (Io.Dir.cwd().statFile(io, arg, .{})) |st| {
        if (st.kind == .file) {
            const cwd = try std.process.currentPathAlloc(io, a);
            const path = try std.fs.path.resolve(a, &.{ cwd, arg });
            if (os == .windows) std.mem.replaceScalar(u8, path, '\\', '/');
            const escaped = try std.mem.replaceOwned(u8, a, path, " ", "%20");
            return std.fmt.allocPrint(a, if (os == .windows) "file:///{s}" else "file://{s}", .{escaped});
        }
    } else |_| {}
    return std.mem.replaceOwned(u8, a, arg, " ", "");
}
pub fn web(io: Io, gpa: Alloc, env: *const Env, args: Args) !u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const configured = env.get("BROWSER") orelse "";
    const browser: Str = if (configured.len != 0) configured else switch (os) {
        .macos => "none",
        .windows => "explorer.exe",
        else => "firefox",
    };
    for (0..@max(1, args.len)) |i| {
        const link = if (args.len == 0) "about:blank" else try url(io, a, args[i]);
        if (os == .macos) {
            if (std.mem.eql(u8, browser, "none")) {
                _ = launch(io, env, &.{ "open", link });
            } else _ = launch(io, env, &.{ "open", "-a", if (contains(browser, "google-chrome")) "Google Chrome" else browser, link });
            continue;
        }
        if (contains(browser, "firefox") and launch(io, env, &.{ browser, "--new-tab", link })) continue;
        const mode: ?Str = if (contains(browser, "opera")) "new-page" else if (contains(browser, "firebird")) "new-window" else if (contains(browser, "mozilla")) "new-tab" else null;
        if (mode) |style| {
            if (launch(io, env, &.{ browser, "-remote", try std.fmt.allocPrint(a, "openURL({s},{s})", .{ link, style }) }) or !contains(browser, "mozilla")) continue;
        }
        _ = launch(io, env, &.{ browser, link });
    }
    if (contains(browser, "opera") and !launch(io, env, &.{ browser, "-remote", "raise()" })) return 1;
    return 0;
}
fn version(value: Str) !u32 {
    var parts = std.mem.splitScalar(u8, std.mem.trim(u8, value, " \r\n"), '.');
    var result: u32 = 0;
    for (0..3) |_| result = result * 100 + (try std.fmt.parseInt(u8, parts.next() orelse "0", 10));
    return result;
}
pub fn osxvers(io: Io, a: Alloc, out: *Io.Writer) !u8 {
    if (os != .macos) return 0;
    const info = try std.process.run(a, io, .{ .argv = &.{ "sw_vers", "-productVersion" } });
    defer a.free(info.stdout);
    defer a.free(info.stderr);
    try out.print("CFLAGS=$CFLAGS -DOSX_VERSION={d}\n", .{try version(info.stdout)});
    return 0;
}
test "macOS version components" {
    try std.testing.expectEqual(101506, try version("10.15.6\n"));
    try std.testing.expectEqual(150200, try version("15.2"));
}
