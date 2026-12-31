const std = @import("std");
const Io = std.Io;
const Alloc = std.mem.Allocator;
const Str = []const u8;
const Args = []const [:0]const u8;
const Env = std.process.Environ.Map;

pub fn wmail(io: Io, a: Alloc, env: *const Env, args: Args) !u8 {
    const address: Str = if (args.len == 0) "" else args[0];
    const mailer = env.get("MAILER") orelse "";
    if (mailer.len == 0 or std.mem.eql(u8, mailer, "browser")) {
        const link = try std.fmt.allocPrintSentinel(a, "mailto:{s}", .{address}, 0);
        defer a.free(link);
        return @import("desktop.zig").web(io, a, env, &.{link});
    }
    var argv: std.ArrayList(Str) = .empty;
    defer argv.deinit(a);
    try argv.append(a, "9term");
    var commands = std.mem.tokenizeAny(u8, mailer, " \t\n");
    while (commands.next()) |c| try argv.append(a, c);
    try argv.append(a, address);
    var child = try std.process.spawn(io, .{ .argv = argv.items, .environ_map = env });
    return switch (try child.wait(io)) {
        .exited => |code| code,
        else => 1,
    };
}
// The original unesc filter ignores the charset and transfer encoding
// names. Full MIME decoding is handled separately by the message reader.
fn escapes(input: Str, out: *Io.Writer) !void {
    var i: usize = 0;
    while (i < input.len) {
        const start = std.mem.findPos(u8, input, i, "=?") orelse return out.writeAll(input[i..]);
        try out.writeAll(input[i..start]);
        i = start + 2;
        for (0..2) |_| i = (std.mem.findScalarPos(u8, input, i, '?') orelse return) + 1;
        while (i < input.len and input[i] != '?') : (i += 1) {
            if (input[i] == '=' and input.len - i >= 3) {
                const high = std.fmt.charToDigit(input[i + 1], 16) catch 0;
                const low = std.fmt.charToDigit(input[i + 2], 16) catch 0;
                try out.writeByte((high << 4) | low);
                i += 2;
            } else try out.writeByte(input[i]);
        }
        i += 2;
    }
}
pub fn unesc(io: Io, a: Alloc, out: *Io.Writer) !u8 {
    var buf: [8192]u8 = undefined;
    var r = Io.File.stdin().readerStreaming(io, &buf);
    const data = try r.interface.allocRemaining(a, .unlimited);
    defer a.free(data);
    try escapes(data, out);
    return 0;
}
test "upas/unesc decodes hex escapes and retains spacing" {
    var buf: [128]u8 = undefined;
    var w = Io.Writer.fixed(&buf);
    try escapes("Subject: =?utf-8?Q?Caf=C3=A9_=23?= =?x?B?YQ?=\n", &w);
    try std.testing.expectEqualStrings("Subject: Café_# YQ\n", w.buffered());
}
