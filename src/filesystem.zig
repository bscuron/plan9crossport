const std = @import("std");
const Io = std.Io;
const fmtString = @import("utf.zig").fmtString;
const metadata = @import("metadata.zig");
const Command = @import("command.zig").Command;
const Args = []const [:0]const u8;

// Like strtoul, stop at the first non-digit. Base zero accepts octal and hex.
pub fn number(text: []const u8, base: u8) u32 {
    return @intCast(@min(std.math.maxInt(u32), number64(text, base)));
}

pub fn number64(text: []const u8, base: u8) u64 {
    var digits = std.mem.trimStart(u8, text, " \t\r\n");
    if (std.mem.startsWith(u8, digits, "+")) digits = digits[1..];
    var radix = base;
    if (radix == 0) {
        radix = 10;
        if (std.mem.startsWith(u8, digits, "0")) radix = 8;
        if (digits.len >= 2 and digits[0] == '0' and (digits[1] == 'x' or digits[1] == 'X')) {
            digits = digits[2..];
            radix = 16;
        }
    }
    var result: u64 = 0;
    for (digits) |c| {
        const d = std.fmt.charToDigit(c, radix) catch break;
        result = result *| radix +| d;
    }
    return result;
}

const Options = struct {
    parents: bool = false,
    mode: u32 = 0o777,
    existing: bool = false,
    time: ?i64 = null,
};

fn parse(cmd: Command, args: *Args) !Options {
    var opts: Options = .{};
    while (args.len > 0) {
        const arg = args.*[0];
        if (arg.len < 2 or arg[0] != '-') break;
        args.* = args.*[1..];
        if (std.mem.eql(u8, arg, "--")) break;
        for (arg[1..], 2..) |flag, next| {
            switch (flag) {
                'p' => if (cmd == .mkdir) {
                    opts.parents = true;
                } else return error.Usage,
                'c' => if (cmd == .touch) {
                    opts.existing = true;
                } else return error.Usage,
                'm', 't' => {
                    const value = if (next < arg.len) arg[next..] else blk: {
                        if (args.len == 0) return error.Usage;
                        const v = args.*[0];
                        args.* = args.*[1..];
                        break :blk v;
                    };
                    if (cmd == .mkdir and flag == 'm') {
                        opts.mode = number(value, 8);
                        if (opts.mode > 0o777 or std.mem.startsWith(u8, value, "-")) return error.Usage;
                    } else if (cmd == .touch and flag == 't') opts.time = @bitCast(@import("strtol.zig").number(value, false).value) else return error.Usage;
                    break;
                },
                else => return error.Usage,
            }
        }
    }
    if (args.len == 0 and (cmd == .touch or cmd == .fsize)) return error.Usage;
    return opts;
}

// Some stat backends collapse ENOTDIR into FileNotFound. On a
// failure distinguish a missing component from a non-directory prefix.
fn pathError(dir: Io.Dir, io: Io, path: []const u8, err: anyerror) anyerror {
    if (err != error.FileNotFound) return err;
    var parts = std.fs.path.componentIterator(path);
    while (parts.next()) |part| {
        if (part.path.len == path.len) break;
        const info = dir.statFile(io, part.path, .{}) catch break;
        if (info.kind != .directory) return error.NotDir;
    }
    return err;
}

fn fsMessage(err: anyerror) []const u8 {
    return switch (err) {
        error.DirNotEmpty => "Directory not empty",
        error.PathAlreadyExists => "File exists",
        error.ReadOnlyFileSystem => "Read-only file system",
        error.NameTooLong => "File name too long",
        error.InvalidTime => "Invalid argument",
        else => metadata.errorText(err),
    };
}

fn mkdir(cwd: Io.Dir, io: Io, path: []const u8, opts: Options, failed: *[]const u8) !void {
    const perm: Io.File.Permissions = if (@import("builtin").os.tag == .windows) .default_dir else .fromMode(@intCast(opts.mode));
    if (path.len == 0) return error.FileNotFound;
    var parts = std.fs.path.componentIterator(path);
    while (true) {
        const part = if (opts.parents) (if (parts.next()) |entry| entry.path else return) else path;
        failed.* = part;
        // -p accepts any existing final component, including a regular file.
        // A dangling link fails the existence test and then fails creation.
        if (cwd.statFile(io, part, .{})) |_| {
            if (!opts.parents) return error.AlreadyPresent;
        } else |_| {
            cwd.createDir(io, part, perm) catch |err| return pathError(cwd, io, part, err);
        }
        if (!opts.parents) return;
    }
}

// A write-only file handle excludes directories. Request just the
// attribute right so Windows can timestamp both files and directories.
fn openAttributes(dir: Io.Dir, name: []const u8) !Io.File {
    const w = std.os.windows;
    const wide = try Io.Threaded.sliceToPrefixedFileW(dir.handle, name, .{});
    const path = wide.span();
    var handle: w.HANDLE = undefined;
    var result: w.IO_STATUS_BLOCK = undefined;
    switch (w.ntdll.NtCreateFile(
        &handle,
        .{ .SPECIFIC = .{ .FILE = .{ .WRITE_ATTRIBUTES = true } }, .STANDARD = .{ .SYNCHRONIZE = true } },
        &.{
            .RootDirectory = if (Io.Dir.path.isAbsoluteWindowsWtf16(path)) null else dir.handle,
            .ObjectName = @constCast(&w.UNICODE_STRING.init(path)),
        },
        &result,
        null,
        .{ .NORMAL = true },
        .VALID_FLAGS,
        .OPEN,
        .{ .IO = .SYNCHRONOUS_NONALERT },
        null,
        0,
    )) {
        .SUCCESS => return .{ .handle = handle, .flags = .{ .nonblocking = false } },
        .OBJECT_NAME_NOT_FOUND, .OBJECT_PATH_NOT_FOUND => return error.FileNotFound,
        .ACCESS_DENIED => return error.AccessDenied,
        else => return error.InputOutput,
    }
}

fn touch(cwd: Io.Dir, io: Io, path: []const u8, opts: Options, stamp: Io.File.SetTimestamp) !void {
    // An all-ones mtime is the lib9 nulldir sentinel. Even an absent
    // file is left alone when no attribute was requested.
    if (opts.time == -1) return;
    if (@import("builtin").os.tag == .windows) {
        const ticks = @divExact(@as(i128, stamp.new.nanoseconds), 100) - @as(i128, std.time.epoch.windows) * 10_000_000;
        if (ticks <= 0 or ticks > std.math.maxInt(i64)) return error.InvalidTime;
    }
    // Some std.Io implementations treat ENOENT from setTimestamps as unexpected.
    _ = cwd.statFile(io, path, .{}) catch |err| {
        if (opts.existing or err != error.FileNotFound) return err;
        const f = try cwd.createFile(io, path, .{ .truncate = false });
        defer f.close(io);
        if (opts.time != null) try f.setTimestamps(io, .{ .access_timestamp = stamp, .modify_timestamp = stamp });
        return;
    };
    // Zig's Windows backend implements timestamps only on open handles.
    if (@import("builtin").os.tag == .windows) {
        const file = try openAttributes(cwd, path);
        defer file.close(io);
        return file.setTimestamps(io, .{ .access_timestamp = stamp, .modify_timestamp = stamp });
    }
    try cwd.setTimestamps(io, path, .{ .access_timestamp = stamp, .modify_timestamp = stamp });
}

pub fn run(io: Io, cmd: Command, argv: Args, out: *Io.Writer) !u8 {
    var args = argv;
    const opts = parse(cmd, &args) catch {
        const usage: []const u8 = switch (cmd) {
            .mkdir => "mkdir [-p] [-m mode] dir...",
            .touch => "touch [-c] [-t time] files",
            .mtime => "mtime file...",
            .fsize => "fsize file...",
            else => unreachable,
        };
        std.debug.print("usage: {s}\n", .{usage});
        return 1;
    };
    const seconds: i64 = opts.time orelse Io.Timestamp.now(io, .real).toSeconds();
    const stamp: Io.File.SetTimestamp = .{ .new = .{ .nanoseconds = @as(i96, seconds) * std.time.ns_per_s } };
    // fsize.c returns from p9main, so lib9 main.c calls exits("main").
    var status: u8 = @intFromBool(cmd == .fsize);
    for (args) |path| {
        switch (cmd) {
            .mkdir, .touch => {
                var failed: []const u8 = path;
                const result = if (cmd == .mkdir) mkdir(Io.Dir.cwd(), io, path, opts, &failed) else touch(Io.Dir.cwd(), io, path, opts, stamp);
                result catch |err| {
                    if (cmd == .mkdir) {
                        if (err == error.AlreadyPresent)
                            std.debug.print("mkdir: {f} already exists\n", .{fmtString(path)})
                        else
                            std.debug.print("mkdir: can't create {f}: {s}\n", .{ fmtString(failed), fsMessage(err) });
                    } else {
                        std.debug.print("touch: {f}: cannot {s}: {s}\n", .{ fmtString(path), if (opts.existing) "wstat" else "create", fsMessage(pathError(.cwd(), io, path, err)) });
                    }
                    status = 1;
                };
            },
            .mtime, .fsize => {
                const info = metadata.stat(io, Io.Dir.cwd(), path) catch |err| {
                    if (cmd == .mtime)
                        std.debug.print("stat {f}: {s}\n", .{ fmtString(path), fsMessage(pathError(.cwd(), io, path, err)) })
                    else
                        std.debug.print("dirstat {f}: {s}", .{ fmtString(path), fsMessage(pathError(.cwd(), io, path, err)) });
                    status = 1;
                    continue;
                };
                if (cmd == .mtime)
                    try out.print("{d:>11} {f}\n", .{ @as(u64, @bitCast(info.mtime.toSeconds())), fmtString(path) })
                else
                    try out.print("{f}: {d}\n", .{ fmtString(path), info.size });
            },
            else => unreachable,
        }
    }
    return status;
}

test "touch creates and updates without truncation" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = tmp.dir;
    const path = "a/b/data";
    var failed: []const u8 = undefined;
    try mkdir(cwd, io, std.fs.path.dirname(path).?, .{ .parents = true }, &failed);
    const stamp: Io.File.SetTimestamp = .{ .new = .{ .nanoseconds = 1234567890 * std.time.ns_per_s } };
    try std.testing.expectError(error.FileNotFound, touch(cwd, io, path, .{ .existing = true }, stamp));
    try touch(cwd, io, path, .{ .time = 1234567890 }, stamp);
    try std.testing.expectEqual(1234567890, (try cwd.statFile(io, path, .{})).mtime.toSeconds());
    try cwd.writeFile(io, .{ .sub_path = path, .data = "hello" });
    try touch(cwd, io, path, .{ .existing = true }, stamp);
    const stat = try cwd.statFile(io, path, .{});
    try std.testing.expectEqual(5, stat.size);
    if (stat.atime) |atime| try std.testing.expectEqual(1234567890, atime.toSeconds());
    try std.testing.expectEqual(1234567890, stat.mtime.toSeconds());
}

fn removePath(dir: Io.Dir, io: Io, operand: []const u8, recursive: bool) !void {
    if (operand.len == 0) return error.FileNotFound;
    const base = std.fs.path.basename(operand);
    if (base.len == 0 or std.mem.eql(u8, base, ".") or std.mem.eql(u8, base, "..")) return error.InvalidPath;
    const path = std.mem.trimEnd(u8, operand, if (@import("builtin").os.tag == .windows) "/\\" else "/");
    const info = try dir.statFile(io, path, .{ .follow_symlinks = false });
    if (info.kind != .directory) {
        if (operand.len != path.len) return error.NotDir;
        return dir.deleteFile(io, path);
    }
    if (!recursive) return dir.deleteDir(io, path);
    return dir.deleteTree(io, path);
}

pub fn rm(io: Io, argv: Args) u8 {
    var force = false;
    var recursive = false;
    var args = argv;
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        const flag = args[0];
        args = args[1..];
        if (std.mem.eql(u8, flag, "--")) break;
        for (flag[1..]) |c| switch (c) {
            'f' => force = true,
            'r' => recursive = true,
            else => {
                std.debug.print("usage: rm [-fr] file ...\n", .{});
                return 1;
            },
        };
    }
    var status: u8 = 0;
    for (args) |path| {
        removePath(.cwd(), io, path, recursive) catch |err| {
            if (force) continue;
            std.debug.print("rm: {f}: {s}\n", .{ fmtString(path), fsMessage(pathError(.cwd(), io, path, err)) });
            status = 1;
        };
    }
    return status;
}

test "rm removes empty directories and only descends with -r" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var failed: []const u8 = undefined;
    try mkdir(tmp.dir, io, "a/b", .{ .parents = true }, &failed);
    try std.testing.expectError(error.InvalidPath, removePath(tmp.dir, io, "a/.", true));
    try std.testing.expectError(error.DirNotEmpty, removePath(tmp.dir, io, "a", false));
    try removePath(tmp.dir, io, "a/b", false);
    try removePath(tmp.dir, io, "a", true);
    try std.testing.expectError(error.FileNotFound, removePath(tmp.dir, io, "a", true));
}
