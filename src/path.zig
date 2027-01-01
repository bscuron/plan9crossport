//! Plan 9 slash paths use the same syntax on every host.
const std = @import("std");

/// Compact the path in place. An empty result is represented by a static dot.
pub fn cleanname(buf: []u8) []const u8 {
    const path = std.mem.sliceTo(buf, 0);
    const root: usize = @intFromBool(std.mem.startsWith(u8, path, "/"));
    var end = root;
    var floor = root;
    var it = std.mem.tokenizeScalar(u8, path, '/');
    while (it.next()) |part| {
        if (std.mem.eql(u8, part, ".")) continue;
        const parent = std.mem.eql(u8, part, "..");
        if (parent and end > floor) {
            end = std.mem.findScalarLast(u8, path[floor..end], '/') orelse 0;
            end += floor;
            continue;
        }
        if (parent and root != 0) continue;
        if (end > root) {
            path[end] = '/';
            end += 1;
        }
        @memmove(path[end..][0..part.len], part);
        end += part.len;
        if (parent) floor = end;
    }
    return if (end == 0) "." else path[0..end];
}

/// Pass the effective PLAN9 root explicitly. The returned path always
/// belongs to the caller, including when the prefix was left unchanged.
pub fn unsharp(a: std.mem.Allocator, root: []const u8, name: []const u8) ![]u8 {
    const old = std.mem.sliceTo(name, 0);
    if (old.len >= 2 and old[0] == '#' and (old.len == 2 or old[2] == '/')) {
        const prefix = switch (old[1]) {
            '9' => std.mem.sliceTo(root, 0),
            'd' => "/dev/fd",
            else => return a.dupe(u8, old),
        };
        return std.mem.concat(a, u8, &.{ prefix, old[2..] });
    }
    return a.dupe(u8, old);
}

test "Plan 9 paths keep slash and prefix rules on every host" {
    var path = "../../a/b/../..//c/.".*;
    try std.testing.expectEqualStrings("../../c", cleanname(&path));
    const a = std.testing.allocator;
    for ([_][]const u8{ "#9", "#9/sys", "#d/2", "#dog", "#9x", "x/#9" }, [_][]const u8{ "C:/p/", "C:/p//sys", "/dev/fd/2", "#dog", "#9x", "x/#9" }) |in, expected| {
        const got = try unsharp(a, "C:/p/", in);
        defer a.free(got);
        try std.testing.expectEqualStrings(expected, got);
    }
}

const Str = []const u8;

fn checkAccess(io: std.Io, dir: std.Io.Dir, path: Str, execute: bool) !void {
    if (@import("builtin").os.tag == .windows) {
        // NtQueryAttributesFile can miss relative names under Wine.
        // Use the handle-based stat while keeping the literal spelling.
        _ = try dir.statFile(io, path, .{});
        return;
    }
    try dir.access(io, path, .{ .execute = execute });
}

/// Like lib9 searchpath, search even when the name contains an internal
/// slash. Pass PATH explicitly and free a successful result with a.
pub fn searchpath(io: std.Io, a: std.mem.Allocator, dir: std.Io.Dir, path: ?Str, name: Str) !?[]u8 {
    const file = std.mem.sliceTo(name, 0);
    if (std.mem.startsWith(u8, file, "/") or std.mem.startsWith(u8, file, "./") or std.mem.startsWith(u8, file, "../")) {
        checkAccess(io, dir, file, true) catch return null;
        return try a.dupe(u8, file);
    }
    var rest = std.mem.sliceTo(path orelse return null, 0);
    // Empty interior elements search the working directory. A final
    // colon ends the C loop before it can start another iteration.
    while (rest.len != 0) {
        const end = std.mem.findScalar(u8, rest, ':') orelse rest.len;
        const part = rest[0..end];
        rest = if (end == rest.len) "" else rest[end + 1 ..];
        const candidate = if (part.len == 0) try a.dupe(u8, file) else try std.mem.concat(a, u8, &.{ part, "/", file });
        checkAccess(io, dir, candidate, true) catch {
            a.free(candidate);
            continue;
        };
        return candidate;
    }
    return null;
}

/// Complete a Plan 9 network address. The result borrows either linear
/// or the caller's scratch buffer, replacing lib9's static 256 bytes.
pub fn netmkaddr(io: std.Io, dir: std.Io.Dir, buf: *[256]u8, linear: Str, defnet: ?Str, defsrv: ?Str) !Str {
    const print = @import("format.zig").snprint;
    const addr = std.mem.sliceTo(linear, 0);
    if (std.mem.cutScalar(u8, addr, '!')) |pair| {
        if (defsrv == null or std.mem.eql(u8, pair[0], "unix") or std.mem.findScalar(u8, pair[1], '!') != null) return addr;
        return buf[0..try print(buf, "%s!%s", &.{ .{ .str = addr }, .{ .str = defsrv } })];
    }
    const net = defnet orelse "net";
    if (checkAccess(io, dir, addr, false)) |_| {
        return buf[0..try print(buf, "unix!%s", &.{.{ .str = addr }})];
    } else |_| {}
    if (std.mem.cutScalar(u8, addr, ':')) |pair| {
        const width = @import("utf.zig").utfnlen(addr, pair[0].len);
        return buf[0..try print(buf, "%s!%.*s!%s", &.{ .{ .str = net }, .{ .uint = width }, .{ .str = addr }, .{ .str = pair[1] } })];
    }
    if (defsrv) |srv| return buf[0..try print(buf, "%s!%s!%s", &.{ .{ .str = net }, .{ .str = addr }, .{ .str = srv } })];
    return buf[0..try print(buf, "%s!%s", &.{ .{ .str = net }, .{ .str = addr } })];
}

test "searchpath preserves literal slashes and skips a trailing empty path element" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(t.io, "bin/tools/name");
    for ([_]Str{ "missing:bin/", ":missing", "missing::x" }, [_]Str{ "tools/name", "bin", "bin" }, [_]Str{ "bin//tools/name", "bin", "bin" }) |path, name, expected| {
        const found = (try searchpath(t.io, t.allocator, tmp.dir, path, name)).?;
        defer t.allocator.free(found);
        try t.expectEqualStrings(expected, found);
    }
    try t.expect(try searchpath(t.io, t.allocator, tmp.dir, "missing:", "bin") == null);
    try t.expect(try searchpath(t.io, t.allocator, tmp.dir, "bin", "./tools/name") == null);
}

test "netmkaddr checks the local filesystem before splitting a service" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [256]u8 = undefined;
    try t.expectEqualStrings("net!λ!9", try netmkaddr(t.io, tmp.dir, &buf, "λ:9", null, "default"));
    try t.expectEqualStrings("tcp!host!9", try netmkaddr(t.io, tmp.dir, &buf, "tcp!host", null, "9"));
    const local = if (@import("builtin").os.tag == .windows) "local" else "local:80";
    try tmp.dir.writeFile(t.io, .{ .sub_path = local, .data = "" });
    try t.expectEqualStrings("unix!" ++ local, try netmkaddr(t.io, tmp.dir, &buf, local, "tcp", "9"));
}

pub const TempOptions = struct {
    mode: std.Io.Dir.OpenFileOptions.Mode = .read_write,
    remove_on_close: bool = false,
};

/// Remember the original run of Xs so collisions can be retried after
/// the caller's buffer has been modified.
pub const TempName = struct {
    name: []u8,
    suffix: []u8,

    pub fn init(template: []u8) !TempName {
        const name = std.mem.sliceTo(template, 0);
        const suffix = name[std.mem.trimEnd(u8, name, "X").len..];
        if (suffix.len < 6) return error.InvalidTemplate;
        return .{ .name = name, .suffix = suffix };
    }

    fn randomBytes(io: std.Io, buf: []u8) !void {
        io.randomSecure(buf) catch |err| {
            if (@import("builtin").os.tag != .windows or err != error.EntropyUnavailable) return err;
            // Wine can provide RtlGenRandom even when Zig cannot open the
            // Windows CNG device directly.
            const win = struct {
                extern "advapi32" fn SystemFunction036([*]u8, u32) callconv(.winapi) u8;
            };
            if (win.SystemFunction036(buf.ptr, std.math.cast(u32, buf.len) orelse return err) == 0) return err;
        };
    }

    pub fn next(self: TempName, io: std.Io) ![]const u8 {
        const alphabet = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";
        try randomBytes(io, self.suffix);
        for (self.suffix) |*c| {
            while (c.* >= 4 * alphabet.len) try randomBytes(io, c[0..1]);
            c.* = alphabet[c.* % alphabet.len];
        }
        return self.name;
    }
};

/// Replace the trailing Xs in place. As in lib9's ORCLOSE, remove
/// the directory entry before returning the still-open file.
pub fn opentemp(io: std.Io, dir: std.Io.Dir, template: []u8, options: TempOptions) !std.Io.File {
    const candidate = try TempName.init(template);
    for (0..128) |_| {
        const name = try candidate.next(io);
        var file = dir.createFile(io, name, .{
            .read = options.mode == .read_write,
            .exclusive = true,
            .permissions = if (@import("builtin").os.tag == .windows) .default_file else .fromMode(0o600),
        }) catch |err| switch (err) {
            error.PathAlreadyExists => continue,
            else => return err,
        };
        errdefer {
            file.close(io);
            dir.deleteFile(io, name) catch {};
        }
        if (options.mode == .read_only) {
            const reader = try dir.openFile(io, name, .{ .follow_symlinks = false });
            file.close(io);
            file = reader;
        }
        if (options.remove_on_close) try dir.deleteFile(io, name);
        return file;
    }
    return error.PathAlreadyExists;
}

test "opentemp replaces trailing Xs, preserves the prefix and leaves a usable file" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var invalid = "prefixXXXXX".*;
    try t.expectError(error.InvalidTemplate, opentemp(t.io, tmp.dir, &invalid, .{}));
    var name = "Xname.XXXXXXXX\x00more".*;
    const file = try opentemp(t.io, tmp.dir, &name, .{});
    defer file.close(t.io);
    try t.expectEqualStrings("Xname.", name[0..6]);
    for (name[6..14]) |c| try t.expect(std.ascii.isAlphanumeric(c));
    try t.expectEqualStrings("\x00more", name[14..]);
    try file.writeStreamingAll(t.io, "test");
    var buf: [4]u8 = undefined;
    try t.expectEqual(4, try file.readPositionalAll(t.io, &buf, 0));
    try t.expectEqualStrings("test", &buf);
    _ = try tmp.dir.statFile(t.io, name[0..14], .{});
}
