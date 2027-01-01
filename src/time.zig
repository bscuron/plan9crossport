const std = @import("std");
const Io = std.Io;
const Args = []const [:0]const u8;

// Plan 9 wait messages carry text for signals and decimal exit codes.
pub fn signalName(signal: std.posix.SIG) ?[]const u8 {
    const known = .{
        .{ "HUP", "hangup" },
        .{ "INT", "interrupt" },
        .{ "QUIT", "quit" },
        .{ "ILL", "sys: illegal instruction" },
        .{ "TRAP", "sys: breakpoint" },
        .{ "ABRT", "sys: abort" },
        .{ "EMT", "sys: emulate instruction executed" },
        .{ "FPE", "sys: fp: trap" },
        .{ "KILL", "sys: kill" },
        .{ "BUS", "sys: bus error" },
        .{ "SEGV", "sys: segmentation violation" },
        .{ "ALRM", "alarm" },
        .{ "TERM", "kill" },
        .{ "URG", "sys: urgent condition on socket" },
        .{ "STOP", "sys: stop" },
        .{ "TSTP", "sys: tstp" },
        .{ "CONT", "sys: cont" },
        .{ "CHLD", "sys: child" },
        .{ "TTIN", "sys: ttin" },
        .{ "TTOU", "sys: ttou" },
        .{ "IO", "sys: i/o possible on fd" },
        .{ "XCPU", "sys: cpu time limit exceeded" },
        .{ "XFSZ", "sys: file size limit exceeded" },
        .{ "VTALRM", "sys: virtual time alarm" },
        .{ "PROF", "sys: profiling timer alarm" },
        .{ "WINCH", "sys: window size change" },
        .{ "INFO", "sys: status request" },
        .{ "USR1", "sys: usr1" },
        .{ "USR2", "sys: usr2" },
        .{ "PIPE", "sys: write on closed pipe" },
    };
    inline for (known) |entry| {
        if (@hasField(std.posix.SIG, entry[0]) and signal == @field(std.posix.SIG, entry[0])) return entry[1];
    }
    return null;
}

fn report(w: *Io.Writer, times: [3]u64, args: Args, term: std.process.Child.Term, core: bool) !void {
    for (times, "usr") |ms, suffix| try w.print("{d}.{d:0>3}{c} ", .{ ms / 1000, ms % 1000, suffix });
    try w.writeByte('\t');
    for (args[0..@min(args.len, 5)]) |arg| try w.print(" {s}", .{arg});
    if (args.len >= 5) try w.writeAll(" ...");
    switch (term) {
        .exited => |code| if (code != 0) try w.print("  # status={d}", .{code}),
        .signal => |sig| if (!windows) {
            if (signalName(sig)) |name| {
                try w.print("  # status= {s}", .{name});
            } else try w.print("  # status= sys: signal {d}", .{@backingInt(sig)});
            if (core) try w.writeAll(" (core dumped)");
        } else try w.writeAll("  # status=1"),
        else => try w.writeAll("  # status=1"),
    }
    try w.writeByte('\n');
}

fn millis(t: anytype, round: bool) u64 {
    return @intCast(@as(i64, t.sec) * 1000 + @divTrunc(@as(i64, t.usec) + @as(i64, if (round) 500 else 0), 1000));
}

const windows = @import("builtin").os.tag == .windows;
const win = std.os.windows;
extern "kernel32" fn SetConsoleCtrlHandler(?*const fn (u32) callconv(.winapi) i32, i32) callconv(.winapi) i32;

fn consumeInterrupt(event: u32) callconv(.winapi) i32 {
    return @intFromBool(event == 0);
}

extern "kernel32" fn GetCurrentProcess() callconv(.winapi) win.HANDLE;
extern "kernel32" fn DuplicateHandle(win.HANDLE, win.HANDLE, win.HANDLE, *win.HANDLE, u32, i32, u32) callconv(.winapi) i32;
extern "kernel32" fn CloseHandle(win.HANDLE) callconv(.winapi) i32;
extern "kernel32" fn GetProcessTimes(win.HANDLE, *win.FILETIME, *win.FILETIME, *win.FILETIME, *win.FILETIME) callconv(.winapi) i32;

fn cpuMillis(t: win.FILETIME, round: bool) u64 {
    const ticks = (@as(u64, t.dwHighDateTime) << 32) | t.dwLowDateTime;
    return ticks / 10_000 + @as(u64, @intFromBool(round and ticks % 10_000 >= 5000));
}

fn launch(io: Io, alloc: std.mem.Allocator, argv: []const []const u8) !std.process.Child {
    var opts = std.process.SpawnOptions{ .argv = argv, .request_resource_usage_statistics = !windows };
    return std.process.spawn(io, opts) catch |err| {
        const name = argv[0];
        if (windows or std.mem.startsWith(u8, name, "/") or std.mem.startsWith(u8, name, "./") or std.mem.startsWith(u8, name, "../")) return err;
        switch (err) {
            error.FileNotFound, error.AccessDenied, error.NotDir => {},
            else => return err,
        }
        const path = try std.mem.concat(alloc, u8, &.{ "/bin/", name });
        defer alloc.free(path);
        opts.exe = .{ .explicit = .{ .dir = .cwd(), .path = path } };
        return std.process.spawn(io, opts);
    };
}

/// lib9 await rounds CPU times to milliseconds.
pub fn waitUsage(io: Io, child: *std.process.Child, times: *[2]u64, round: bool) !std.process.Child.Term {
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
    times.* = .{ 0, 0 };
    switch (@import("builtin").os.tag) {
        .linux, .openbsd, .freebsd, .netbsd, .dragonfly, .macos, .illumos => if (child.resource_usage_statistics.rusage) |ru| {
            times[0] = millis(ru.utime, round);
            times[1] = millis(ru.stime, round);
        },
        .windows => if (retained) {
            var created: win.FILETIME = undefined;
            var exited: win.FILETIME = undefined;
            var kernel: win.FILETIME = undefined;
            var user: win.FILETIME = undefined;
            if (GetProcessTimes(process, &created, &exited, &kernel, &user) != 0) {
                times[0] = cpuMillis(user, round);
                times[1] = cpuMillis(kernel, round);
            }
        },
        else => {},
    }
    return term;
}

const TimedExit = struct {
    term: std.process.Child.Term,
    core: bool = false,

    fn decode(status: u32) TimedExit {
        const term = Io.Threaded.statusToTerm(status);
        return .{ .term = term, .core = term == .signal and status & 0x80 != 0 };
    }
};

// Child.Term discards WCOREDUMP. For the synchronous time command the
// child inherits all three streams, so we can collect its raw wait status
// and final resource usage together without taking over any pipes.
fn waitCommand(io: Io, child: *std.process.Child, times: *[2]u64) !TimedExit {
    const has_wait4 = switch (@import("builtin").os.tag) {
        .linux => @hasField(std.os.linux.SYS, "wait4"),
        .dragonfly, .freebsd, .netbsd, .openbsd, .macos, .illumos => true,
        else => false,
    };
    if (!has_wait4) return .{ .term = try waitUsage(io, child, times, true) };
    std.debug.assert(child.stdin == null and child.stdout == null and child.stderr == null);
    const posix = std.posix;
    var raw: i32 = undefined;
    var ru: posix.rusage = undefined;
    while (true) switch (posix.errno(posix.system.wait4(child.id.?, &raw, 0, &ru))) {
        .SUCCESS => {
            child.id = null;
            times.* = .{ millis(ru.utime, true), millis(ru.stime, true) };
            return TimedExit.decode(@bitCast(raw));
        },
        .INTR => continue,
        .CHILD => {
            child.id = null;
            return error.ChildNotFound;
        },
        else => |err| return posix.unexpectedErrno(err),
    };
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
    var buf: [512]u8 = undefined;
    var stderr = Io.File.stderr().writerStreaming(io, &buf);
    var child = launch(io, alloc, argv) catch |err| {
        const elapsed = start.durationTo(Io.Timestamp.now(io, .awake)).toMilliseconds();
        try stderr.interface.print("time: {s}: {s}\n", .{ args[0], @import("metadata.zig").errorText(err) });
        try report(&stderr.interface, .{ 0, 0, @intCast(@max(0, elapsed)) }, args, .{ .exited = 1 }, false);
        try stderr.interface.flush();
        return 1;
    };
    defer child.kill(io);
    // Install this only after spawn. Ctrl-C should still interrupt the
    // timed command, while the parent waits and reports its status.
    const posix_signals = !windows and std.posix.Sigaction != void;
    var old: if (posix_signals) std.posix.Sigaction else void = undefined;
    if (posix_signals) std.posix.sigaction(.INT, &.{
        .handler = .{ .handler = @ptrFromInt(1) },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    }, &old);
    defer if (posix_signals) std.posix.sigaction(.INT, &old, null);
    const handling = windows and SetConsoleCtrlHandler(consumeInterrupt, 1) != 0;
    defer if (handling) {
        _ = SetConsoleCtrlHandler(consumeInterrupt, 0);
    };
    var times: [3]u64 = @splat(0);
    const result = try waitCommand(io, &child, times[0..2]);
    const elapsed = start.durationTo(Io.Timestamp.now(io, .awake)).toMilliseconds();
    times[2] = @intCast(@max(0, elapsed));
    try report(&stderr.interface, times, args, result.term, result.core);
    try stderr.interface.flush();
    return @intFromBool(!result.term.success());
}

test "time status and argument truncation" {
    var buf: [128]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    try report(&out, .{ 10, 1000, 1003 }, &.{ "cmd", "a", "b", "c", "d", "e" }, .{ .exited = 2 }, false);
    try std.testing.expectEqualStrings("0.010u 1.000s 1.003r \t cmd a b c d ...  # status=2\n", out.buffered());
}

test "Windows CPU counters include high word and truncate sub-millisecond ticks" {
    try std.testing.expectEqual(429497, cpuMillis(.{ .dwHighDateTime = 1, .dwLowDateTime = 2704 }, false));
    try std.testing.expectEqual(0, cpuMillis(.{ .dwHighDateTime = 0, .dwLowDateTime = 9999 }, false));
    try std.testing.expectEqual(0, cpuMillis(.{ .dwHighDateTime = 0, .dwLowDateTime = 4999 }, true));
    try std.testing.expectEqual(1, cpuMillis(.{ .dwHighDateTime = 0, .dwLowDateTime = 5000 }, true));
}

test "time formats a child terminated by SIGPIPE like Plan 9 wait" {
    if (windows) return error.SkipZigTest;
    var buf: [128]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    try report(&out, .{ 0, 0, 1 }, &.{"writer"}, .{ .signal = .PIPE }, false);
    try std.testing.expectEqualStrings("0.000u 0.000s 0.001r \t writer  # status= sys: write on closed pipe\n", out.buffered());
}

test "time distinguishes core dumps from ordinary signals and exit codes" {
    if (windows) return error.SkipZigTest;
    const sig: u32 = @backingInt(std.posix.SIG.ABRT);
    try std.testing.expect(!TimedExit.decode(sig).core);
    try std.testing.expect(!TimedExit.decode(128 << 8).core);
    const result = TimedExit.decode(sig | 0x80);
    var buf: [128]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    try report(&out, .{ 1, 0, 2 }, &.{"child"}, result.term, result.core);
    try std.testing.expectEqualStrings("0.001u 0.000s 0.002r \t child  # status= sys: abort (core dumped)\n", out.buffered());
}

test "time waits for the launched child and releases its process id" {
    if (windows) return error.SkipZigTest;
    const t = std.testing;
    var child = try launch(t.io, t.allocator, &.{ "/bin/sh", "-c", "exit 37" });
    defer child.kill(t.io);
    var times: [2]u64 = undefined;
    const result = try waitCommand(t.io, &child, &times);
    try t.expectEqual(37, result.term.exited);
    try t.expect(!result.core);
    try t.expect(child.id == null);
}
