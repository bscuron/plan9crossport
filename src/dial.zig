const std = @import("std");
const Io = std.Io;
const Str = []const u8;

fn copy(in: *Io.Reader, out: *Io.Writer) anyerror!void {
    while (true) {
        const data = in.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => return,
            else => return err,
        };
        try out.writeAll(data);
        try out.flush();
        in.toss(data.len);
    }
}

pub fn relay(io: Io, stream: Io.net.Stream, input: *Io.Reader, output: *Io.Writer, wait: bool) !void {
    var rb: [8192]u8 = undefined;
    var wb: [8192]u8 = undefined;
    var r = stream.reader(io, &rb);
    var w = stream.writer(io, &wb);
    const Result = union(enum) { local: anyerror!void, remote: anyerror!void };
    var storage: [2]Result = undefined;
    var group = Io.Select(Result).init(io, &storage);
    defer group.cancelDiscard();
    try group.concurrent(.local, copy, .{ input, &w.interface });
    try group.concurrent(.remote, copy, .{ &r.interface, output });
    while (true) switch (try group.await()) {
        .remote => |result| return result,
        .local => |result| {
            try result;
            if (!wait) return;
        },
    };
}

const dial = @import("dialparse.zig");

fn connect(io: Io, endpoint: dial.Address) !Io.net.Stream {
    switch (endpoint) {
        .unix => |path| {
            const socket = try Io.net.UnixAddress.init(path);
            return socket.connect(io);
        },
        .tcp, .udp => |ip| {
            const wildcard = switch (ip) {
                inline else => |value| std.mem.allEqual(u8, &value.bytes, 0),
            };
            if (wildcard) return error.InvalidDialAddress;
            return ip.connect(io, .{ .mode = if (endpoint == .udp) .dgram else .stream });
        },
    }
}

fn usage() u8 {
    std.debug.print("usage: dial [-e] addr\n", .{});
    return 1;
}
pub fn run(io: Io, self: Str, argv: []const [:0]const u8, out: *Io.Writer) !u8 {
    var args = argv;
    var wait = false;
    while (args.len > 0 and args[0].len > 1 and std.mem.startsWith(u8, args[0], "-")) {
        const arg = args[0];
        args = args[1..];
        if (std.mem.eql(u8, arg, "--")) break;
        for (arg[1..]) |flag| if (flag == 'e') {
            wait = true;
        } else return usage();
    }
    if (args.len != 1) return usage();
    const endpoint = dial.parse(io, args[0]) catch |err| {
        std.debug.print("{s}: dial: ", .{self});
        dial.report(args[0], err);
        return 1;
    };
    const stream = connect(io, endpoint) catch |err| {
        std.debug.print("{s}: dial: ", .{self});
        if (endpoint == .unix) std.debug.print("connect {s}: ", .{endpoint.unix});
        dial.report(args[0], err);
        return 1;
    };
    defer stream.close(io);
    var buf: [8192]u8 = undefined;
    var in = Io.File.stdin().readerStreaming(io, &buf);
    try relay(io, stream, &in.interface, out, wait);
    return 0;
}
