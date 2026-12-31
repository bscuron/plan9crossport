const std = @import("std");
const Io = std.Io;
const Args = []const [:0]const u8;

fn report(w: *Io.Writer, times: [3]u64, args: Args, status: u8) !void {
    for (times, "usr") |ms, suffix| try w.print("{d}.{d:0>3}{c} ", .{ ms / 1000, ms % 1000, suffix });
    try w.writeByte('\t');
    for (args[0..@min(args.len, 5)]) |arg| try w.print(" {s}", .{arg});
    if (args.len >= 5) try w.writeAll(" ...");
    if (status != 0) try w.print("  # status={d}", .{status});
    try w.writeByte('\n');
}

fn millis(t: anytype) u64 {
    return @intCast(@as(i64, t.sec) * 1000 + @divTrunc(t.usec, 1000));
}

const windows = @import("builtin").os.tag == .windows;
const win = std.os.windows;
extern "kernel32" fn GetCurrentProcess() callconv(.winapi) win.HANDLE;
extern "kernel32" fn DuplicateHandle(win.HANDLE, win.HANDLE, win.HANDLE, *win.HANDLE, u32, i32, u32) callconv(.winapi) i32;
extern "kernel32" fn CloseHandle(win.HANDLE) callconv(.winapi) i32;
extern "kernel32" fn GetProcessTimes(win.HANDLE, *win.FILETIME, *win.FILETIME, *win.FILETIME, *win.FILETIME) callconv(.winapi) i32;

fn cpuMillis(t: win.FILETIME) u64 {
    return ((@as(u64, t.dwHighDateTime) << 32) | t.dwLowDateTime) / 10_000;
}

pub fn run(io: Io, alloc: std.mem.Allocator, args: Args) !u8 {
    if (args.len == 0) {
        std.debug.print("usage: time command\n", .{});
        return 1;
    }
    const argv = try alloc.alloc([]const u8, args.len);
    defer alloc.free(argv);
    for (args, 0..) |arg, i| argv[i] = arg;
    const start = Io.Timestamp.now(io, .awake);
    var child = std.process.spawn(io, .{ .argv = argv, .request_resource_usage_statistics = !windows }) catch |err| {
        std.debug.print("time: {s}: {s}\n", .{ args[0], @errorName(err) });
        return 1;
    };
    defer child.kill(io);
    // Child.wait closes the Windows process handle. Keep a private
    // reference so CPU counters include the process's final timeslice.
    var process: win.HANDLE = undefined;
    const retained = if (windows) blk: {
        const current = GetCurrentProcess();
        break :blk DuplicateHandle(current, child.id.?, current, &process, 0, 0, 2) != 0;
    } else false;
    defer if (retained) {
        _ = CloseHandle(process);
    };
    const term = try child.wait(io);
    const elapsed = start.durationTo(Io.Timestamp.now(io, .awake)).toMilliseconds();
    var times = [_]u64{ 0, 0, @intCast(@max(0, elapsed)) };
    switch (@import("builtin").os.tag) {
        .linux, .openbsd, .freebsd, .netbsd, .dragonfly, .macos, .illumos => if (child.resource_usage_statistics.rusage) |ru| {
            times[0] = millis(ru.utime);
            times[1] = millis(ru.stime);
        },
        .windows => if (retained) {
            var created: win.FILETIME = undefined;
            var exited: win.FILETIME = undefined;
            var kernel: win.FILETIME = undefined;
            var user: win.FILETIME = undefined;
            if (GetProcessTimes(process, &created, &exited, &kernel, &user) != 0) {
                times[0] = cpuMillis(user);
                times[1] = cpuMillis(kernel);
            }
        },
        else => {},
    }
    const code = switch (term) {
        .exited => |status| status,
        else => @as(u8, 1),
    };
    var buf: [512]u8 = undefined;
    var err = Io.File.stderr().writerStreaming(io, &buf);
    try report(&err.interface, times, args, code);
    try err.interface.flush();
    return @intFromBool(code != 0);
}

test "time status and argument truncation" {
    var buf: [128]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    try report(&out, .{ 10, 1000, 1003 }, &.{ "cmd", "a", "b", "c", "d", "e" }, 2);
    try std.testing.expectEqualStrings("0.010u 1.000s 1.003r \t cmd a b c d ...  # status=2\n", out.buffered());
}

test "Windows CPU counters include high word and truncate sub-millisecond ticks" {
    try std.testing.expectEqual(429497, cpuMillis(.{ .dwHighDateTime = 1, .dwLowDateTime = 2704 }));
    try std.testing.expectEqual(0, cpuMillis(.{ .dwHighDateTime = 0, .dwLowDateTime = 9999 }));
}
