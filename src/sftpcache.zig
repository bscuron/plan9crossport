// One prompt-driven sftp subprocess shared by successive namespace clients.
const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const Env = std.process.Environ.Map;
const windows = @import("builtin").os.tag == .windows;
const post = @import("post9p.zig");
const prompt = "sftp> ";

fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}

fn response(r: *Io.Reader, buf: *[1000]u8, debug: bool) !Str {
    for (buf, 1..) |*b, n| {
        b.* = try r.takeByte();
        const line = buf[0..n];
        if (b.* == '\n' or (n == prompt.len and eq(line, prompt))) {
            if (debug) std.debug.print("OUT {s}\n", .{std.mem.trimEnd(u8, line, "\n")});
            return line;
        }
    }
    return error.ResponseTooLong;
}

fn pending(file: Io.File) !bool {
    if (windows) {
        const api = struct {
            extern "kernel32" fn PeekNamedPipe(std.os.windows.HANDLE, ?*anyopaque, u32, ?*u32, *u32, ?*u32) callconv(.winapi) i32;
        };
        var n: u32 = 0;
        return api.PeekNamedPipe(file.handle, null, 0, null, &n, null) != 0 and n > 0;
    }
    var fds = [_]std.posix.pollfd{.{ .fd = file.handle, .events = std.posix.POLL.IN, .revents = 0 }};
    return try std.posix.poll(&fds, 0) != 0;
}

// Keep consuming the subprocess reply even if the client has gone away.
// Otherwise the next client's command would see the wrong echo.
fn send(w: *Io.Writer, data: Str) void {
    w.writeAll(data) catch return;
    w.flush() catch {};
}

fn session(io: Io, child: *std.process.Child, r: *Io.Reader, stream: Io.net.Stream, debug: bool) !void {
    var input: [1024]u8 = undefined;
    var output: [1024]u8 = undefined;
    var client = stream.reader(io, &input);
    var writer = stream.writer(io, &output);
    const w = &writer.interface;
    var buf: [1000]u8 = undefined;
    while (true) {
        var cmd: [1002]u8 = undefined;
        cmd[0] = '-';
        var n: usize = 1;
        while (n <= 1000) : (n += 1) {
            cmd[n] = client.interface.takeByte() catch return;
            if (cmd[n] == '\n') break;
        }
        if (n == 1) return;
        if (debug) std.debug.print("CMD {s}\n", .{cmd[1..n]});
        if (eq(cmd[1..n], "DONE")) return send(w, "DONE\n");
        cmd[n] = '\n';
        try child.stdin.?.writeStreamingAll(io, cmd[0 .. n + 1]);
        if (!eq(try response(r, &buf, debug), cmd[0 .. n + 1])) return error.UnexpectedResponse;
        while (true) {
            const line = response(r, &buf, debug) catch |err| {
                if (err == error.EndOfStream) send(w, "!!! unexpected eof\n");
                return err;
            };
            if (eq(line, prompt)) break;
            const end = std.mem.trimEnd(u8, line, " \t\r\n").len;
            buf[end] = '\n';
            send(w, buf[0 .. end + 1]);
        }
        // sftp and ssh share stderr. Forward its bytes only at the prompt.
        const errors = child.stderr.?;
        var first = true;
        while (try pending(errors)) {
            const count = errors.readStreaming(io, &.{buf[0..100]}) catch |err| switch (err) {
                error.EndOfStream => break,
                else => return err,
            };
            if (count == 0) break;
            if (debug) {
                if (first) std.debug.print("OUT errors:\n", .{});
                std.debug.print("{s}", .{buf[0..count]});
            }
            first = false;
            send(w, buf[0..count]);
        }
    }
}

fn serve(io: Io, a: std.mem.Allocator, env: *const Env, user: Str, system: Str, debug: bool) !void {
    var child = try std.process.spawn(io, .{
        .argv = &.{ "sftp", "-b", if (windows) "-" else "/dev/stdin", system },
        .environ_map = env,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    defer child.kill(io);
    var rb: [8192]u8 = undefined;
    var reader = child.stdout.?.readerStreaming(io, &rb);
    var buf: [1000]u8 = undefined;
    while (!eq(try response(&reader.interface, &buf, debug), prompt)) {}
    const name = try std.fmt.allocPrint(a, "{s}.sftp", .{system});
    defer a.free(name);
    var service = try post.listenSocket(io, a, user, env, name);
    defer service.deinit(io);
    try Io.File.stdout().writeStreamingAll(io, "1");
    Io.File.stdout().close(io);
    while (true) {
        const stream = try service.listener.accept(io);
        defer stream.close(io);
        try session(io, &child, &reader.interface, stream, debug);
    }
}

fn usage() u8 {
    std.debug.print("usage: sftpcache system\n", .{});
    return 1;
}

pub fn run(io: Io, a: std.mem.Allocator, env: *const Env, user: Str, self: Str, direct: bool, argv: []const [:0]const u8) !u8 {
    var args = argv;
    const worker = args.len > 0 and eq(args[0], "--serve");
    if (worker) args = args[1..];
    var debug = false;
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        const arg = args[0];
        args = args[1..];
        if (eq(arg, "--")) break;
        for (arg[1..]) |flag| switch (flag) {
            'D' => debug = true,
            else => return usage(),
        };
    }
    if (args.len != 1 or !post.validName(args[0]) or args[0][0] == '-') return usage();
    if (worker) {
        serve(io, a, env, user, args[0], debug) catch |err| {
            const message = switch (err) {
                error.EndOfStream => "unexpected eof",
                error.UnexpectedResponse => "unexpected response",
                error.ResponseTooLong => "response too long",
                else => @errorName(err),
            };
            std.debug.print("sftpcache: {s}\n", .{message});
            return 1;
        };
        unreachable;
    }
    const flags: Str = if (debug) "-D" else "--";
    const command: []const Str = if (direct) &.{ self, "--serve", flags, args[0] } else &.{ self, "sftpcache", "--serve", flags, args[0] };
    var child = try std.process.spawn(io, .{
        .argv = command,
        .environ_map = env,
        .stdin = .ignore,
        .stdout = .pipe,
        .pgid = if (windows) null else 0,
        .create_no_window = true,
    });
    var ready: [1]u8 = undefined;
    if ((child.stdout.?.readStreaming(io, &.{&ready}) catch 0) != 1 or ready[0] != '1') {
        _ = try child.wait(io);
        return 1;
    }
    child.stdout.?.close(io);
    if (windows) {
        std.os.windows.CloseHandle(child.thread_handle);
        std.os.windows.CloseHandle(child.id.?);
    }
    return 0;
}

test "response separates prompts from lines and limits their length" {
    var buf: [1000]u8 = undefined;
    var r = Io.Reader.fixed("banner\nsftp> -ls\nsftp> ");
    for ([_]Str{ "banner\n", prompt, "-ls\n", prompt }) |want| try std.testing.expectEqualStrings(want, try response(&r, &buf, false));
    try std.testing.expectError(error.EndOfStream, response(&r, &buf, false));
    r = Io.Reader.fixed(&@as([1000]u8, @splat(120)));
    try std.testing.expectError(error.ResponseTooLong, response(&r, &buf, false));
}
