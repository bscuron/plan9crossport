// netfiles/netfilelib.rc and the SFTP arms of netfile{stat,get,put}.
// Paths are sent to the batch interpreter, never to a local shell.
const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const Alloc = std.mem.Allocator;
const Env = std.process.Environ.Map;
const Command = @import("command.zig").Command;

fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}

fn argument(a: Alloc, path: Str) !Str {
    if (path.len == 0 or std.mem.findAny(u8, path, "\r\n\x00") != null) return error.InvalidPath;
    if (std.mem.findAny(u8, path, " \t#'\"\\") == null) return path;
    var result: std.ArrayList(u8) = .empty;
    try result.append(a, '"');
    for (path) |c| {
        if (c == '"' or c == '\\') try result.append(a, '\\');
        try result.append(a, c);
    }
    try result.append(a, '"');
    return result.items;
}

fn exchange(io: Io, a: Alloc, env: *const Env, system: Str, path: Str, commands: Str) !Str {
    const cache = try std.mem.concat(a, u8, &.{ path, ".sftp" });
    const addr = try Io.net.UnixAddress.init(cache);
    const stream = addr.connect(io) catch |err| switch (err) {
        error.FileNotFound, error.ConnectionRefused => return @import("sftpbatch.zig").run(io, a, env, system, commands),
        else => return err,
    };
    defer stream.close(io);
    var buf: [4096]u8 = undefined;
    var w = stream.writer(io, &buf);
    try w.interface.writeAll(commands);
    try w.interface.writeAll("DONE\n");
    try w.interface.flush();
    var r = stream.reader(io, &buf);
    return r.interface.allocRemaining(a, .unlimited);
}

fn filter(a: Alloc, raw: Str, strict: bool) !?Str {
    var lines = std.mem.splitScalar(u8, raw, '\n');
    var result: std.ArrayList(u8) = .empty;
    var done = false;
    outer: while (lines.next()) |line| {
        if (line.len == 0 and lines.peek() == null) break;
        if (eq(line, "DONE")) {
            done = true;
            continue;
        }
        for ([_]Str{ "sftp> ", "Connecting to ", "Fetching ", "Uploading " }) |prefix|
            if (std.mem.startsWith(u8, line, prefix)) continue :outer;
        try result.appendSlice(a, line);
        try result.append(a, '\n');
    }
    if (done and (!strict or result.items.len == 0)) return result.items;
    std.debug.print("{s}\n", .{if (done) "sftp error output:" else "sftp did not finish:"});
    lines.reset();
    while (lines.next()) |line| {
        if ((line.len == 0 and lines.peek() == null) or (done and eq(line, "DONE"))) continue;
        std.debug.print("\t{s}\n", .{line});
    }
    return null;
}

fn stat(reply: Str) ?Str {
    if (reply.len == 0) return "directory\n";
    for ([_]Str{ "Can't change directory", "is not a directory" }) |msg|
        if (std.mem.find(u8, reply, msg) != null) return "file\n";
    for ([_]Str{ "Couldn't stat remote file", "such file" }) |msg|
        if (std.mem.find(u8, reply, msg) != null) return "nonexistent\n";
    return null;
}

fn listing(reply: Str, out: *Io.Writer) !void {
    var lines = std.mem.tokenizeScalar(u8, reply, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.tokenizeAny(u8, line, " \t\r");
        var name: Str = "";
        while (fields.next()) |field| name = field;
        if (eq(name, ".") or eq(name, "..")) continue;
        try out.print("{s}{s}\n", .{ name, if (line[0] == 'd') "/" else "" });
    }
}

/// As in netfilelib.rc, try the local 9P service before its SFTP sibling.
pub fn local(io: Io, path: Str) !bool {
    const address = try Io.net.UnixAddress.init(path);
    const stream = address.connect(io) catch |err| switch (err) {
        error.FileNotFound, error.ConnectionRefused => return false,
        else => return err,
    };
    stream.close(io);
    return true;
}

pub fn run(io: Io, a: Alloc, env: *const Env, cmd: Command, directory: bool, system: Str, path: Str, remote: Str, body: ?Str, out: *Io.Writer) !u8 {
    if (system[0] == '-' or std.mem.findAny(u8, system, "\r\n") != null) return error.InvalidService;
    const target = try argument(a, remote);
    const transfer = cmd != .netfilestat and !directory;
    const cwd = Io.Dir.cwd();
    var tmp: ?Str = null;
    defer if (tmp) |name| cwd.deleteFile(io, name) catch {};
    const commands = if (transfer) blk: {
        const name = try std.mem.concat(a, u8, &.{ path, ".netfile.XXXXXXXXXXXX" });
        const file = try @import("path.zig").opentemp(io, cwd, name, .{});
        defer file.close(io);
        tmp = name;
        const quoted = try argument(a, name);
        if (cmd == .netfileput) {
            var rb: [8192]u8 = undefined;
            var wb: [8192]u8 = undefined;
            var in = Io.File.stdin().readerStreaming(io, &rb);
            var w = file.writerStreaming(io, &wb);
            if (body) |data| try w.interface.writeAll(data) else _ = try in.interface.streamRemaining(&w.interface);
            try w.interface.flush();
            break :blk try std.fmt.allocPrint(a, "put {s} {s}\n", .{ quoted, target });
        }
        break :blk try std.fmt.allocPrint(a, "get {s} {s}\n", .{ target, quoted });
    } else try std.fmt.allocPrint(a, "cd {s}\n{s}", .{ target, if (directory) "ls -l\n" else "" });
    const raw = try exchange(io, a, env, system, path, commands);
    const reply = try filter(a, raw, transfer) orelse return 1;
    if (directory) {
        try listing(reply, out);
    } else if (cmd == .netfilestat) {
        if (stat(reply)) |kind| try out.writeAll(kind) else {
            std.debug.print("unknown error:\n", .{});
            var lines = std.mem.tokenizeScalar(u8, reply, '\n');
            while (lines.next()) |line| std.debug.print("\t{s}\n", .{line});
        }
    } else if (cmd == .netfileget) {
        const file = try cwd.openFile(io, tmp.?, .{});
        defer file.close(io);
        var buf: [8192]u8 = undefined;
        var reader = file.readerStreaming(io, &buf);
        _ = try reader.interface.streamRemaining(out);
    }
    return 0;
}
