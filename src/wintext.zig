const std = @import("std");
const Io = std.Io;
const Str = []const u8;
pub fn run(io: Io, a: std.mem.Allocator, user: Str, env: *const std.process.Environ.Map, out: *Io.Writer) !u8 {
    const id = env.get("winid") orelse "";
    if (id.len != 0 and std.ascii.isDigit(id[0])) {
        const name = try std.fmt.allocPrintSentinel(a, "acme/{s}/body", .{id}, 0);
        defer a.free(name);
        _ = try @import("client.zig").run(io, a, user, env.get("NAMESPACE"), env.get("DISPLAY"), &.{ "read", name }, out);
        return 0;
    }
    const address = env.get("text9term") orelse "";
    if (std.mem.startsWith(u8, address, "unix!")) {
        const endpoint = try Io.net.UnixAddress.init(address[5..]);
        const stream = try endpoint.connect(io);
        defer stream.close(io);
        var buf: [8192]u8 = undefined;
        var reader = stream.reader(io, &buf);
        _ = try reader.interface.streamRemaining(out);
        return 0;
    }
    const tmux: Str = env.get("TMUX") orelse "";
    if (tmux.len > 0) {
        const result = try std.process.run(a, io, .{ .argv = &.{ "tmux", "capture-pane", "-p" }, .environ_map = env });
        defer a.free(result.stdout);
        defer a.free(result.stderr);
        try out.writeAll(result.stdout);
        if (result.stderr.len != 0) try Io.File.stderr().writeStreamingAll(io, result.stderr);
        return 0;
    }
    try out.writeAll("no running window found\n");
    return 1;
}

fn prompted(line: Str) ?Str {
    const space = std.mem.indexOfAny(u8, line, " \t") orelse return null;
    if (space == 0 or std.mem.indexOfScalar(u8, "%;$#", line[space - 1]) == null) return null;
    const cmd = std.mem.trimStart(u8, line[space..], " \t");
    if (cmd.len != 0 and cmd[0] != '"') return cmd;
    // In quote1 the prompt pattern ends in [ \t]+([^"]). A greedy
    // match can give back one separator for the captured character.
    const end = line.len - cmd.len;
    return if (end > space + 1) line[end - 1 ..] else null;
}

fn history(a: std.mem.Allocator, gpa: std.mem.Allocator, text: Str, args: []const [:0]const u8, out: *Io.Writer) !?Str {
    var pattern = Io.Writer.Allocating.init(a);
    try pattern.writer.writeByte('^');
    for (args, 0..) |arg, i| {
        if (i != 0) try pattern.writer.writeByte(' ');
        try pattern.writer.writeAll(arg);
    }
    var regex = try @import("regexp.zig").compile(gpa, pattern.written(), .{});
    defer regex.deinit();
    var found: std.ArrayList(Str) = .empty;
    var latest: std.StringHashMapUnmanaged(usize) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var last: ?Str = null;
    while (lines.next()) |line| {
        const cmd = prompted(line) orelse continue;
        if (args.len > 0) {
            if (try regex.find(cmd, 0) == null) continue;
            try latest.put(a, cmd, found.items.len);
            try found.append(a, cmd);
        }
        last = cmd;
    }
    if (args.len == 0) {
        if (last) |cmd| try out.print("\t{s}\n", .{cmd});
    } else for (found.items, 0..) |cmd, i| {
        if (latest.get(cmd).? == i) try out.print("\t{s}\n", .{cmd});
    }
    return last;
}
pub fn quote(io: Io, gpa: std.mem.Allocator, user: Str, env: *const std.process.Environ.Map, args: []const [:0]const u8, out: *Io.Writer, execute: bool) !u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var text = Io.Writer.Allocating.init(a);
    const status = try run(io, a, user, env, &text.writer);
    var discard = Io.Writer.Discarding.init(&.{});
    const cmd = try history(a, gpa, text.written(), args, if (execute) &discard.writer else out) orelse {
        if (!execute and args.len == 0) return status;
        if (execute) std.debug.print("no such command found\n", .{});
        return 1;
    };
    if (!execute) return 0;
    var words = std.mem.tokenizeAny(u8, cmd, " \t");
    var command = Io.Writer.Allocating.init(a);
    while (words.next()) |word| {
        if (command.written().len != 0) try command.writer.writeByte(' ');
        try command.writer.writeAll(word);
    }
    if (command.written().len == 0) {
        std.debug.print("no such command found\n", .{});
        return 1;
    }
    const line = try a.dupeSentinel(u8, command.written(), 0);
    std.debug.print("\t {s}\n", .{line});
    return @import("rc.zig").run(io, gpa, env, &.{ "-c", line }, out);
}

test "quote lists distinct matching commands by their last occurrence" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out = Io.Writer.Allocating.init(a);
    const last = try history(a, std.testing.allocator, "% echo one\nuser$ echo two\n# echo one\n; \"ignore\n% ls\n", &.{"e.*"}, &out.writer);
    try std.testing.expectEqualStrings("echo one", last.?);
    try std.testing.expectEqualStrings("\techo two\n\techo one\n", out.written());
}

test "quote1 retains a separator when the prompt would consume the last character" {
    const t = std.testing;
    try t.expect(prompted("% ") == null);
    try t.expect(prompted("% \"ignored") == null);
    try t.expectEqualStrings(" ", prompted("%    ").?);
    try t.expectEqualStrings("\t\"quoted", prompted("user$ \t\"quoted").?);
    try t.expectEqualStrings("echo  value", prompted("host#   echo  value").?);
}
