// A terminal and its controlling child. Re-enter the Zig binary after spawn
// so session setup runs in a fresh process, outside the fork/exec interval.
const std = @import("std");
const builtin = @import("builtin");
const os = builtin.os.tag;
const posix = std.posix;
const Io = std.Io;
const File = Io.File;
const Env = std.process.Environ.Map;
const Str = []const u8;
const Alloc = std.mem.Allocator;
pub const supported = os == .windows or os == .openbsd or os == .linux or os == .macos or os == .freebsd;
pub const login_helper = "--9term-attach-login";
pub const helper = "--9term-attach";
pub const Size = extern struct { rows: u16, cols: u16, width: u16, height: u16 };
fn ioctl(fd: posix.fd_t, request: u32, arg: usize) !void {
    if (posix.errno(posix.system.ioctl(fd, @bitCast(request), arg)) != .SUCCESS) return error.TerminalIoctl;
}
fn file(fd: c_int) File {
    return .{ .handle = fd, .flags = .{ .nonblocking = false } };
}
fn cloexec(f: File) !void {
    if (posix.errno(posix.system.fcntl(f.handle, posix.F.SETFD, @as(usize, posix.FD_CLOEXEC))) != .SUCCESS) return error.CloseOnExec;
}
const Pair = struct {
    master: File,
    slave: File,
    fn open(io: Io) !Pair {
        if (os == .linux) {
            const master = try Io.Dir.cwd().openFile(io, "/dev/ptmx", .{ .mode = .read_write });
            errdefer master.close(io);
            var unlock: c_int = 0;
            try ioctl(master.handle, posix.T.IOCSPTLCK, @intFromPtr(&unlock));
            var number: c_uint = 0;
            try ioctl(master.handle, posix.T.IOCGPTN, @intFromPtr(&number));
            var buf: [64]u8 = undefined;
            const name = try std.fmt.bufPrint(&buf, "/dev/pts/{d}", .{number});
            return .{ .master = master, .slave = try Io.Dir.cwd().openFile(io, name, .{ .mode = .read_write }) };
        }
        const pair = if (os == .openbsd) blk: {
            const ptm = try Io.Dir.cwd().openFile(io, "/dev/ptm", .{ .mode = .read_write });
            defer ptm.close(io);
            var pt: extern struct { cfd: c_int, sfd: c_int, cn: [16]u8, sn: [16]u8 } = undefined;
            // PTMGET = _IOR('t', 1, struct ptmget)
            try ioctl(ptm.handle, 0x40287401, @intFromPtr(&pt));
            break :blk Pair{ .master = file(pt.cfd), .slave = file(pt.sfd) };
        } else if (os == .macos or os == .freebsd) blk: {
            const libc = struct {
                extern "c" fn openpty(*c_int, *c_int, ?[*]u8, ?*const posix.termios, ?*const Size) c_int;
            };
            var m: c_int = undefined;
            var s: c_int = undefined;
            if (libc.openpty(&m, &s, null, null, null) != 0) return error.OpenPty;
            break :blk Pair{ .master = file(m), .slave = file(s) };
        } else return error.UnsupportedPlatform;
        errdefer pair.master.close(io);
        errdefer pair.slave.close(io);
        try cloexec(pair.master);
        try cloexec(pair.slave);
        return pair;
    }
};
pub fn attach(io: Io, a: Alloc, env: *const Env, args: []const [:0]const u8, login: bool) !u8 {
    if (!supported or os == .windows) return error.UnsupportedPlatform;
    if (args.len == 0) return error.Usage;
    if (posix.errno(posix.system.setsid()) != .SUCCESS) return error.Session;
    try ioctl(0, if (os == .linux) posix.T.IOCSCTTY else 0x20007461, 0);
    const argv = try a.alloc(Str, args.len);
    defer a.free(argv);
    for (args, 0..) |arg, i| argv[i] = arg;
    if (!login) return std.process.replace(io, .{ .argv = argv });
    // A login shell sees a leading dash only in argv[0], never in the
    // pathname used for exec. Keep all explicit command arguments intact.
    const exe = args[0];
    argv[0] = try std.fmt.allocPrint(a, "-{s}", .{exe});
    defer a.free(argv[0]);
    if (std.mem.indexOfScalar(u8, exe, '/') != null)
        return std.process.replace(io, .{ .exe = .{ .explicit = .{ .dir = .cwd(), .path = exe } }, .argv = argv });
    var dirs = std.mem.splitScalar(u8, env.get("PATH") orelse "/bin:/usr/bin", ':');
    var denied = false;
    while (dirs.next()) |dir| {
        const path = try std.fs.path.join(a, &.{ dir, exe });
        defer a.free(path);
        switch (std.process.replace(io, .{ .exe = .{ .explicit = .{ .dir = .cwd(), .path = path } }, .argv = argv })) {
            error.FileNotFound, error.NotDir => continue,
            error.AccessDenied => denied = true,
            else => |err| return err,
        }
    }
    return if (denied) error.AccessDenied else error.FileNotFound;
}
pub const Session = if (os == .windows) @import("conpty.zig").Session else PosixSession;
const PosixSession = struct {
    master: File,
    child: std.process.Child,
    io: Io,
    pub fn start(io: Io, a: Alloc, env: *const Env, self: Str, program: Str, command: []const [:0]const u8, size: Size) !Session {
        return startShell(io, a, env, self, program, command, size, false);
    }
    pub fn startShell(io: Io, a: Alloc, env: *const Env, self: Str, program: Str, command: []const [:0]const u8, size: Size, login: bool) !Session {
        if (!supported) return error.UnsupportedPlatform;
        const pair = try Pair.open(io);
        errdefer pair.master.close(io);
        defer pair.slave.close(io);
        try ioctl(pair.slave.handle, if (os == .linux) posix.T.IOCSWINSZ else 0x80087467, @intFromPtr(&size));
        var attr = try posix.tcgetattr(pair.slave.handle);
        attr.lflag.ICANON = true;
        attr.lflag.ECHO = true;
        attr.oflag.ONLCR = false;
        if (os != .macos and @hasField(@TypeOf(attr.oflag), "ONOCR")) attr.oflag.ONOCR = true;
        attr.cc[@backingInt(posix.V.ERASE)] = 8;
        attr.cc[@backingInt(posix.V.INTR)] = 127;
        try posix.tcsetattr(pair.slave.handle, .NOW, attr);
        var vars = try env.clone(a);
        defer vars.deinit();
        try vars.put("TERM", "dumb");
        try vars.put("termprog", program);
        try vars.put("TERM_PROGRAM", program);
        var argv: std.ArrayList(Str) = .empty;
        defer argv.deinit(a);
        try argv.appendSlice(a, &.{ self, if (login) login_helper else helper });
        if (command.len == 0) {
            try argv.append(a, env.get("SHELL") orelse "/bin/sh");
            if (login) try argv.appendSlice(a, &.{ "-i", "-l" });
        } else for (command) |arg| try argv.append(a, arg);
        const slave: std.process.SpawnOptions.StdIo = .{ .file = pair.slave };
        const child = try std.process.spawn(io, .{ .argv = argv.items, .environ_map = &vars, .stdin = slave, .stdout = slave, .stderr = slave });
        return .{ .master = pair.master, .child = child, .io = io };
    }
    pub fn resize(session: *Session, size: Size) !void {
        try ioctl(session.master.handle, if (os == .linux) posix.T.IOCSWINSZ else 0x80087467, @intFromPtr(&size));
    }
    pub fn deinit(session: *Session) void {
        session.master.close(session.io);
        session.child.kill(session.io);
    }
    pub fn send(session: *Session, data: Str) !void {
        try session.master.writeStreamingAll(session.io, data);
    }
    pub fn read(session: *Session, buf: []u8) !usize {
        return session.master.readStreaming(session.io, &.{buf}) catch |err| switch (err) {
            error.EndOfStream, error.InputOutput => 0,
            else => err,
        };
    }
    pub fn interruptChar(session: *Session) u8 {
        const t = posix.tcgetattr(session.master.handle) catch return 0x7f;
        return t.cc[@backingInt(posix.V.INTR)];
    }
    pub fn cooked(session: *Session) bool {
        const t = posix.tcgetattr(session.master.handle) catch return false;
        // 9term's rawon uses isecho, independent of canonical mode.
        return t.lflag.ECHO;
    }
};
test {
    _ = @import("conpty.zig");
}

// 9term and win already display locally edited text. Keep the PTY's
// normal echo settings for child programs and consume only matching echo.
pub const Echo = struct {
    bytes: std.ArrayList(u8) = .empty,
    pos: usize = 0,
    const limit = 1 << 20;

    pub fn expect(e: *Echo, a: Alloc, data: Str) !void {
        if (e.pos != 0) {
            e.bytes.replaceRangeAssumeCapacity(0, e.pos, &.{});
            e.pos = 0;
        }
        if (data.len > limit - e.bytes.items.len) e.bytes.clearRetainingCapacity();
        if (data.len <= limit) try e.bytes.appendSlice(a, data);
    }
    pub fn cancel(e: *Echo, data: []u8) usize {
        var i: usize = 0;
        while (i < data.len and e.pos < e.bytes.items.len) : (i += 1) {
            const next = e.bytes.items[e.pos];
            if (data[i] == next) {
                e.pos += 1;
            } else if (next == '\n' and data[i] == '\r') {
                continue;
            } else if (data[i] == 8) {
                if (std.mem.startsWith(u8, data[i..], "\x08 \x08")) i += 2;
            } else {
                e.pos = e.bytes.items.len;
                break;
            }
        }
        if (i > 0) std.mem.copyForwards(u8, data, data[i..]);
        return data.len - i;
    }
};

test "PTY cancels split echo and stops at the first byte of program output" {
    const t = std.testing;
    var e: Echo = .{};
    defer e.bytes.deinit(t.allocator);
    try e.expect(t.allocator, "aβ\n");
    var first = "a\xce".*;
    try t.expectEqual(0, e.cancel(&first));
    try e.expect(t.allocator, "c\n");
    var second = "\xb2\r\nc\nreply".*;
    const n = e.cancel(&second);
    try t.expectEqualStrings("reply", second[0..n]);
    try e.expect(t.allocator, "unexpected");
    var plain = "text".*;
    try t.expectEqual(plain.len, e.cancel(&plain));
    var rest = "unexpected".*;
    try t.expectEqual(rest.len, e.cancel(&rest));
}
