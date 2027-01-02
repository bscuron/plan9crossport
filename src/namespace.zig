const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const os = @import("builtin").os.tag;

fn name(a: std.mem.Allocator, user: Str, display: Str) ![]u8 {
    if (std.mem.findScalar(u8, user, '/') != null) return error.BadUser;
    var id = display;
    if (std.mem.findScalarLast(u8, id, ':')) |colon| {
        var i = colon + 1;
        while (i < id.len and std.ascii.isDigit(id[i])) i += 1;
        if (std.mem.eql(u8, id[i..], ".0")) id = id[0..i];
    }
    const result = try std.fmt.allocPrint(a, "/tmp/ns.{s}.{s}", .{ user, id });
    for (result[result.len - id.len ..]) |*c| if (c.* == '/') {
        c.* = '_';
    };
    return result;
}

fn validate(io: Io, dir: Io.Dir) !void {
    const uid = switch (os) {
        .linux => std.os.linux.getuid(),
        .openbsd, .netbsd, .freebsd, .dragonfly, .macos => std.c.getuid(),
        else => return error.NamespaceNotSet,
    };
    const stat = try dir.stat(io);
    if (stat.permissions.toMode() & 0o777 != 0o700) return error.BadNamespace;
    if (os == .linux) {
        const linux = std.os.linux;
        var info: linux.Statx = undefined;
        if (linux.statx(dir.handle, ".", 0, .{ .UID = true }, &info) != 0 or !info.mask.UID or info.uid != uid) return error.BadNamespace;
    } else {
        var info: std.c.Stat = undefined;
        if (std.c.fstatat(dir.handle, ".", &info, 0) != 0 or info.uid != uid) return error.BadNamespace;
    }
}

/// The caller owns the returned path. Explicit namespaces are used verbatim.
pub fn getns(io: Io, a: std.mem.Allocator, user: Str, configured: ?Str, display: ?Str) ![]u8 {
    if (configured) |path| return a.dupe(u8, path);
    // Windows local 9P services use a logical namespace. The named pipe
    // transport also includes the process user SID in every endpoint.
    if (os == .windows) return a.dupe(u8, "plan9");
    const id = display orelse if (os == .macos) ":0.0" else return error.NamespaceNotSet;
    const path = try name(a, user, id);
    errdefer a.free(path);
    Io.Dir.cwd().createDir(io, path, .fromMode(0o700)) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    const dir = try Io.Dir.cwd().openDir(io, path, .{ .follow_symlinks = false });
    defer dir.close(io);
    try validate(io, dir);
    return path;
}

pub fn run(io: Io, a: std.mem.Allocator, user: Str, env: *const std.process.Environ.Map, args: []const [:0]const u8, out: *Io.Writer) !u8 {
    if (args.len != 0 and !(args.len == 1 and std.mem.eql(u8, args[0], "--"))) {
        std.debug.print("usage: namespace\n", .{});
        return 1;
    }
    const path = getns(io, a, user, env.get("NAMESPACE"), env.get("DISPLAY")) catch |err| {
        if (err == error.NamespaceNotSet) std.debug.print("namespace: $NAMESPACE not set, $DISPLAY not set\n", .{}) else std.debug.print("namespace: {s}\n", .{@errorName(err)});
        return 1;
    };
    defer a.free(path);
    try out.print("{s}\n", .{path});
    return 0;
}

test "namespace canonicalizes only the default screen and escapes display paths" {
    const a = std.testing.allocator;
    const path = try name(a, "user", "/tmp/launch/:10.0");
    defer a.free(path);
    try std.testing.expectEqualStrings("/tmp/ns.user._tmp_launch_:10", path);
    const other = try name(a, "user", "host:1.2");
    defer a.free(other);
    try std.testing.expectEqualStrings("/tmp/ns.user.host:1.2", other);
}
