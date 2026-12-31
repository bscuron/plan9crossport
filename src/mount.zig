// Select the host 9P/NFS mount facility without invoking a command shell.
const std = @import("std");
const Io = std.Io;
const Alloc = std.mem.Allocator;
const Str = []const u8;
const Args = []const [:0]const u8;
const os = @import("builtin").os.tag;
const Command = @import("command.zig").Command;
const launch = @import("launcher.zig").execute;
fn usage(cmd: Command) u8 {
    std.debug.print("usage: {s} {s}\n", .{ @tagName(cmd), @as(Str, switch (cmd) {
        .mount => "addr mtpt",
        .unmount => "mtpt",
        .vmount => "server mtpt",
        else => unreachable,
    }) });
    return 1;
}
fn supports(list: Str, driver: Str) bool {
    var lines = std.mem.tokenizeScalar(u8, list, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.tokenizeAny(u8, line, " \t");
        const first = fields.next() orelse continue;
        if (std.ascii.eqlIgnoreCase(fields.next() orelse first, driver)) return true;
    }
    return false;
}
fn isFuse(mounts: Str, path: Str) bool {
    var lines = std.mem.tokenizeScalar(u8, mounts, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.tokenizeScalar(u8, line, ' ');
        _ = fields.next() orelse continue;
        if (!std.mem.eql(u8, fields.next() orelse continue, path)) continue;
        const kind = fields.next() orelse continue;
        return std.mem.eql(u8, kind, "fuse") or std.mem.startsWith(u8, kind, "fuse.");
    }
    return false;
}
fn options(a: Alloc, user: Str, socket: bool) !Str {
    if (std.mem.findAny(u8, user, ",\n") != null) return error.BadUser;
    return std.fmt.allocPrint(a, "trans={s},uname={s}", .{ if (socket) "unix" else "tcp", user });
}
pub fn run(io: Io, gpa: Alloc, user: Str, env: *const std.process.Environ.Map, cmd: Command, args: Args, out: *Io.Writer) !u8 {
    if (args.len != @as(usize, if (cmd == .unmount) 1 else 2)) return usage(cmd);
    for (args) |arg| if (arg.len == 0 or arg[0] == '-') return usage(cmd);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const cwd = Io.Dir.cwd();
    if (cmd == .unmount) {
        if (os == .windows) return error.UnsupportedMount;
        if (os == .linux) {
            const mounts = cwd.readFileAlloc(io, "/proc/self/mounts", a, .unlimited) catch "";
            if (isFuse(mounts, args[0])) {
                for ([_]Str{ "/usr/bin/fusermount3", "/usr/bin/fusermount", "/bin/fusermount" }) |bin| {
                    cwd.access(io, bin, .{}) catch continue;
                    return launch(io, env, &.{ bin, "-u", "-z", args[0] });
                }
            }
        }
        return launch(io, env, &.{ if (os == .linux) "/bin/umount" else "/sbin/umount", args[0] });
    }
    if (cmd == .vmount) {
        if (os != .linux) return @import("vmount0.zig").run(io, &.{ "-h", "00", args[0], args[1] }, out);
        const source = try std.mem.concat(a, u8, &.{ args[0], ":/dump" });
        return launch(io, env, &.{ "/bin/mount", "-t", "nfs", "-o", "ro,timeo=100,rsize=8192,retrans=5,port=2049,mountport=2049,mountvers=3,nfsvers=3,nolock,soft,intr,udp", source, args[1] });
    }
    if (os == .linux) {
        const types = cwd.readFileAlloc(io, "/proc/filesystems", a, .unlimited) catch "";
        if (supports(types, "9p") or supports(types, "9p2000")) {
            const socket = if (cwd.statFile(io, args[0], .{})) |info| info.kind == .unix_domain_socket else |_| false;
            return launch(io, env, &.{ "/bin/mount", "-t", "9p", "-o", try options(a, user, socket), args[0], args[1] });
        }
        if (supports(types, "fuse")) return @import("fuse.zig").run(io, gpa, user, args, out);
        std.debug.print("don't know how to mount (no 9p, no fuse)\n", .{});
    } else {
        const platform: Str = switch (os) {
            .openbsd => "OpenBSD",
            .netbsd => "NetBSD",
            .freebsd => "FreeBSD",
            .macos => "Darwin",
            .windows => "Windows",
            else => @tagName(os),
        };
        std.debug.print("can't mount on {s}\n", .{platform});
    }
    return 1;
}
test "mount matches exact filesystem names and mount points" {
    const t = std.testing;
    try t.expect(supports("nodev\t9p\nnodev\tfusectl\n", "9p"));
    try t.expect(!supports("nodev\tfusectl\n", "fuse"));
    try t.expect(isFuse("9pfuse /mnt/data fuse.9p rw 0 0", "/mnt/data"));
    try t.expect(!isFuse("9pfuse /mnt/data2 fuse rw 0 0", "/mnt/data"));
    const opts = try options(t.allocator, "user", true);
    defer t.allocator.free(opts);
    try t.expectEqualStrings("trans=unix,uname=user", opts);
}
