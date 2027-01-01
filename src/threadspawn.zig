// libthread/exec.c and wait.c. Each instance owns a set of child processes.
// Choose a wait interface when initializing it, before the first child exits.
const std = @import("std");
const Io = std.Io;
const thread = @import("thread.zig");
const timing = @import("time.zig");
const windows = @import("builtin").os.tag == .windows;
const Processes = @This();
const Str = []const u8;
const Channel = thread.Channel(Waitmsg);
const Mode = enum { by_pid, channel };
const Pending = struct {
    pid: u32,
    result: ?anyerror!Waitmsg = null,
    next: ?*Pending,
};

pub const Waitmsg = struct {
    pid: u32,
    time: [3]u64 = @splat(0),
    text: [96]u8 = @splat(0),

    pub fn msg(w: *const Waitmsg) Str {
        return std.mem.sliceTo(&w.text, 0);
    }

    /// Format the lib9 await record, including the trailing NUL in storage.
    /// As in strecpy, a short buffer receives a terminated prefix.
    pub fn awaitRecord(w: *const Waitmsg, buf: []u8) Str {
        if (buf.len == 0) return buf;
        var tmp: [192]u8 = undefined;
        const text = w.msg();
        const quote: Str = if (text.len == 0 or std.mem.startsWith(u8, text, "signal: ")) "'" else "";
        const record = std.fmt.bufPrint(&tmp, "{d} {d} {d} {d} {s}{s}{s}", .{
            w.pid, w.time[0], w.time[1], w.time[2], quote, text, quote,
        }) catch unreachable;
        const n = @min(buf.len - 1, record.len);
        @memcpy(buf[0..n], record[0..n]);
        buf[n] = 0;
        return buf[0..n];
    }

    fn status(w: *Waitmsg, term: std.process.Child.Term) void {
        switch (term) {
            .exited => |n| if (n != 0) {
                _ = std.fmt.bufPrint(&w.text, "{d}", .{n}) catch unreachable;
            },
            .signal => |sig| if (!windows) {
                var buf: [32]u8 = undefined;
                const name = timing.signalName(sig) orelse (std.fmt.bufPrint(&buf, "sys: signal {d}", .{@backingInt(sig)}) catch unreachable);
                _ = std.fmt.bufPrint(&w.text, "signal: {s}", .{name}) catch unreachable;
            } else {
                w.text[0] = '1';
            },
            else => w.text[0] = '1',
        }
    }
};

io: Io,
allocator: std.mem.Allocator,
mode: Mode,
jobs: Io.Group = .init,
lock: Io.Mutex = .init,
changed: Io.Condition = .init,
pending: ?*Pending = null,
messages: [4]Waitmsg = undefined,
channel: Channel = undefined,

/// Keep the instance and its channel domain at stable addresses until deinit.
pub fn init(p: *Processes, domain: *thread.Domain, allocator: std.mem.Allocator, mode: Mode) void {
    p.* = .{ .io = domain.io, .allocator = allocator, .mode = mode };
    p.channel = Channel.init(domain, &p.messages);
    p.channel.name = "threadwaitchan";
}

/// Finish all calls before deinit. Outstanding reapers are canceled and
/// remaining child handles closed. Wait explicitly to guarantee completion.
pub fn deinit(p: *Processes) void {
    p.jobs.cancel(p.io);
    while (p.pending) |node| {
        p.pending = node.next;
        p.allocator.destroy(node);
    }
    p.* = undefined;
}

pub fn threadwaitchan(p: *Processes) !*Channel {
    if (p.mode != .channel) return error.WrongWaitMode;
    return &p.channel;
}

fn wait(io: Io, pid: u32, child: *std.process.Child) !Waitmsg {
    var result = Waitmsg{ .pid = pid };
    result.status(try timing.waitUsage(io, child, result.time[0..2], true));
    result.time[2] = result.time[0] + result.time[1];
    return result;
}

fn reap(p: *Processes, pid: u32, process: std.process.Child, pending: ?*Pending) Io.Cancelable!void {
    var child = process;
    defer child.kill(p.io);
    const result = wait(p.io, pid, &child);
    if (pending) |node| {
        p.lock.lockUncancelable(p.io);
        defer p.lock.unlock(p.io);
        node.result = result;
        p.changed.broadcast(p.io);
    } else {
        const message = result catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => blk: {
                var failed = Waitmsg{ .pid = pid };
                failed.text[0] = '1';
                break :blk failed;
            },
        };
        p.channel.send(message) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => unreachable,
        };
    }
}

extern "kernel32" fn GetProcessId(handle: std.os.windows.HANDLE) callconv(.winapi) u32;

/// Pass null to inherit a stream. On success each supplied file is
/// consumed once, even when stdout and stderr refer to the same handle.
pub fn threadspawn(p: *Processes, files: [3]?Io.File, argv: []const Str) !u32 {
    return p.threadspawnd(files, argv, null);
}

/// Use as the last operation in a task (return p.threadexec(...)).
/// A successful spawn transfers file ownership before notifying the caller.
pub fn threadexec(p: *Processes, notify: ?*thread.Channel(u32), files: [3]?Io.File, argv: []const Str) !void {
    const result = p.threadspawn(files, argv);
    if (notify) |c| {
        const previous = p.io.swapCancelProtection(.blocked);
        defer _ = p.io.swapCancelProtection(previous);
        try c.send(result catch std.math.maxInt(u32));
    }
    _ = try result;
}

pub fn threadspawnd(p: *Processes, files: [3]?Io.File, argv: []const Str, dir: ?Str) !u32 {
    if (argv.len == 0) return error.MissingCommand;
    const pending = if (p.mode == .by_pid) try p.allocator.create(Pending) else null;
    errdefer if (pending) |node| p.allocator.destroy(node);
    var opts = std.process.SpawnOptions{ .argv = argv, .request_resource_usage_statistics = !windows };
    var tty = false;
    const stdio = [_]*std.process.SpawnOptions.StdIo{ &opts.stdin, &opts.stdout, &opts.stderr };
    for (files, stdio, [_]Io.File{ .stdin(), .stdout(), .stderr() }) |file, slot, inherited| {
        if (file) |f| slot.* = .{ .file = f };
        if (!windows and try (file orelse inherited).isTty(p.io)) tty = true;
    }
    if (!windows and !tty) opts.pgid = 0;
    // The reference ignores a failed chdir.
    const cwd = if (dir) |path| Io.Dir.cwd().openDir(p.io, path, .{}) catch |err| switch (err) {
        error.Canceled => return err,
        else => null,
    } else null;
    defer if (cwd) |d| d.close(p.io);
    if (cwd) |d| opts.cwd = .{ .dir = d };
    var child = if (windows and (files[0] != null or files[1] != null or files[2] != null))
        try @import("conpty.zig").spawnRedirected(p.allocator, argv, files, if (cwd != null) dir else null)
    else
        try std.process.spawn(p.io, opts);
    errdefer child.kill(p.io);
    const pid: u32 = if (windows) GetProcessId(child.id.?) else @intCast(child.id.?);
    if (pid == 0) return error.InvalidProcessId;
    if (pending) |node| {
        p.lock.lockUncancelable(p.io);
        defer p.lock.unlock(p.io);
        node.* = .{ .pid = pid, .next = p.pending };
        try p.jobs.concurrent(p.io, reap, .{ p, pid, child, node });
        p.pending = node;
    } else try p.jobs.concurrent(p.io, reap, .{ p, pid, child, null });
    outer: for (files, 0..) |file, i| {
        const f = file orelse continue;
        for (files[0..i]) |prior| if (prior != null and prior.?.handle == f.handle) continue :outer;
        f.close(p.io);
    }
    return pid;
}

/// C's procwait keeps completed replies until their matching pid is requested.
pub fn procwait(p: *Processes, pid: u32) !Waitmsg {
    if (p.mode != .by_pid) return error.WrongWaitMode;
    try p.lock.lock(p.io);
    defer p.lock.unlock(p.io);
    while (true) {
        var link = &p.pending;
        while (link.*) |node| : (link = &node.next) {
            if (node.pid != pid) continue;
            if (node.result) |result| {
                link.* = node.next;
                p.allocator.destroy(node);
                return result;
            }
            try p.changed.wait(p.io, &p.lock);
            break;
        } else return error.UnknownProcess;
    }
}

const t = std.testing;
const inherit = [3]?Io.File{ null, null, null };
const ok: []const Str = if (windows) &.{ "cmd.exe", "/d", "/c", "exit 0" } else &.{ "/bin/sh", "-c", "exit 0" };
const bad: []const Str = if (windows) &.{ "cmd.exe", "/d", "/c", "exit 7" } else &.{ "/bin/sh", "-c", "exit 7" };

test "threadspawn procwait selects a pid once, independently of completion order" {
    var domain = thread.Domain{ .io = t.io };
    var p: Processes = undefined;
    p.init(&domain, t.allocator, .by_pid);
    defer p.deinit();
    try t.expectError(error.WrongWaitMode, p.threadwaitchan());
    const first = try p.threadspawn(inherit, bad);
    const second = try p.threadspawnd(inherit, ok, "missing-p9-child-directory");
    const w2 = try p.procwait(second);
    try t.expectEqual(second, w2.pid);
    try t.expectEqualStrings("", w2.msg());
    const w1 = try p.procwait(first);
    try t.expectEqual(first, w1.pid);
    try t.expectEqualStrings("7", w1.msg());
    try t.expectEqual(w1.time[0] + w1.time[1], w1.time[2]);
    try t.expectError(error.UnknownProcess, p.procwait(first));
}

test "threadspawn preserves files on failure, shares output and applies a child directory" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var domain = thread.Domain{ .io = t.io };
    var p: Processes = undefined;
    p.init(&domain, t.allocator, .by_pid);
    defer p.deinit();
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try std.fs.path.join(t.allocator, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path });
    defer t.allocator.free(path);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "input", .data = "local" });
    const f = try tmp.dir.createFile(t.io, "output", .{});
    const files = [3]?Io.File{ null, f, f };
    if (p.threadspawn(files, &.{"no-such-plan9-executable-abcdefgh"})) |_| return error.UnexpectedSuccess else |_| {}
    try f.writeStreamingAll(t.io, "start ");
    const args: []const Str = if (windows) &.{ "cmd.exe", "/d", "/c", "type input" } else &.{ "/bin/sh", "-c", "cat input; printf ' err' >&2" };
    const pid = try p.threadspawnd(files, args, path);
    const w = try p.procwait(pid);
    try t.expectEqualStrings("", w.msg());
    try t.expectEqualStrings(if (windows) "start local" else "start local err", try tmp.dir.readFile(t.io, "output", &buf));
}

test "threadspawn exit channel queues four messages and delivers remaining replies" {
    var domain = thread.Domain{ .io = t.io };
    var p: Processes = undefined;
    p.init(&domain, t.allocator, .channel);
    defer p.deinit();
    const c = try p.threadwaitchan();
    var ids: [6]u32 = undefined;
    for (&ids, 0..) |*id, i| id.* = try p.threadspawn(inherit, if (i % 2 == 0) ok else bad);
    try t.expectError(error.WrongWaitMode, p.procwait(ids[0]));
    for (0..ids.len) |_| {
        const w = try c.recv();
        const i = std.mem.findScalar(u32, &ids, w.pid) orelse return error.InvalidProcessId;
        try t.expectEqualStrings(if (i % 2 == 0) "" else "7", w.msg());
        ids[i] = 0;
    }
    var extra: Waitmsg = undefined;
    try t.expect(!try c.nbrecv(&extra));
}

test "threadspawn threadexec reports the child id or all ones before returning" {
    var d = thread.Domain{ .io = t.io };
    var p: Processes = undefined;
    p.init(&d, t.allocator, .by_pid);
    defer p.deinit();
    var c = thread.Channel(u32).init(&d, &.{});
    var task = try t.io.concurrent(threadexec, .{ &p, &c, inherit, bad });
    const pid = try c.recv();
    try task.await(t.io);
    const w = try p.procwait(pid);
    try t.expectEqualStrings("7", w.msg());
    var failed = try t.io.concurrent(threadexec, .{ &p, &c, inherit, &.{"no-such-plan9-executable-abcdefgh"} });
    const invalid = try c.recv();
    if (failed.await(t.io)) |_| return error.UnexpectedSuccess else |_| {}
    try t.expectEqual(std.math.maxInt(u32), invalid);
}

test "threadspawn reports Plan 9 signal text" {
    if (windows) return error.SkipZigTest;
    var d = thread.Domain{ .io = t.io };
    var p: Processes = undefined;
    p.init(&d, t.allocator, .by_pid);
    defer p.deinit();
    const pid = try p.threadspawn(inherit, &.{ "/bin/sh", "-c", "kill -TERM $$" });
    const w = try p.procwait(pid);
    try t.expectEqualStrings("signal: kill", w.msg());
}

test "threadspawn shares a duplex pipe across all standard streams and releases it on exit" {
    const fileio = @import("fileio.zig");
    var d = thread.Domain{ .io = t.io };
    var p: Processes = undefined;
    p.init(&d, t.allocator, .by_pid);
    defer p.deinit();
    const ends = try fileio.p9pipe();
    defer ends[0].close(t.io);
    const args: []const Str = if (windows) &.{ "cmd.exe", "/d", "/c", "echo reply" } else &.{ "/bin/sh", "-c", "echo reply" };
    const pid = p.threadspawn(.{ ends[1], ends[1], ends[1] }, args) catch |err| {
        ends[1].close(t.io);
        return err;
    };
    const w = try p.procwait(pid);
    try t.expectEqualStrings("", w.msg());
    var buf: [32]u8 = undefined;
    const n = try fileio.readn(t.io, ends[0], &buf);
    try t.expectEqualStrings(if (windows) "reply\r\n" else "reply\n", buf[0..n]);
}

test "threadspawn lib9 await records quote success and signal text only" {
    var msg = Waitmsg{ .pid = 42, .time = .{ 12, 3, 15 } };
    var buf: [128]u8 = undefined;
    try t.expectEqualStrings("42 12 3 15 ''", msg.awaitRecord(&buf));
    msg.status(.{ .exited = 7 });
    try t.expectEqualStrings("42 12 3 15 7", msg.awaitRecord(&buf));
    try t.expectEqualStrings("42 1", msg.awaitRecord(buf[0..5]));
    try t.expectEqual(0, buf[4]);
    try t.expectEqualStrings("", msg.awaitRecord(buf[0..0]));
    if (!windows) {
        msg.status(.{ .signal = .TERM });
        try t.expectEqualStrings("42 12 3 15 'signal: kill'", msg.awaitRecord(&buf));
    }
}
