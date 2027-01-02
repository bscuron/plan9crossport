// Named Plan 9 services share the namespace resolution used by the 9p client.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Str = []const u8;
const Env = std.process.Environ.Map;

const windows = @import("builtin").os.tag == .windows;
const pipe = @import("win9pipe.zig");
// Only Unix-domain sockets can transfer descriptors after Ropenfd.
pub const SessionWriter = if (windows) Io.Writer else Io.net.Stream.Writer;
pub fn output(w: *SessionWriter) *Io.Writer {
    return if (windows) w else &w.interface;
}

pub const Service = struct {
    pipes: if (windows) ?pipe.Server else void = if (windows) null else {},
    listener: Io.net.Server,
    path: Str,
    allocator: Allocator,
    inode: Io.File.INode,

    pub fn deinit(s: *Service, io: Io) void {
        defer s.allocator.free(s.path);
        if (windows) if (s.pipes) |*server| return server.deinit();
        s.listener.deinit(io);
        const cwd = Io.Dir.cwd();
        const inode = socketInode(io, s.path) catch return;
        if (inode == s.inode) cwd.deleteFile(io, s.path) catch {};
    }

    /// Each session owns its stream for the duration of the callback. The
    /// context is shared and must be safe for concurrent client requests.
    pub fn run(s: *Service, io: Io, context: anytype, comptime session: anytype) !void {
        if (windows) if (s.pipes) |*server| return runListener(server, io, context, session);
        return runListener(&s.listener, io, context, session);
    }
};

fn runListener(listener: anytype, io: Io, context: anytype, comptime session: anytype) !void {
    const is_pipe = @TypeOf(listener) == *pipe.Server;
    const Worker = struct {
        fn serveClient(stream: if (is_pipe) Io.File else Io.net.Stream, task_io: Io, ctx: @TypeOf(context)) Io.Cancelable!void {
            defer stream.close(task_io);
            var rb: [8192 + 24]u8 = undefined;
            var wb: [8192 + 24]u8 = undefined;
            var r = if (is_pipe) stream.readerStreaming(task_io, &rb) else stream.reader(task_io, &rb);
            var w = if (is_pipe) stream.writerStreaming(task_io, &wb) else stream.writer(task_io, &wb);
            // Local openfd endpoints also send ancillary data after a frame.
            const stream_writer = @typeInfo(@TypeOf(session)).@"fn".param_types[2] == *Io.net.Stream.Writer;
            session(ctx, &r.interface, if (stream_writer) &w else &w.interface) catch return;
            w.interface.flush() catch return;
        }
    };
    var clients: Io.Group = .init;
    defer clients.cancel(io);
    while (true) {
        const stream = if (is_pipe) try listener.accept(io) else listener.accept(io) catch |err| switch (err) {
            error.ConnectionAborted => continue,
            else => return err,
        };
        clients.concurrent(io, Worker.serveClient, .{ stream, io, context }) catch |err| {
            stream.close(io);
            return err;
        };
    }
}

/// Plan 9 service listener for explicit Unix or TCP addresses.
/// TCP accepts numeric IPv4 and IPv6 addresses, localhost and *.
pub const Listener = union(enum) {
    unix: Service,
    tcp: Io.net.Server,

    pub fn init(io: Io, a: Allocator, address: Str) !Listener {
        if (std.mem.startsWith(u8, address, "unix!")) return .{ .unix = try listenPath(io, a, address[5..]) };
        if (!std.mem.startsWith(u8, address, "tcp!")) return error.BadAddress;
        const parts = std.mem.cutScalar(u8, address[4..], '!') orelse return error.BadAddress;
        const host = if (std.mem.eql(u8, parts[0], "*")) "0.0.0.0" else if (std.mem.eql(u8, parts[0], "localhost")) "127.0.0.1" else parts[0];
        const port: u16 = if (std.mem.eql(u8, parts[1], "9fs")) 564 else if (std.mem.eql(u8, parts[1], "venti")) 17034 else try std.fmt.parseInt(u16, parts[1], 10);
        const ip = try Io.net.IpAddress.parse(host, port);
        return .{ .tcp = try ip.listen(io, .{}) };
    }
    pub fn deinit(l: *Listener, io: Io) void {
        switch (l.*) {
            inline else => |*s| s.deinit(io),
        }
    }
    pub fn run(l: *Listener, io: Io, context: anytype, comptime session: anytype) !void {
        return switch (l.*) {
            .unix => |*s| s.run(io, context, session),
            .tcp => |*s| runListener(s, io, context, session),
        };
    }
};

pub fn validName(name: Str) bool {
    return !(name.len == 0 or std.mem.indexOfAny(u8, name, "/\\\x00") != null or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, ".."));
}

pub fn listen(io: Io, a: Allocator, user: Str, env: *const Env, name: Str) !Service {
    if (!windows) return listenSocket(io, a, user, env, name);
    const path = try servicePath(io, a, user, env, name);
    errdefer a.free(path);
    return .{ .pipes = try pipe.Server.listen(path), .listener = undefined, .inode = 0, .path = path, .allocator = a };
}

// Raw socket consumers (terminal snapshots and SFTP) do their own accept.
pub fn listenSocket(io: Io, a: Allocator, user: Str, env: *const Env, name: Str) !Service {
    return listenOwned(io, a, try servicePath(io, a, user, env, name));
}

fn servicePath(io: Io, a: Allocator, user: Str, env: *const Env, name: Str) !Str {
    if (!validName(name)) return error.BadServiceName;
    const namespace = try @import("namespace.zig").getns(io, a, user, env.get("NAMESPACE"), env.get("DISPLAY"));
    defer a.free(namespace);
    if (namespace.len == 0) return error.NamespaceNotSet;
    return std.fs.path.join(a, &.{ namespace, name });
}

pub fn listenPath(io: Io, a: Allocator, path: Str) !Service {
    if (path.len == 0 or std.mem.indexOfScalar(u8, path, 0) != null) return error.BadServiceName;
    return listenOwned(io, a, try a.dupe(u8, path));
}

// Windows represents a Unix socket as an AF_UNIX reparse point. Zig's
// stat kind alone cannot distinguish it from unrelated reparse points.
const WindowsSocket = struct {
    const win = std.os.windows;
    const net = win.ws2_32;
    const Address = net.sockaddr.un;
    const TagInfo = extern struct { attributes: win.FILE.ATTRIBUTE, tag: win.IO_REPARSE_TAG };
    extern "kernel32" fn GetFileInformationByHandleEx(win.HANDLE, u32, *TagInfo, u32) callconv(.winapi) i32;
    extern "ws2_32" fn WSAStartup(u16, *anyopaque) callconv(.winapi) i32;
    extern "ws2_32" fn WSACleanup() callconv(.winapi) i32;
    extern "ws2_32" fn WSAGetLastError() callconv(.winapi) i32;
    extern "ws2_32" fn socket(i32, i32, i32) callconv(.winapi) usize;
    extern "ws2_32" fn closesocket(usize) callconv(.winapi) i32;
    extern "ws2_32" fn connect(usize, *const Address, i32) callconv(.winapi) i32;

    fn isSocket(file: win.HANDLE) bool {
        var info: TagInfo = undefined;
        return GetFileInformationByHandleEx(file, 9, &info, @sizeOf(TagInfo)) != 0 and
            info.attributes.REPARSE_POINT and std.meta.eql(info.tag, win.IO_REPARSE_TAG.AF_UNIX);
    }

    // Use Winsock here because Zig's Windows UnixAddress.connect does
    // not report CONNECTION_REFUSED separately from unexpected errors.
    fn refused(path: Str) bool {
        var addr = Address{ .path = @splat(0) };
        if (path.len >= addr.path.len) return false;
        @memcpy(addr.path[0..path.len], path);
        var startup: [512]u8 align(8) = undefined;
        if (WSAStartup(0x202, &startup) != 0) return false;
        defer _ = WSACleanup();
        const sock = socket(net.AF.UNIX, net.SOCK.STREAM, 0);
        if (sock == std.math.maxInt(usize)) return false;
        defer _ = closesocket(sock);
        return connect(sock, &addr, @sizeOf(Address)) != 0 and WSAGetLastError() == 10061;
    }
};

/// Inspect the socket itself. Following a Windows AF_UNIX reparse point
/// as an ordinary file can fail with IO_REPARSE_TAG_NOT_HANDLED. Check
/// its tag and inode on the same handle so unrelated files are rejected.
pub fn socketInode(io: Io, path: Str) !Io.File.INode {
    const cwd = Io.Dir.cwd();
    if (@import("builtin").os.tag == .windows) {
        const file = try cwd.openFile(io, path, .{ .follow_symlinks = false });
        defer file.close(io);
        if (!WindowsSocket.isSocket(file.handle)) return error.NotSocket;
        return (try file.stat(io)).inode;
    }
    const stat = try cwd.statFile(io, path, .{ .follow_symlinks = false });
    if (stat.kind != .unix_domain_socket) return error.NotSocket;
    return stat.inode;
}

fn listenOwned(io: Io, a: Allocator, path: Str) !Service {
    errdefer a.free(path);
    var listener = try listenUnix(io, path, .{});
    errdefer listener.deinit(io);
    return .{ .listener = listener, .path = path, .allocator = a, .inode = try socketInode(io, path) };
}

/// Bind a Unix socket, recovering stale paths without taking ownership of
/// the name. A raw lib9 announce leaves the path behind when closed.
pub fn listenUnix(io: Io, path: Str, options: Io.net.UnixAddress.ListenOptions) !Io.net.Server {
    if (@import("builtin").os.tag == .openbsd and path.len >= 104) return error.NameTooLong;
    const address = try Io.net.UnixAddress.init(path);
    return address.listen(io, options) catch |err| retry: {
        if (err != error.AddressInUse) return err;
        // Match lib9/announce.c for stale Unix sockets. Never follow a
        // symlink, replace a regular file or assume a busy listener is dead.
        const cwd = Io.Dir.cwd();
        const before = socketInode(io, path) catch return err;
        if (@import("builtin").os.tag == .windows) {
            if (!WindowsSocket.refused(path)) return err;
        } else if (address.connect(io)) |stream| {
            stream.close(io);
            return err;
        } else |why| switch (why) {
            error.ConnectionRefused => {},
            error.Canceled => return error.Canceled,
            else => return err,
        }
        const current = socketInode(io, path) catch return err;
        if (current != before) return err;
        try cwd.deleteFile(io, path);
        break :retry try address.listen(io, options);
    };
}

pub fn serve(io: Io, a: Allocator, user: Str, env: *const Env, name: Str, context: anytype, comptime session: anytype) !void {
    var service = try listen(io, a, user, env, name);
    defer service.deinit(io);
    try service.run(io, context, session);
}

test "namespace service accepts simultaneous clients and unposts on cancellation" {
    if (!windows and !Io.net.has_unix_sockets) return error.SkipZigTest;
    const t = std.testing;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var env = Env.init(t.allocator);
    defer env.deinit();
    var path: [Io.Dir.max_path_bytes]u8 = undefined;
    const len = try std.process.currentPath(io, &path);
    const ns = try std.fs.path.join(t.allocator, &.{ path[0..len], t.TmpDir.parent_dir_path, &tmp.sub_path });
    defer t.allocator.free(ns);
    if (!windows and ns.len > 95) return error.SkipZigTest;
    try env.put("NAMESPACE", ns);
    try t.expectError(error.BadServiceName, listen(io, t.allocator, "user", &env, "../file"));
    const Host = struct {
        fn session(_: void, in: *Io.Reader, out: *Io.Writer) !void {
            const byte = try in.takeByte();
            try out.writeByte(byte);
        }
        fn run(s: *Service) !void {
            try s.run(t.io, {}, session);
        }
    };
    {
        var service = try listen(io, t.allocator, "user", &env, "echo");
        defer service.deinit(io);
        try t.expectError(error.AddressInUse, listen(io, t.allocator, "user", &env, "echo"));
        var task = try io.concurrent(Host.run, .{&service});
        defer task.cancel(io) catch {};
        const address = if (windows) service.path else try Io.net.UnixAddress.init(service.path);
        const idle = if (windows) try pipe.connect(io, address) else try address.connect(io);
        defer idle.close(io);
        const active = if (windows) try pipe.connect(io, address) else try address.connect(io);
        defer active.close(io);
        var buf: [64]u8 = undefined;
        var out = if (windows) active.writerStreaming(io, &buf) else active.writer(io, &buf);
        try out.interface.writeByte('x');
        try out.interface.flush();
        var in = if (windows) active.readerStreaming(io, &buf) else active.reader(io, &buf);
        try t.expectEqual('x', try in.interface.takeByte());
    }
    try t.expectError(error.FileNotFound, tmp.dir.statFile(io, "echo", .{ .follow_symlinks = false }));
}

test "TCP listeners accept an explicit loopback address" {
    const t = std.testing;
    var l = try Listener.init(t.io, t.allocator, "tcp!127.0.0.1!0");
    defer l.deinit(t.io);
    try t.expect(l.tcp.socket.address.getPort() != 0);
    try t.expectError(error.BadAddress, Listener.init(t.io, t.allocator, "tcp!localhost"));
}

test "repost a refused Unix socket without replacing other files" {
    if (!Io.net.has_unix_sockets) return error.SkipZigTest;
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fs.path.join(t.allocator, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path, "acme" });
    defer t.allocator.free(path);
    const address = try Io.net.UnixAddress.init(path);
    const inode = blk: {
        var old = try address.listen(t.io, .{});
        defer old.deinit(t.io);
        break :blk try socketInode(t.io, path);
    };
    try t.expectEqual(inode, try socketInode(t.io, path));
    var current = try listenPath(t.io, t.allocator, path);
    current.deinit(t.io);
    try t.expectError(error.FileNotFound, socketInode(t.io, path));
    try tmp.dir.writeFile(t.io, .{ .sub_path = "acme", .data = "keep" });
    try t.expectError(error.NotSocket, socketInode(t.io, path));
    try t.expectError(error.AddressInUse, listenPath(t.io, t.allocator, path));
    var buf: [8]u8 = undefined;
    try t.expectEqualStrings("keep", try tmp.dir.readFile(t.io, "acme", &buf));
}
