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
    discard_stdout: bool = false,
    control: ?*Control = null,
};
// A Kill request is scoped to one live child group. It can arrive
// before spawn completes. Never retain a pid after the child is reaped.
pub const Control = struct {
    const windows = @import("builtin").os.tag == .windows;
    const Handle = std.os.windows.HANDLE;
    const Win = struct {
        extern "kernel32" fn CreateJobObjectW(?*anyopaque, ?[*:0]const u16) callconv(.winapi) ?Handle;
        extern "kernel32" fn AssignProcessToJobObject(Handle, Handle) callconv(.winapi) i32;
        extern "kernel32" fn TerminateJobObject(Handle, u32) callconv(.winapi) i32;
        extern "kernel32" fn TerminateProcess(Handle, u32) callconv(.winapi) i32;
        extern "kernel32" fn ResumeThread(Handle) callconv(.winapi) u32;
        extern "kernel32" fn CloseHandle(Handle) callconv(.winapi) i32;
    };
    mutex: Io.Mutex = .init,
    id: ?std.process.Child.Id = null,
    group: ?Handle = null,
    stopped: bool = false,
    pub fn stop(c: *Control, io: Io) void {
        c.mutex.lockUncancelable(io);
        defer c.mutex.unlock(io);
        c.stopped = true;
        c.terminate();
    }
    fn terminate(c: *Control) void {
        const id = c.id orelse return;
        if (windows) {
            if (c.group) |group| {
                _ = Win.TerminateJobObject(group, 1);
            } else _ = Win.TerminateProcess(id, 1);
        } else if (id > 1) std.posix.kill(-id, .KILL) catch {};
    }
    fn attach(c: *Control, io: Io, child: *std.process.Child) !void {
        c.mutex.lockUncancelable(io);
        defer c.mutex.unlock(io);
        c.id = child.id;
        if (windows) {
            if (Win.CreateJobObjectW(null, null)) |group| {
                if (Win.AssignProcessToJobObject(group, child.id.?) != 0) c.group = group else _ = Win.CloseHandle(group);
            }
            if (Win.ResumeThread(child.thread_handle) == 0xffffffff) return error.ResumeThread;
        }
        if (c.stopped) c.terminate();
    }
    fn detach(c: *Control, io: Io) void {
        c.mutex.lockUncancelable(io);
        defer c.mutex.unlock(io);
        if (windows) if (c.group) |group| {
            _ = Win.CloseHandle(group);
            c.group = null;
        };
        c.id = null;
    }
};
pub const Stream = struct {
    context: *anyopaque,
    emit: *const fn (*anyopaque, Str) anyerror!void,
    // For a direct Acme filter, open wrsel after spawn, even if the
    // command produces no output. Keep diagnostics on the console.
    selection: ?*const fn (*anyopaque, Str) anyerror!void = null,
};
const Pipe = struct {
    reader: Io.File,
    writer: Io.File,
    fn open() !Pipe {
        const ends = try Io.Threaded.pipe2(.{ .CLOEXEC = true });
        return .{
            .reader = .{ .handle = ends[0], .flags = .{ .nonblocking = false } },
            .writer = .{ .handle = ends[1], .flags = .{ .nonblocking = false } },
        };
    }
};
pub const Result = struct {
    out: Str = "",
    diagnostics: Str = "",
    // Acme appends a failed command's status as a selected warning
    // after any terminal output. Sam consumes one diagnostics stream.
    status: Str = "",
    success: bool = false,

    fn finish(a: std.mem.Allocator, job: Request, term: std.process.Child.Term, out: Str, diagnostics: Str) !Result {
        const status = try statusText(a, job, term);
        return .{
            .out = out,
            .diagnostics = if (job.acme_status or status.len == 0) diagnostics else try std.mem.concat(a, u8, &.{ diagnostics, status }),
            .status = if (job.acme_status) status else "",
            .success = term.success(),
        };
    }
};
fn feed(io: Io, file: Io.File, data: Str) anyerror!void {
    defer file.close(io);
    file.writeStreamingAll(io, data) catch |err| if (err != error.BrokenPipe) return err;
}
pub fn capture(io: Io, a: std.mem.Allocator, job: Request) !Result {
    // Windows spawn reopens .file relative to its handle. Anonymous
    // pipes cannot be reopened, so use its own .pipe pair there.
    const merged: ?Pipe = if (job.stream != null and job.stream.?.selection == null and !Control.windows) try Pipe.open() else null;
    defer if (merged) |pipe| pipe.reader.close(io);
    var writer_open = merged != null;
    defer if (merged) |pipe| {
        if (writer_open) pipe.writer.close(io);
    };
    const output: std.process.SpawnOptions.StdIo = if (merged) |pipe| .{ .file = pipe.writer } else .pipe;
    var child = try std.process.spawn(io, .{
        .argv = if (job.shell) |shell| &.{ shell, "-c", job.command } else &.{ job.runner, "rc", "-c", job.command },
        .cwd = .{ .path = job.dir },
        .environ_map = job.env,
        .stdin = if (job.input == null) .ignore else .pipe,
        .stdout = if (job.discard_stdout and merged != null) .ignore else output,
        .stderr = output,
        .create_no_window = true,
        .pgid = if (job.control != null and !Control.windows) 0 else null,
        .start_suspended = job.control != null and Control.windows,
    });
    // Drain both child streams while feeding stdin. Writing the
    // entire selection first would deadlock on large filters.
    var feeder: ?Io.Future(anyerror!void) = null;
    defer if (feeder) |*f| f.cancel(io) catch {};
    defer child.kill(io);
    defer if (job.control) |control| control.detach(io);
    if (job.control) |control| try control.attach(io, &child);
    if (job.stream) |sink| if (sink.selection) |write| try write(sink.context, "");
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
        if (job.control) |control| control.detach(io);
        const term = try child.wait(io);
        if (feeder) |*f| try f.await(io);
        return Result.finish(a, job, term, "", "");
    }
    var storage: Io.File.MultiReader.Buffer(2) = undefined;
    var streams: Io.File.MultiReader = undefined;
    streams.init(a, io, storage.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer streams.deinit();
    while (streams.fill(4096, .none)) |_| {
        if (job.stream) |sink| {
            for (0..2) |i| {
                const reader = streams.reader(i);
                const bytes = reader.buffered();
                if (bytes.len == 0) continue;
                if (i != 0 or !job.discard_stdout) {
                    const write = if (i == 0) sink.selection orelse sink.emit else sink.emit;
                    try write(sink.context, bytes);
                }
                reader.toss(bytes.len);
            }
        }
        if (streams.reader(0).bufferedLen() > job.cap or streams.reader(1).bufferedLen() > job.cap) return error.StreamTooLong;
    } else |err| if (err != error.EndOfStream) return err;
    try streams.checkAnyError();
    if (job.control) |control| control.detach(io);
    const term = try child.wait(io);
    if (feeder) |*f| try f.await(io);
    return Result.finish(a, job, term, try streams.toOwnedSlice(0), try streams.toOwnedSlice(1));
}

fn statusText(a: std.mem.Allocator, job: Request, term: std.process.Child.Term) !Str {
    if (term.success()) return "";
    if (job.acme_status) switch (term) {
        .exited => |code| return std.fmt.allocPrint(a, "{s}: exit {d}\n", .{ job.label, code }),
        else => return std.fmt.allocPrint(a, "{s}: exit {f}\n", .{ job.label, term }),
    };
    return std.fmt.allocPrint(a, "{s}: {f}\n", .{ job.label, term });
}
