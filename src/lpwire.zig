// Line-printer protocols. The Plan 9 service sends command options and a
// counted payload. The BSD service uses separate data and control records.
const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const Args = []const [:0]const u8;
const Alloc = std.mem.Allocator;
fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}
fn field(s: Str) bool {
    return s.len > 0 and std.mem.findAny(u8, s, "\x00 \t\r\n") == null;
}
fn ack(r: *Io.Reader, w: *Io.Writer) !void {
    try w.flush();
    if (try r.takeByte() != 0) return error.PrinterRejectedRequest;
}
fn payload(r: *Io.Reader, w: *Io.Writer, data: Str) !void {
    try ack(r, w);
    try w.writeAll(data);
    try w.writeByte(0);
    try ack(r, w);
}
fn connect(io: Io, address: Str) !Io.net.Stream {
    var tokens = std.mem.splitScalar(u8, address, '!');
    const first = tokens.next().?;
    const host = if (eq(first, "tcp") or eq(first, "net")) tokens.next() orelse return error.InvalidAddress else first;
    const service = tokens.next() orelse "printer";
    if (tokens.next() != null) return error.InvalidAddress;
    const port: u16 = if (eq(service, "printer")) 515 else try std.fmt.parseInt(u16, service, 10);
    const ip = Io.net.IpAddress.parse(host, port) catch {
        const dns = try Io.net.HostName.init(host);
        return dns.connect(io, port, .{ .mode = .stream });
    };
    return ip.connect(io, .{ .mode = .stream });
}
pub const Request = struct {
    options: ?Str = null,
    printer: Str = "",
    origin: Str = "",
    user: Str = "",
    kind: u8 = 'o',
    sequence: u16 = 0,
    query: bool = false,
    kill: ?Str = null,

    fn exchange(req: Request, a: Alloc, r: *Io.Reader, w: *Io.Writer, data: Str, reply: *Io.Writer) !void {
        if (req.options) |line| {
            if (std.mem.findAny(u8, line, "\r\n\x00") != null) return error.InvalidOptions;
            try w.print("{s}\n{d}\n", .{ line, data.len });
            try payload(r, w, data);
        } else {
            if (!field(req.printer)) return error.InvalidPrinter;
            if (req.query) {
                try w.print("\x04{s}\n", .{req.printer});
            } else if (req.kill) |id| {
                if (!field(req.user) or !field(id)) return error.InvalidJob;
                try w.print("\x05{s} {s} {s}\n", .{ req.printer, req.user, id });
            } else {
                if (!field(req.origin) or !field(req.user)) return error.MissingJobOwner;
                const tag = try a.print("A{d:0>3}{s}", .{ req.sequence, req.origin });
                const control = try a.print("H{s}\nP{s}\n{c}df{s}\n", .{ req.origin, req.user, req.kind, tag });
                try w.print("\x02{s}\n", .{req.printer});
                try ack(r, w);
                try w.print("\x03{d} df{s}\n", .{ data.len, tag });
                try payload(r, w, data);
                try w.print("\x02{d} cf{s}\n", .{ control.len, tag });
                try payload(r, w, control);
                return;
            }
            try w.flush();
        }
        _ = try r.streamRemaining(reply);
    }
    pub fn send(req: Request, io: Io, a: Alloc, address: Str, data: Str, reply: *Io.Writer) !void {
        const stream = try connect(io, address);
        defer stream.close(io);
        var rb: [8192]u8 = undefined;
        var wb: [8192]u8 = undefined;
        var r = stream.reader(io, &rb);
        var w = stream.writer(io, &wb);
        try req.exchange(a, &r.interface, &w.interface, data, reply);
    }
};
pub fn run(io: Io, gpa: Alloc, args: Args, bsd: bool, out: *Io.Writer) !u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var buf: [8192]u8 = undefined;
    var stdin = Io.File.stdin().readerStreaming(io, &buf);
    var req: Request = .{};
    if (!bsd) {
        if (args.len != 1) return error.Usage;
        const options = try stdin.interface.takeDelimiter('\n') orelse return error.MissingOptions;
        req.options = try a.dupe(u8, options);
        try req.send(io, a, args[0], try stdin.interface.allocRemaining(a, .unlimited), out);
        return 0;
    }
    var i: usize = 0;
    while (i < args.len and args[i].len > 1 and args[i][0] == '-') {
        const arg = args[i];
        i += 1;
        if (eq(arg, "-D")) continue;
        if (eq(arg, "-q")) {
            req.query = true;
            continue;
        }
        const value: Str = if (arg.len > 2) arg[2..] else blk: {
            if (i == args.len) return error.Usage;
            i += 1;
            break :blk args[i - 1];
        };
        switch (arg[1]) {
            'd' => req.printer = value,
            'H' => req.origin = value,
            'P' => req.user = value,
            'k' => req.kill = value,
            's' => {
                req.sequence = std.fmt.parseInt(u16, value, 10) catch 0;
                if (req.sequence > 999) req.sequence = 0;
            },
            't' => {
                if (value.len != 1 or std.mem.findScalar(u8, "cdfgklnoprtvz", value[0]) == null) return error.Usage;
                req.kind = value[0];
            },
            else => return error.Usage,
        }
    }
    if (i == args.len or i + 2 < args.len or req.printer.len == 0 or (req.kill != null and req.query)) return error.Usage;
    const data: Str = if (req.query or req.kill != null) "" else if (i + 1 < args.len) try Io.Dir.cwd().readFileAlloc(io, args[i + 1], a, .unlimited) else try stdin.interface.allocRemaining(a, .unlimited);
    var errbuf: [4096]u8 = undefined;
    var stderr = Io.File.stderr().writerStreaming(io, &errbuf);
    try req.send(io, a, args[i], data, &stderr.interface);
    try stderr.interface.flush();
    return 0;
}
test "BSD printer data followed by matching control file, Plan 9 counted job" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var wire = Io.Writer.Allocating.init(a);
    var response = Io.Writer.Allocating.init(a);
    var r = Io.Reader.fixed("\x00\x00\x00\x00\x00");
    const req: Request = .{ .printer = "test", .origin = "host", .user = "user", .sequence = 23 };
    try req.exchange(a, &r, &wire.writer, "a\x00b", &response.writer);
    try std.testing.expectEqualStrings("\x02test\n\x033 dfA023host\na\x00b\x00\x0224 cfA023host\nHhost\nPuser\nodfA023host\n\x00", wire.written());
    var data = Io.Writer.Allocating.init(a);
    r = Io.Reader.fixed("\x00\x00ok\n");
    try (Request{ .options = "-dlocal" }).exchange(a, &r, &data.writer, "a\x00b", &response.writer);
    try std.testing.expectEqualStrings("-dlocal\n3\na\x00b\x00", data.written());
    try std.testing.expectEqualStrings("ok\n", response.written());
}
