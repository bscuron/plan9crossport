// Local UDP transport for the read-only diskfs NFS server.
const std = @import("std");
const Io = std.Io;
const net = Io.net;
const Str = []const u8;
const disk = @import("diskfs.zig");
const nfs = @import("nfs3.zig");

pub const Options = struct {
    trace: bool = false,
    reject: bool = false,
    local: u2 = 0,
};

fn localAddress(text: Str) !net.IpAddress {
    const address = if (std.mem.startsWith(u8, text, "udp!")) text[4..] else text;
    const split = std.mem.cutScalar(u8, address, '!');
    const host = if (split) |pair| pair[0] else address;
    const port = if (split) |pair| std.fmt.parseInt(u16, pair[1], 10) catch return error.InvalidPort else 2049;
    if (std.mem.eql(u8, host, "::1")) return .{ .ip6 = .loopback(port) };
    for ([_]Str{ "127.0.0.1", "localhost", "*", "" }) |name| if (std.mem.eql(u8, host, name)) return .{ .ip4 = .loopback(port) };
    return error.LocalAddressRequired;
}

pub fn serve(io: Io, fs: anytype, text: Str, options: Options, out: *Io.Writer) !void {
    const address = try localAddress(text);
    if (@hasDecl(@TypeOf(fs.*), "allow")) if (!fs.allow(address == .ip6)) return error.AccessDenied;
    const socket = try address.bind(io, .{ .mode = .dgram });
    defer socket.close(io);
    const root = fs.root();
    const host: Str = if (address == .ip6) "::1" else "127.0.0.1";
    try out.print("vmount0 -h {X} udp!{s}!{d} /mnt\n", .{ root.bytes[0..root.length], host, socket.address.getPort() });
    try out.flush();
    var input: [65536]u8 = undefined;
    var output: [nfs.max_data + 512]u8 = undefined;
    var first: ?u16 = null;
    while (true) {
        const msg = try socket.receive(io, &input);
        const port = msg.from.getPort();
        const local: net.IpAddress = if (address == .ip6) .{ .ip6 = .loopback(port) } else .{ .ip4 = .loopback(port) };
        if (!msg.from.eql(&local)) continue;
        if (@hasDecl(@TypeOf(fs.*), "allow")) if (!fs.allow(address == .ip6)) continue;
        if (first == null) first = port;
        const reject = options.reject or (options.local >= 2 and first.? != port);
        const result = nfs.dispatch(fs, msg.data, &output, reject) catch |err| {
            if (options.trace) std.debug.print("disknfs: {s}\n", .{@errorName(err)});
            continue;
        };
        if (options.trace) std.debug.print("disknfs: {d} bytes in, {d} bytes out\n", .{ msg.data.len, result.len });
        try socket.send(io, &msg.from, result);
    }
}

pub fn run(io: Io, a: std.mem.Allocator, argv: []const [:0]const u8, out: *Io.Writer) !u8 {
    var args = argv;
    var options = Options{};
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        const arg = args[0];
        args = args[1..];
        if (std.mem.eql(u8, arg, "--")) break;
        for (arg[1..]) |flag| switch (flag) {
            'L' => options.local +|= 1,
            'r' => options.reject = true,
            'R', 'T' => options.trace = true,
            else => return error.Usage,
        };
    }
    if (args.len < 1 or args.len > 2) return error.Usage;
    const source = try disk.Disk.open(io, .cwd(), args[0]);
    defer source.close();
    var cache = try disk.Cache.init(a, source, 16384, 256);
    defer cache.deinit();
    var fs = try disk.FileSystem.open(a, cache.disk());
    defer fs.deinit();
    try serve(io, &fs, if (args.len == 2) args[1] else "127.0.0.1", options, out);
    return 0;
}

test "local NFS address syntax" {
    const t = std.testing;
    try t.expectEqual(2049, (try localAddress("localhost")).getPort());
    try t.expectEqual(0, (try localAddress("udp!127.0.0.1!0")).getPort());
    try t.expectEqual(7777, (try localAddress("::1!7777")).getPort());
}
