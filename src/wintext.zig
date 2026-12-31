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
        var child = try std.process.spawn(io, .{ .argv = &.{ "tmux", "capture-pane", "-p" }, .environ_map = env });
        defer child.kill(io);
        _ = try child.wait(io);
        return 0;
    }
    try out.writeAll("no running window found\n");
    return 1;
}
