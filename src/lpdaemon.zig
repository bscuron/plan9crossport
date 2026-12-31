// One incoming printer connection on stdin/stdout, as provided by a listener.
const std = @import("std");
const Io = std.Io;
const Alloc = std.mem.Allocator;
const Str = []const u8;
const Args = std.ArrayList([:0]const u8);
const Env = std.process.Environ.Map;
const lp = @import("lp.zig");

fn accept(out: *Io.Writer) !void {
    try out.writeByte(0);
    try out.flush();
}
fn receive(a: Alloc, r: *Io.Reader, w: *Io.Writer, size: usize) !Str {
    try accept(w);
    const data = try r.readAllocAll(a, size);
    if (try r.takeByte() != 0) return error.AbortedJob;
    try accept(w);
    return data;
}
fn line(r: *Io.Reader) !Str {
    const value = try r.takeDelimiter('\n') orelse return error.EndOfStream;
    if (value.len == 0 or std.mem.findScalar(u8, value, 0) != null) return error.InvalidRequest;
    return value;
}
fn field(a: Alloc, flag: u8, val: Str) ![:0]const u8 {
    if (val.len == 0 or std.mem.findAny(u8, val, "\x00 \t\n\r") != null) return error.InvalidRequest;
    return a.printSentinel("-{c}{s}", .{ flag, val }, 0);
}
fn runConnection(io: Io, a: Alloc, env: *const Env, r: *Io.Reader, w: *Io.Writer) !u8 {
    const first = try line(r);
    var args: Args = .empty;
    // Budget applies to all data and control records on this connection.
    var budget: usize = 256 * 1024 * 1024;
    if (first[0] > 5) {
        var options = std.mem.tokenizeAny(u8, first, " \t");
        while (options.next()) |opt| {
            if (opt.len < 2 or opt[0] != '-' or opt[1] == '-') return error.InvalidRequest;
            try args.append(a, try a.dupeSentinel(u8, opt, 0));
        }
        const size = try std.fmt.parseInt(usize, try line(r), 10);
        if (size > budget) return error.JobTooLarge;
        const payload = try receive(a, r, w, size);
        return lp.submit(io, a, env, args.items, w, payload);
    }
    var words = std.mem.tokenizeAny(u8, first[1..], " \t");
    try args.append(a, try field(a, 'd', words.next() orelse return error.InvalidPrinter));
    switch (first[0]) {
        1, 3, 4 => {
            try args.append(a, "-q");
            return lp.submit(io, a, env, args.items, w, "");
        },
        5 => {
            try args.append(a, "-k");
            try args.append(a, try field(a, 'u', words.next() orelse return error.MissingJobOwner));
            return lp.submit(io, a, env, args.items, w, words.rest());
        },
        2 => {},
        else => return error.InvalidRequest,
    }
    try accept(w);
    var files: std.ArrayList(Str) = .empty;
    var control: ?Str = null;
    while (try r.takeDelimiter('\n')) |request| {
        if (request.len < 2) return error.InvalidRequest;
        if (request[0] == 1) return 1;
        if (request[0] != 2 and request[0] != 3) return error.InvalidRequest;
        var parts = std.mem.tokenizeAny(u8, request[1..], " \t");
        const size = try std.fmt.parseInt(usize, parts.next() orelse return error.InvalidRequest, 10);
        if (size > budget or files.items.len >= 1024) return error.JobTooLarge;
        budget -= size;
        const payload = try receive(a, r, w, size);
        if (request[0] == 2) {
            if (control != null) return error.InvalidRequest;
            control = payload;
        } else try files.append(a, payload);
    }
    if (files.items.len == 0) return error.MissingJob;
    var lines = std.mem.tokenizeScalar(u8, control orelse return error.MissingControlFile, '\n');
    var host: Str = "nowhere";
    var user: Str = "daemon";
    while (lines.next()) |s| switch (s[0]) {
        'H' => host = s[1..],
        'P' => user = s[1..],
        else => {},
    };
    try args.append(a, try field(a, 'M', host));
    try args.append(a, try field(a, 'u', user));
    for (files.items) |data| {
        const status = try lp.submit(io, a, env, args.items, w, data);
        if (status != 0) return status;
    }
    return 0;
}
pub fn run(io: Io, gpa: Alloc, env: *const Env, out: *Io.Writer) !u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var buf: [8192]u8 = undefined;
    var input = Io.File.stdin().readerStreaming(io, &buf);
    return runConnection(io, arena.allocator(), env, &input.interface, out) catch |err| {
        try out.writeByte(1);
        std.debug.print("lpdaemon: {s}\n", .{@errorName(err)});
        return 1;
    };
}
test "counted job only commits after the sender's status byte" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out = Io.Writer.Allocating.init(a);
    var r = Io.Reader.fixed("abc\x01");
    try std.testing.expectError(error.AbortedJob, receive(a, &r, &out.writer, 3));
    try std.testing.expectEqualStrings("\x00", out.written());
}
