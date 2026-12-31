const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const post = @import("post9p.zig");
const windows = @import("builtin").os.tag == .windows;

fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}

fn usage() u8 {
    std.debug.print("usage: listen1 [-v] address cmd args...\n", .{});
    return 1;
}

const dial = @import("dialparse.zig");

fn announce(io: Io, a: std.mem.Allocator, addr: Str) !post.Listener {
    return switch (try dial.parse(io, addr)) {
        .unix => |path| .{ .unix = try post.listenPath(io, a, path) },
        .tcp => |ip| .{ .tcp = try ip.listen(io, .{ .kernel_backlog = 8, .reuse_address = ip.getPort() != 0 }) },
        .udp => error.UnsupportedSocketType,
    };
}

fn reap(io: Io, process: std.process.Child) Io.Cancelable!void {
    var child = process;
    defer child.kill(io);
    _ = child.wait(io) catch return;
}

pub fn run(io: Io, a: std.mem.Allocator, env: *const std.process.Environ.Map, self: Str, argv: []const [:0]const u8, out: *Io.Writer) !u8 {
    var args = argv;
    var verbose = false;
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        const arg = args[0];
        args = args[1..];
        if (eq(arg, "--")) break;
        for (arg[1..]) |flag| switch (flag) {
            'v' => verbose = true,
            't' => {}, // Accepted but unused by plan9port.
            else => return usage(),
        };
    }
    if (args.len < 2) return usage();
    if (verbose) {
        try out.writeAll("listen started\n");
        try out.flush();
    }
    const addr = args[0];
    var listener = announce(io, a, addr) catch |err| {
        std.debug.print("{s}: announce {s}: ", .{ self, addr });
        dial.report(addr, err);
        return 1;
    };
    defer listener.deinit(io);
    const server = switch (listener) {
        .unix => |*s| &s.listener,
        .tcp => |*s| s,
    };
    var children: Io.Group = .init;
    defer children.cancel(io);
    while (true) {
        const stream = server.accept(io) catch |err| {
            std.debug.print("{s}: listen {s}: {s}\n", .{ self, addr, @import("metadata.zig").errorText(err) });
            return 1;
        };
        defer stream.close(io);
        // lib9 names the accepted descriptor /dev/fd/N. It has no remote file.
        if (verbose) {
            const fd = if (windows) @intFromPtr(stream.socket.handle) else stream.socket.handle;
            try out.print("incoming call for {s} from  in /dev/fd/{d}\n", .{ addr, fd });
            try out.flush();
        }
        const channel: std.process.SpawnOptions.StdIo = .{ .file = .{ .handle = stream.socket.handle, .flags = .{ .nonblocking = false } } };
        var child = std.process.spawn(io, .{
            .argv = args[1..],
            .environ_map = env,
            .stdin = channel,
            .stdout = channel,
            .stderr = channel,
            .pgid = if (windows) null else 0,
        }) catch |err| {
            var buf: [256]u8 = undefined;
            var w = stream.writer(io, &buf);
            w.interface.print("exec: {s}", .{@import("metadata.zig").errorText(err)}) catch continue;
            w.interface.flush() catch {};
            continue;
        };
        children.concurrent(io, reap, .{ io, child }) catch child.kill(io);
    }
}
