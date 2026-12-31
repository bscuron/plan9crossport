const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const Args = []const [:0]const u8;
const Alloc = std.mem.Allocator;
const Stamp = struct {
    inode: Io.File.INode,
    mtime: i96,
    size: u64,
    fn get(io: Io, name: Str) ?Stamp {
        const s = Io.Dir.cwd().statFile(io, name, .{}) catch return null;
        return .{ .inode = s.inode, .mtime = s.mtime.nanoseconds, .size = s.size };
    }
};
fn location(a: Alloc, cwd: Str, name: Str, line: Str) ![:0]const u8 {
    const file = try std.fs.path.resolve(a, &.{ cwd, name });
    return std.fmt.allocPrintSentinel(a, "{s}{s}", .{ file, line }, 0);
}
fn request(io: Io, a: Alloc, user: Str, env: *const std.process.Environ.Map, file: [:0]const u8, sam: ?Str) !u8 {
    if (sam) |path| {
        const pipe = try Io.Dir.cwd().openFile(io, path, .{ .mode = .write_only });
        defer pipe.close(io);
        const parts = std.mem.cutScalarLast(u8, file, ':') orelse .{ file, "" };
        const bytes = if (parts[1].len == 0) try std.fmt.allocPrint(a, "B {s}\n", .{parts[0]}) else try std.fmt.allocPrint(a, "B {s}\n{s}\n", .{ parts[0], parts[1] });
        try pipe.writeStreamingAll(io, bytes);
        return 0;
    }
    return @import("plumb.zig").run(io, a, user, env, &.{ "-s", "B", "-d", "edit", "--", file });
}
pub fn run(io: Io, gpa: Alloc, user: Str, env: *const std.process.Environ.Map, argv: Args, out: *Io.Writer, wait: bool) !u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var line: Str = "";
    var args = argv;
    if (args.len > 0 and args[0].len >= 2 and args[0][0] == '+' and std.ascii.isDigit(args[0][1])) {
        line = try std.fmt.allocPrint(a, ":{s}", .{args[0][1..]});
        args = args[1..];
    }
    if (args.len == 0) {
        std.debug.print("usage: B [+line] file...\n", .{});
        return 1;
    }
    const cwd = try std.process.currentPathAlloc(io, a);
    const before = if (wait) Stamp.get(io, args[0]) else null;
    var sam: ?Str = null;
    if (@import("builtin").os.tag != .windows) {
        const display: Str = env.get("DISPLAY") orelse "";
        const path = try std.fmt.allocPrint(a, "/tmp/.sam.{s}{s}{s}", .{ user, if (display.len != 0) "." else "", if (std.mem.eql(u8, display, ":0")) ":0.0" else display });
        if (Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false })) |s| {
            if (s.kind == .named_pipe) sam = path;
        } else |_| {}
    }
    var status: u8 = 0;
    for (args) |name| status = try request(io, a, user, env, try location(a, cwd, name, line), sam);
    if (wait and status == 0) {
        try out.writeAll("editing");
        for (argv) |arg| try out.print(" {s}", .{arg});
        try out.writeByte('\n');
        try out.flush();
        while (true) {
            try Io.sleep(io, .fromSeconds(1), .awake);
            if (!std.meta.eql(before, Stamp.get(io, args[0]))) break;
        }
    }
    return status;
}
test "editor line address follows the cleaned path" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("/work/file:22", try location(arena.allocator(), "/work/src", "../file", ":22"));
}

pub fn save(io: Io, args: Args, out: *Io.Writer) !u8 {
    if (args.len == 0) return 1;
    const force = args.len >= 2 and std.mem.eql(u8, args[1], "-f");
    if (!force and args.len >= 2 and args[1].len != 0) return 0;
    try out.print("{s}{s}\n", .{ args[0], if (force) @as(Str, "") else "?" });
    try out.flush();
    if (!force) {
        const tty = try Io.Dir.cwd().openFile(io, if (@import("builtin").os.tag == .windows) "CONIN$" else "/dev/tty", .{});
        defer tty.close(io);
        var buf: [128]u8 = undefined;
        var r = tty.readerStreaming(io, &buf);
        const initial = r.interface.takeByte() catch return 0;
        if (initial != '\n') while (true) {
            if ((r.interface.takeByte() catch break) == '\n') break;
        };
        if (initial != 'Y' and initial != 'y') return 0;
    }
    const file = try Io.Dir.cwd().createFile(io, args[0], .{});
    defer file.close(io);
    var ib: [8192]u8 = undefined;
    var ob: [8192]u8 = undefined;
    var input = Io.File.stdin().readerStreaming(io, &ib);
    var output = Io.File.Writer.initStreaming(file, io, &ob);
    _ = try input.interface.streamRemaining(&output.interface);
    try output.interface.flush();
    return 0;
}
