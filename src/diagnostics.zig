// lib9/sysfatal.c and syslog.c
const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const fmt = @import("format.zig");
const fio = @import("fileio.zig");
const Identity = @import("metadata.zig").Identity;

pub fn sysfatal(io: Io, reg: *const fmt.Registry, argv0: ?Str, format: Str, args: []const fmt.Arg) noreturn {
    var buf: [256]u8 = undefined;
    const n = reg.printBounded(&buf, format, args) catch 0;
    _ = fmt.fprint(io, .stderr(), "%s: %s\n", &.{ .{ .str = argv0 orelse "<prog>" }, .{ .str = buf[0..n] } }) catch {};
    @import("exits.zig").exits("fatal");
}

const Destination = struct {
    file: Io.File,
    identity: Identity,

    fn open(io: Io, dir: Io.Dir, path: Str, flags: u32) ?Destination {
        const file = fio.p9open(io, dir, path, fio.OWRITE | fio.OCEXEC | flags) catch return null;
        const stat = file.stat(io) catch {
            file.close(io);
            return null;
        };
        return .{ .file = file, .identity = Identity.init(file.handle, stat.inode) };
    }

    // A fork followed by descriptor cleanup may have reassigned this fd.
    fn validate(dest: *?Destination, io: Io) void {
        const d = dest.* orelse return;
        dest.* = null;
        // Self-dup checks F_GETFD before Io.File.stat, which expects a live fd.
        if (@import("builtin").os.tag != .windows) _ = fio.p9dup(d.file, d.file.handle) catch return;
        const stat = d.file.stat(io) catch return;
        if (std.meta.eql(d.identity, Identity.init(d.file.handle, stat.inode))) dest.* = d;
    }

    fn close(dest: *?Destination, io: Io) void {
        validate(dest, io);
        if (dest.*) |d| d.file.close(io);
        dest.* = null;
    }
};

/// One command's shared log descriptors. Borrow the PLAN9 root and sysname
/// from environment.Cache until deinit. The registry is local to the caller.
pub const Syslog = struct {
    root: Str,
    host: Str,
    dir: ?Io.Dir = null,
    console_path: Str = if (@import("builtin").os.tag == .windows) "CONOUT$" else "/dev/tty",
    lock: Io.Mutex = .init,
    name: [1024]u8 = undefined,
    log: ?Destination = null,
    console: ?Destination = null,

    pub fn deinit(self: *Syslog, io: Io) void {
        Destination.close(&self.log, io);
        Destination.close(&self.console, io);
    }

    /// A null format opens the selected destinations without emitting a line.
    pub fn syslog(self: *Syslog, io: Io, reg: *const fmt.Registry, cons: bool, logname: Str, format: ?Str, args: []const fmt.Arg) void {
        // syslog saves the caller's error before opening either destination.
        // In particular rerrstr translates EINTR to "interrupted".
        const libc = @import("builtin").link_libc;
        const old_errno = if (libc) std.c._errno().* else 0;
        defer if (libc) {
            std.c._errno().* = old_errno;
        };
        var context = reg.*;
        context.saved_len = reg.rerrstr(&context.saved_error);
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        var name: [1024]u8 = undefined;
        const len = fmt.snprint(&name, "#9/log/%s", &.{.{ .str = logname }}) catch return;
        Destination.validate(&self.log, io);
        if (self.log == null or !std.mem.eql(u8, name[0..len], std.mem.sliceTo(&self.name, 0))) {
            Destination.close(&self.log, io);
            @memcpy(self.name[0 .. len + 1], name[0 .. len + 1]);
            const a = std.heap.page_allocator;
            if (@import("path.zig").unsharp(a, self.root, name[0..len])) |path| {
                defer a.free(path);
                self.log = Destination.open(io, self.dir orelse .cwd(), path, fio.OAPPEND);
            } else |_| {}
        }
        const copy = cons or self.log == null;
        if (copy) {
            Destination.validate(&self.console, io);
            if (self.console == null) self.console = Destination.open(io, self.dir orelse .cwd(), self.console_path, 0);
        }
        const f = format orelse return;
        var date: [30]u8 = undefined;
        const stamp = @import("calendar.zig").ctime(io, null, &date, Io.Timestamp.now(io, .real).toSeconds());
        var buf: [1024]u8 = undefined;
        var n = fmt.snprint(buf[0..1023], "%s %.15s ", &.{ .{ .str = self.host }, .{ .str = stamp[4..19] } }) catch return;
        n += context.printBounded(buf[n..1023], f, args) catch return;
        buf[n] = '\n';
        if (self.log) |d| {
            // lib9's OCEXEC resets OAPPEND. Seek before every write.
            _ = fio.p9seek(d.file, 0, .end) catch {};
            _ = fio.write(io, d.file, buf[0 .. n + 1]) catch {};
        }
        if (copy) if (self.console) |d| {
            _ = fio.write(io, d.file, buf[0 .. n + 1]) catch {};
        };
    }
};

test "syslog duplicates to console on request and falls back without creating logs" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(t.io, "log", .default_dir);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "log/ok", .data = "old\n" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "console", .data = "" });
    var logs: Syslog = .{ .dir = tmp.dir, .root = ".", .host = "fixture", .console_path = "console" };
    defer logs.deinit(t.io);
    var reg: fmt.Registry = .{};
    try reg.werrstr("detail", &.{});
    logs.syslog(t.io, &reg, false, "ok", null, &.{});
    logs.syslog(t.io, &reg, true, "ok", "copy %r", &.{});
    logs.syslog(t.io, &reg, false, "missing", "fallback %r", &.{});
    try t.expectError(error.FileNotFound, tmp.dir.statFile(t.io, "log/missing", .{}));
    var buf: [256]u8 = undefined;
    const log = try tmp.dir.readFile(t.io, "log/ok", &buf);
    try t.expect(std.mem.startsWith(u8, log, "old\nfixture "));
    try t.expect(std.mem.endsWith(u8, log, " copy detail\n"));
    var copy_buf: [256]u8 = undefined;
    const copy = try tmp.dir.readFile(t.io, "console", &copy_buf);
    try t.expect(std.mem.startsWith(u8, copy, log[4..]));
    try t.expect(std.mem.endsWith(u8, copy, " fallback detail\n"));
}

test "syslog reopens closed and reassigned Unix descriptors" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(t.io, "log", .default_dir);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "log/example", .data = "" });
    var logs: Syslog = .{ .dir = tmp.dir, .root = ".", .host = "fixture", .console_path = "absent" };
    defer logs.deinit(t.io);
    const reg: fmt.Registry = .{};
    logs.syslog(t.io, &reg, false, "example", null, &.{});
    logs.log.?.file.close(t.io);
    logs.syslog(t.io, &reg, false, "example", "after close", &.{});
    const other = try fio.p9create(t.io, tmp.dir, "other", fio.OWRITE, 0o600);
    defer other.close(t.io);
    const replacement = try fio.p9dup(other, logs.log.?.file.handle);
    defer replacement.close(t.io);
    logs.syslog(t.io, &reg, false, "example", "after dup", &.{});
    try replacement.writeStreamingAll(t.io, "ok");
    var buf: [256]u8 = undefined;
    const log = try tmp.dir.readFile(t.io, "log/example", &buf);
    try t.expect(std.mem.endsWith(u8, log, " after dup\n"));
    try t.expect(std.mem.find(u8, log, " after close\n") != null);
    try t.expectEqualStrings("ok", try tmp.dir.readFile(t.io, "other", &buf));
}
