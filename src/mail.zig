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

const mailbox = @import("mailbox.zig");
pub fn load(io: Io, a: Alloc, env: *const Env, path: Str) !Str {
    if (std.mem.eql(u8, path, "-")) {
        var buf: [8192]u8 = undefined;
        var r = Io.File.stdin().readerStreaming(io, &buf);
        return r.interface.allocRemaining(a, .unlimited);
    }
    if (Io.Dir.cwd().statFile(io, path, .{})) |stat| {
        const file = if (stat.kind == .directory) try std.fs.path.join(a, &.{ path, "rawunix" }) else path;
        return Io.Dir.cwd().readFileAlloc(io, file, a, .unlimited);
    } else |err| if (err != error.FileNotFound or std.fs.path.isAbsolute(path)) return err;
    var data = Io.Writer.Allocating.init(a);
    const remote = try std.fmt.allocPrintSentinel(a, "{s}/rawunix", .{path}, 0);
    const status = try @import("client.zig").run(io, a, env.get("USER") orelse env.get("USERNAME") orelse "none", env.get("NAMESPACE"), env.get("DISPLAY"), &.{ "read", "--", remote }, &data.writer);
    if (status != 0) return error.FileNotFound;
    return data.written();
}
pub fn msgcat(io: Io, gpa: Alloc, env: *const Env, args: Args, out: *Io.Writer) !u8 {
    if (args.len == 0) {
        try out.writeAll("usage: msgcat mail/mbox/msgn\n");
        return 1;
    }
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const raw = load(io, a, env, args[0]) catch {
        try out.print("no such message {s}\n", .{args[0]});
        return 2;
    };
    const msg = try mailbox.Message.parse(a, raw, 0);
    try out.writeAll(msg.unixheader);
    try out.writeAll(try mailbox.words(a, msg.header));
    try out.writeByte('\n');
    try msg.text(out);
    try out.writeByte('\n');
    return 0;
}
