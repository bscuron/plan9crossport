// cmd/auth/pemencode.c and pemdecode.c wrap arbitrary binary data in
// labeled text sections. Neither command parses the contents of the data.
const std = @import("std");
const Io = std.Io;
const Str = []const u8;

fn usage() u8 {
    // Both programs use the decoder's usage message.
    std.debug.print("auth/pemdecode section [file]\n", .{});
    return 1;
}

fn encode(a: std.mem.Allocator, label: Str, input: Str, out: *Io.Writer) !void {
    // The size passed to enc64 is observable for 1, 2 and 4 byte inputs.
    const buf = try a.alloc(u8, try std.math.mul(usize, input.len, 2));
    defer a.free(buf);
    const n = @import("encoding.zig").enc64(buf, input);
    try out.print("-----BEGIN {s}-----\n", .{label});
    var lines = std.mem.window(u8, buf[0..n], 64, 64);
    while (lines.next()) |line| {
        try out.writeAll(line);
        try out.writeByte('\n');
    }
    try out.print("-----END {s}-----\n", .{label});
}

pub fn run(io: Io, a: std.mem.Allocator, self: Str, encoding: bool, argv: []const [:0]const u8, out: *Io.Writer) !u8 {
    var args = argv;
    if (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        if (!std.mem.eql(u8, args[0], "--")) return usage();
        args = args[1..];
    }
    if (args.len != 1 and args.len != 2) return usage();
    const label = args[0];
    const stdin = args.len == 1 or std.mem.eql(u8, args[1], "/dev/stdin");
    const file = if (stdin) Io.File.stdin() else Io.Dir.cwd().openFile(io, args[1], .{}) catch |err| {
        std.debug.print("{s}: open {s}: {s}\n", .{ self, args[1], @import("metadata.zig").errorText(err) });
        return 1;
    };
    defer if (!stdin) file.close(io);
    var buf: [8192]u8 = undefined;
    var r = file.readerStreaming(io, &buf);
    const input = r.interface.allocRemaining(a, .unlimited) catch |err| {
        std.debug.print("{s}: read: {s}\n", .{ self, @import("metadata.zig").errorText(r.err orelse err) });
        return 1;
    };
    defer a.free(input);
    if (encoding) {
        try encode(a, label, input, out);
    } else {
        const section = @import("libsec.zig").decodepem(a, input, label) catch |err| switch (err) {
            error.BadPem => {
                std.debug.print("{s}: cannot extract section '{s}' from pem\n", .{ self, label });
                return 1;
            },
            else => return err,
        };
        defer a.free(section.pem);
        try out.writeAll(section.pem);
    }
    return 0;
}
