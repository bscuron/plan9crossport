// Shared process I/O for user-submitted Acme and sam commands.
// The result is owned by the caller's arena.
const std = @import("std");
const Io = std.Io;
const Str = []const u8;
pub const Request = struct {
    runner: Str,
    dir: Str,
    env: *const std.process.Environ.Map,
    command: Str,
    input: ?Str = null,
    cap: usize = std.math.maxInt(usize),
    label: Str,
};
pub const Result = struct { out: Str = "", diagnostics: Str = "", success: bool = false };
fn feed(io: Io, file: Io.File, data: Str) anyerror!void {
    defer file.close(io);
    file.writeStreamingAll(io, data) catch |err| if (err != error.BrokenPipe) return err;
}
pub fn capture(io: Io, a: std.mem.Allocator, job: Request) !Result {
    var child = try std.process.spawn(io, .{
        .argv = &.{ job.runner, "rc", "-c", job.command },
        .cwd = .{ .path = job.dir },
        .environ_map = job.env,
        .stdin = if (job.input == null) .ignore else .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
        .create_no_window = true,
    });
    // Drain both child streams while feeding stdin. Writing the
    // entire selection first would deadlock on large filters.
    var feeder: ?Io.Future(anyerror!void) = null;
    defer if (feeder) |*f| f.cancel(io) catch {};
    defer child.kill(io);
    if (job.input) |data| {
        feeder = try io.concurrent(feed, .{ io, child.stdin.?, data });
        child.stdin = null;
    }
    var storage: Io.File.MultiReader.Buffer(2) = undefined;
    var streams: Io.File.MultiReader = undefined;
    streams.init(a, io, storage.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer streams.deinit();
    while (streams.fill(4096, .none)) |_| {
        if (streams.reader(0).bufferedLen() > job.cap or streams.reader(1).bufferedLen() > job.cap) return error.StreamTooLong;
    } else |err| if (err != error.EndOfStream) return err;
    try streams.checkAnyError();
    const term = try child.wait(io);
    if (feeder) |*f| try f.await(io);
    const status: Str = if (term.success()) "" else try std.fmt.allocPrint(a, "{s}: {f}\n", .{ job.label, term });
    return .{ .out = try streams.toOwnedSlice(0), .diagnostics = try std.mem.concat(a, u8, &.{ streams.reader(1).buffered(), status }), .success = term.success() };
}
