const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const windows = @import("builtin").os.tag == .windows;
fn render(w: *Io.Writer, title: Str) !void {
    var it = std.mem.splitScalar(u8, title, '\n');
    while (it.next()) |line| try w.print("\x1b];{s}\x07", .{line});
}
pub fn run(io: Io, gpa: std.mem.Allocator, env: *const std.process.Environ.Map, args: []const [:0]const u8, awd: bool) !u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const title: Str = if (awd) blk: {
        if (args.len > 1 or (args.len == 1 and std.mem.startsWith(u8, args[0], "-"))) {
            std.debug.print("usage: awd [label]\n", .{});
            return 1;
        }
        var hostbuf: [if (windows) 0 else std.posix.HOST_NAME_MAX]u8 = undefined;
        var sys: Str = if (args.len != 0) args[0] else env.get("sysname") orelse "";
        if (args.len == 0 and sys.len == 0) {
            const hostname: Str = if (windows) env.get("COMPUTERNAME") orelse "" else try std.posix.gethostname(&hostbuf);
            sys = hostname[0 .. std.mem.findScalar(u8, hostname, '.') orelse hostname.len];
        }
        const cwd = try std.process.currentPathAlloc(io, a);
        break :blk try std.fmt.allocPrint(a, "{s}/-{s}", .{ std.mem.trimEnd(u8, cwd, "/"), sys });
    } else try std.mem.join(a, " ", args);
    const tty = try Io.Dir.cwd().openFile(io, if (windows) "CONOUT$" else "/dev/tty", .{ .mode = .write_only });
    defer tty.close(io);
    var buf: [4096]u8 = undefined;
    var w: Io.File.Writer = .initStreaming(tty, io, &buf);
    try render(&w.interface, title);
    try w.interface.flush();
    return 0;
}
test "each line sets the terminal title" {
    var w = Io.Writer.Allocating.init(std.testing.allocator);
    defer w.deinit();
    try render(&w.writer, "a b\nc");
    try std.testing.expectEqualStrings("\x1b];a b\x07\x1b];c\x07", w.written());
}
