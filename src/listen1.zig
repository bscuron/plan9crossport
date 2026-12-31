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

fn service(network: Str, name: Str) ?u16 {
    // lib9 tries numeric ports for tcp but only named services for net.
    if (eq(network, "tcp")) {
        const port = @import("strtol.zig").number(name, true);
        if (port.rest.len == 0) return @truncate(port.value);
    }
    const ports = std.StaticStringMap(u16).initComptime(.{
        .{ "9fs", 564 },        .{ "whoami", 565 },    .{ "guard", 566 },     .{ "ticket", 567 },
        .{ "exportfs", 17007 }, .{ "rexexec", 17009 }, .{ "ncpu", 17010 },    .{ "cpu", 17013 },
        .{ "venti", 17034 },    .{ "wiki", 17035 },    .{ "secstore", 5356 }, .{ "dns", 53 },
        .{ "http", 80 },        .{ "https", 443 },     .{ "ssh", 22 },        .{ "smtp", 25 },
        .{ "domain", 53 },
    });
    return ports.get(name);
}

fn resolve(io: Io, host: Str) !Io.net.IpAddress {
    if (eq(host, "*")) return .{ .ip6 = .unspecified(0) };
    if (std.ascii.eqlIgnoreCase(host, "localhost")) return .{ .ip4 = .loopback(0) };
    if (Io.net.IpAddress.parse(host, 0)) |ip| return ip else |_| {}
    const name = try Io.net.HostName.init(host);
    var buf: [16]Io.net.HostName.LookupResult = undefined;
    var queue: Io.Queue(Io.net.HostName.LookupResult) = .init(&buf);
    try name.lookup(io, &queue, .{ .port = 0 });
    var first: ?Io.net.IpAddress = null;
    while (queue.getOne(io)) |result| switch (result) {
        .address => |ip| {
            if (ip == .ip4) return ip;
            if (first == null) first = ip;
        },
        .canonical_name => {},
    } else |err| switch (err) {
        error.Closed => return first orelse error.NoAddressReturned,
        else => return err,
    }
}

fn announce(io: Io, a: std.mem.Allocator, addr: Str) !post.Listener {
    const pair = std.mem.cutScalar(u8, addr, '!') orelse return error.Malformed;
    const net = pair[0];
    const parts = std.mem.cutScalar(u8, pair[1], '!') orelse {
        if (eq(net, "unix") or eq(net, "net")) return .{ .unix = try post.listenPath(io, a, pair[1]) };
        return error.Malformed;
    };
    if (parts[0].len == 0) return error.EmptyHost;
    if (parts[1].len == 0) return error.EmptyPort;
    if (eq(net, "unix")) return .{ .unix = try post.listenPath(io, a, parts[0]) };
    if (!eq(net, "tcp") and !eq(net, "net")) return error.BadNetwork;
    var ip = resolve(io, parts[0]) catch return error.UnknownHost;
    const port = service(net, parts[1]) orelse return error.UnknownService;
    ip.setPort(port);
    return .{ .tcp = try ip.listen(io, .{ .kernel_backlog = 8, .reuse_address = port != 0 }) };
}

fn report(self: Str, addr: Str, err: anyerror) u8 {
    var parts = std.mem.splitScalar(u8, addr, '!');
    const net = parts.next().?;
    const host = parts.next() orelse "";
    const port = parts.rest();
    std.debug.print("{s}: announce {s}: ", .{ self, addr });
    switch (err) {
        error.UnknownHost => std.debug.print("unknown host {s}\n", .{host}),
        error.UnknownService => std.debug.print("unknown service {s}!*!{s}\n", .{ net, port }),
        error.BadNetwork => std.debug.print("bad network {s}\n", .{addr}),
        else => std.debug.print("{s}\n", .{switch (err) {
            error.Malformed => "malformed address",
            error.EmptyHost => "malformed address (empty host)",
            error.EmptyPort => "malformed address (empty port)",
            error.NameTooLong => "unix socket name too long",
            error.AddressInUse => "Address already in use",
            error.AddressNotAvailable => "Can't assign requested address",
            else => @import("metadata.zig").errorText(err),
        }}),
    }
    return 1;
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
    var listener = announce(io, a, addr) catch |err| return report(self, addr, err);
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

test "listen1 addresses and service numbers" {
    const t = std.testing;
    try t.expectEqual(@as(?u16, 564), service("net", "9fs"));
    try t.expectEqual(@as(?u16, null), service("net", "564"));
    try t.expectEqual(@as(?u16, 80), service("tcp", "0120"));
    try t.expectEqual(@as(?u16, 80), service("tcp", "0x50"));
    try t.expectError(error.EmptyHost, announce(t.io, t.allocator, "tcp!!80"));
    try t.expectError(error.EmptyPort, announce(t.io, t.allocator, "tcp!localhost!"));
    try t.expectError(error.Malformed, announce(t.io, t.allocator, "tcp!80"));
}
