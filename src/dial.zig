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
fn address(a: std.mem.Allocator, value: Str) !Str {
    if (std.mem.startsWith(u8, value, "/")) return std.mem.concat(a, u8, &.{ "unix!", value });
    if (std.mem.startsWith(u8, value, "unix!")) return value;
    const text = if (std.mem.startsWith(u8, value, "net!")) value[4..] else value;
    const pair = std.mem.cutScalarLast(u8, text, '!') orelse return error.InvalidAddress;
    if (pair[0].len == 0 or pair[1].len == 0) return error.InvalidAddress;
    for ([_]struct { Str, Str }{ .{ "http", "80" }, .{ "https", "443" }, .{ "ssh", "22" }, .{ "smtp", "25" }, .{ "domain", "53" }, .{ "whois", "43" }, .{ "gopher", "70" }, .{ "finger", "79" }, .{ "imap", "143" }, .{ "imaps", "993" } }) |item| {
        if (std.mem.eql(u8, pair[1], item[0])) return std.mem.concat(a, u8, &.{ pair[0], "!", item[1] });
    }
    return text;
}
fn usage() u8 {
    std.debug.print("usage: dial [-e] addr\n", .{});
    return 1;
}
pub fn run(io: Io, gpa: std.mem.Allocator, argv: []const [:0]const u8, out: *Io.Writer) !u8 {
    var args = argv;
    var wait = false;
    while (args.len > 0 and std.mem.startsWith(u8, args[0], "-")) {
        const arg = args[0];
        args = args[1..];
        if (std.mem.eql(u8, arg, "--")) break;
        for (arg[1..]) |flag| if (flag == 'e') {
            wait = true;
        } else return usage();
    }
    if (args.len != 1) return usage();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const endpoint = try address(arena.allocator(), args[0]);
    const stream = @import("client.zig").dial(io, endpoint) catch |err| {
        std.debug.print("dial: dial: {s}\n", .{@import("metadata.zig").errorText(err)});
        return 1;
    };
    defer stream.close(io);
    var buf: [8192]u8 = undefined;
    var in = Io.File.stdin().readerStreaming(io, &buf);
    try relay(io, stream, &in.interface, out, wait);
    return 0;
}
test "dial translates net and Unix forms without changing numeric services" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectEqualStrings("localhost!80", try address(a, "net!localhost!http"));
    try t.expectEqualStrings("tcp!::1!99", try address(a, "tcp!::1!99"));
    try t.expectEqualStrings("unix!/tmp/service", try address(a, "/tmp/service"));
}
