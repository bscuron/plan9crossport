// import(4) starts the remote half with ssh. The two halves exchange an OK
// marker followed by 9P frames. The receiving host posts a local service.
const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const Alloc = std.mem.Allocator;
const Args = []const [:0]const u8;
const Env = std.process.Environ.Map;
const post = @import("post9p.zig");
const Bridge = @import("proxy.zig").Bridge;
const lib = @import("lib9p.zig");
const services = @import("services.zig");
const size = 16 * 1024;

fn quote(out: *Io.Writer, arg: Str) !void {
    try out.writeByte(39);
    var parts = std.mem.splitScalar(u8, arg, 39);
    try out.writeAll(parts.next().?);
    while (parts.next()) |part| {
        try out.writeAll("'\\''");
        try out.writeAll(part);
    }
    try out.writeByte(39);
}

const Options = struct {
    debug: bool = false,
    remote: bool = false,
    exporting: bool = false,
    name: Str = "plumb",
    program: Str = "import",
    namespace: ?Str = null,

    fn command(o: Options, w: *Io.Writer) !void {
        try quote(w, o.program);
        try w.writeAll(" -R");
        if (o.debug) try w.writeAll(" -d");
        if (o.exporting) try w.writeAll(" -x");
        if (o.namespace) |ns| {
            try w.writeAll(" -n ");
            try quote(w, ns);
        }
        try w.writeAll(" -s ");
        try quote(w, o.name);
    }

    fn connect(o: Options, io: Io, a: Alloc, user: Str, env: *const Env, in: *Io.Reader, out: *Io.Writer) !void {
        if (o.remote) {
            try out.writeAll("OK");
            try out.flush();
        } else {
            // Ignore any shell banner preceding the handshake.
            var prev: u8 = 0;
            while (true) {
                const c = try in.takeByte();
                if (prev == 'O' and c == 'K') break;
                prev = c;
            }
        }
        if (o.remote == o.exporting) {
            var b = Bridge{ .io = io, .a = a, .verbose = o.debug, .upstream = .{ .reader = in, .writer = out } };
            try b.negotiate(null);
            try post.serve(io, a, user, env, o.name, &b, Bridge.session);
            return;
        }
        const addr = try services.localAddress(io, a, user, env, if (o.remote) o.namespace else null, o.name);
        defer a.free(addr);
        const stream = try @import("client.zig").dial(io, addr);
        defer stream.close(io);
        var rb: [size]u8 = undefined;
        var wb: [size]u8 = undefined;
        var r = stream.reader(io, &rb);
        var w = stream.writer(io, &wb);
        const Result = union(enum) { requests: anyerror!void, responses: anyerror!void };
        var results: [2]Result = undefined;
        var relay = Io.Select(Result).init(io, &results);
        defer relay.cancelDiscard();
        try relay.concurrent(.requests, copy, .{ in, &w.interface, o.debug });
        try relay.concurrent(.responses, copy, .{ &r.interface, out, o.debug });
        switch (try relay.await()) {
            inline else => |result| return result,
        }
    }
};

fn copy(in: *Io.Reader, out: *Io.Writer, debug: bool) anyerror!void {
    var buf: [size]u8 = undefined;
    while (try lib.receiveFrame(in, &buf)) |frame| {
        if (debug) std.debug.print("import: type {d}, {d} bytes\n", .{ frame[4], frame.len });
        try lib.send(out, frame);
    }
}

pub fn run(io: Io, a: Alloc, user: Str, env: *const Env, argv: Args, out: *Io.Writer) !u8 {
    var args = argv;
    var o = Options{};
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        const arg = args[0];
        args = args[1..];
        if (std.mem.eql(u8, arg, "--")) break;
        for (arg[1..], 2..) |flag, end| switch (flag) {
            'd' => o.debug = true,
            'f' => {},
            'R' => o.remote = true,
            'x' => o.exporting = true,
            'n', 'p', 's' => {
                const v = try services.value(arg[end..], &args);
                switch (flag) {
                    'n' => o.namespace = v,
                    'p' => o.program = v,
                    else => o.name = v,
                }
                break;
            },
            else => return error.Usage,
        };
    }
    if (!post.validName(o.name)) return error.BadServiceName;
    var rb: [size]u8 = undefined;
    if (o.remote) {
        if (args.len != 0) return error.Usage;
        var stdin = Io.File.stdin().readerStreaming(io, &rb);
        try o.connect(io, a, user, env, &stdin.interface, out);
    } else {
        if (args.len != 1 or args[0].len == 0 or args[0][0] == '-' or o.program.len == 0) return error.Usage;
        var command: Io.Writer.Allocating = .init(a);
        defer command.deinit();
        try o.command(&command.writer);
        var child = try std.process.spawn(io, .{ .argv = &.{ "ssh", args[0], command.written() }, .environ_map = env, .stdin = .pipe, .stdout = .pipe });
        defer child.kill(io);
        var wb: [size]u8 = undefined;
        var reader = child.stdout.?.readerStreaming(io, &rb);
        var writer = child.stdin.?.writerStreaming(io, &wb);
        try o.connect(io, a, user, env, &reader.interface, &writer.interface);
    }
    return 0;
}

test "quote the service name and remote namespace for the SSH command" {
    var buf: [256]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    const o = Options{ .program = "/tools/import", .namespace = "/tmp/ns name", .name = "user's service", .exporting = true };
    try o.command(&out);
    try std.testing.expectEqualStrings("'/tools/import' -R -x -n '/tmp/ns name' -s 'user'\\''s service'", out.buffered());
}

test "relay forwards a complete 9P frame and stops at EOF" {
    const frame = "\x07\x00\x00\x00\x6d\x01\x00";
    var in = Io.Reader.fixed(frame);
    var buf: [32]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    try copy(&in, &out, false);
    try std.testing.expectEqualStrings(frame, out.buffered());
}
