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
    // Acme displays a single merged stream for terminal output, while
    // selection filters and sam need separate stdout and diagnostics.
    stream: ?Stream = null,
    shell: ?Str = null,
    acme_status: bool = false,
};
pub const Stream = struct {
    context: *anyopaque,
    emit: *const fn (*anyopaque, Str) anyerror!void,
};
const Pipe = struct {
    reader: Io.File,
    writer: Io.File,
    const Win = struct {
        extern "kernel32" fn CreatePipe(*Io.File.Handle, *Io.File.Handle, ?*anyopaque, u32) callconv(.winapi) i32;
    };
    fn open() !Pipe {
        var ends: [2]Io.File.Handle = undefined;
        if (@import("builtin").os.tag == .windows) {
            if (Win.CreatePipe(&ends[0], &ends[1], null, 0) == 0) return error.CreatePipe;
        } else ends = try Io.Threaded.pipe2(.{ .CLOEXEC = true });
        return .{
            .reader = .{ .handle = ends[0], .flags = .{ .nonblocking = false } },
            .writer = .{ .handle = ends[1], .flags = .{ .nonblocking = false } },
        };
    }
};
pub const Result = struct { out: Str = "", diagnostics: Str = "", success: bool = false };
fn feed(io: Io, file: Io.File, data: Str) anyerror!void {
    defer file.close(io);
    file.writeStreamingAll(io, data) catch |err| if (err != error.BrokenPipe) return err;
}
pub fn capture(io: Io, a: std.mem.Allocator, job: Request) !Result {
    const merged = if (job.stream != null) try Pipe.open() else null;
    defer if (merged) |pipe| pipe.reader.close(io);
    var writer_open = merged != null;
    defer if (writer_open) merged.?.writer.close(io);
    const output: std.process.SpawnOptions.StdIo = if (merged) |pipe| .{ .file = pipe.writer } else .pipe;
    var child = try std.process.spawn(io, .{
        .argv = if (job.shell) |shell| &.{ shell, "-c", job.command } else &.{ job.runner, "rc", "-c", job.command },
        .cwd = .{ .path = job.dir },
        .environ_map = job.env,
        .stdin = if (job.input == null) .ignore else .pipe,
        .stdout = output,
        .stderr = output,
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
    if (merged) |pipe| {
        pipe.writer.close(io);
        writer_open = false;
        var buf: [16384]u8 = undefined;
        const sink = job.stream.?;
        while (pipe.reader.readStreaming(io, &.{&buf})) |n| {
            try sink.emit(sink.context, buf[0..n]);
        } else |err| if (err != error.EndOfStream) return err;
        const term = try child.wait(io);
        if (feeder) |*f| try f.await(io);
        return .{ .diagnostics = try statusText(a, job, term), .success = term.success() };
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
    const status = try statusText(a, job, term);
    return .{ .out = try streams.toOwnedSlice(0), .diagnostics = try std.mem.concat(a, u8, &.{ streams.reader(1).buffered(), status }), .success = term.success() };
}

fn statusText(a: std.mem.Allocator, job: Request, term: std.process.Child.Term) !Str {
    if (term.success()) return "";
    if (job.acme_status) switch (term) {
        .exited => |code| return std.fmt.allocPrint(a, "{s}: exit {d}\n", .{ job.label, code }),
        else => return std.fmt.allocPrint(a, "{s}: exit {f}\n", .{ job.label, term }),
    };
    return std.fmt.allocPrint(a, "{s}: {f}\n", .{ job.label, term });
}
