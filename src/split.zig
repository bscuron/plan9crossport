const std = @import("std");
const Io = std.Io;
const Args = []const [:0]const u8;

fn usage() u8 {
    std.debug.print("usage: split [-n num] [-f stem] [file]\n", .{});
    return 1;
}

fn suffix(index: usize) [2]u8 {
    return .{ 'a' + @as(u8, @intCast(index / 26)), 'a' + @as(u8, @intCast(index % 26)) };
}

pub fn run(io: Io, alloc: std.mem.Allocator, argv: Args, _: *Io.Writer) !u8 {
    var args = argv;
    var stem: []const u8 = "x";
    var lines: u32 = 1000;
    while (args.len != 0 and args[0].len > 1 and args[0][0] == '-') {
        const arg = args[0];
        args = args[1..];
        if (std.mem.eql(u8, arg, "--")) break;
        for (arg[1..], 2..) |flag, next| {
            switch (flag) {
                'x', 'i' => continue,
                'n', 'l', 'f', 's' => {
                    var value: []const u8 = arg[next..];
                    if (value.len == 0) {
                        if (args.len == 0) return usage();
                        value = args[0];
                        args = args[1..];
                    }
                    if (flag == 'f') stem = value;
                    if (flag == 'n' or flag == 'l') lines = @max(1, @import("filesystem.zig").number(value, 10));
                    break;
                },
                else => return usage(),
            }
        }
    }
    if (args.len > 1) return usage();
    const input = if (args.len == 0) Io.File.stdin() else Io.Dir.cwd().openFile(io, args[0], .{}) catch |err| {
        std.debug.print("split: can't open {s}: {s}\n", .{ args[0], @errorName(err) });
        return 1;
    };
    defer if (args.len != 0) input.close(io);
    var inbuf: [8192]u8 = undefined;
    var reader = input.readerStreaming(io, &inbuf);
    var outbuf: [8192]u8 = undefined;
    var output: ?Io.File.Writer = null;
    defer if (output) |writer| writer.file.close(io);
    var index: usize = 0;
    var remaining: u32 = 0;
    while (true) {
        const line = reader.interface.takeDelimiterInclusive('\n') catch |err| switch (err) {
            error.EndOfStream, error.StreamTooLong => break,
            error.ReadFailed => return err,
        };
        if (remaining == 0) {
            if (index < 26 * 26) {
                if (output) |*writer| {
                    try writer.flush();
                    writer.file.close(io);
                    output = null;
                }
                const name = try std.fmt.allocPrint(alloc, "{s}{s}", .{ stem, suffix(index) });
                defer alloc.free(name);
                const file = Io.Dir.cwd().createFile(io, name, .{}) catch |err| {
                    std.debug.print("grep: can't create {s}: {s}\n", .{ name, @errorName(err) });
                    return 1;
                };
                output = file.writerStreaming(io, &outbuf);
            } else if (index == 26 * 26) {
                std.debug.print("split: file {s}zz not split\n", .{stem});
            }
            index += 1;
            remaining = lines;
        }
        try output.?.interface.writeAll(line);
        remaining -= 1;
    }
    // Brdline stops at an incomplete or oversized line. Copy the rest to
    // the last open piece, even when the piece already has its line quota.
    if (output) |*writer| {
        _ = try reader.interface.streamRemaining(&writer.interface);
        try writer.flush();
    }
    return 0;
}

test "split rotates two-letter suffixes" {
    try std.testing.expectEqualStrings("aa", &suffix(0));
    try std.testing.expectEqualStrings("az", &suffix(25));
    try std.testing.expectEqualStrings("ba", &suffix(26));
    try std.testing.expectEqualStrings("zz", &suffix(675));
}
