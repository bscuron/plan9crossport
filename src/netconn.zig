// lib9/getnetconn.c and the connection directory syntax from announce.c.
const std = @import("std");
const net = std.Io.net;
const posix = std.posix;
const windows = @import("builtin").os.tag == .windows;
const Handle = net.Socket.Handle;
const Alloc = std.mem.Allocator;
const Str = []const u8;
const Sockaddr = posix.sockaddr;
const unknown = "unknown";

pub const NetConnInfo = struct {
    dir: Str,
    root: Str = "/net",
    spec: Str = unknown,
    lsys: Str,
    lserv: Str,
    rsys: Str,
    rserv: Str,
    laddr: Str,
    raddr: Str,
    arena: std.heap.ArenaAllocator,
};

pub fn freenetconninfo(info: ?*NetConnInfo) void {
    const n = info orelse return;
    n.arena.deinit();
    n.* = undefined;
}

fn connectionFd(directory: Str) !Handle {
    const dir = std.mem.sliceTo(directory, 0);
    const prefix = "/dev/fd/";
    if (!std.mem.startsWith(u8, dir, prefix)) return error.NoSuchConnection;
    const n = @import("strtol.zig").number(dir[prefix.len..], true);
    if (n.rest.len != 0) return error.NoSuchConnection;
    if (windows) {
        if (n.value == 0 or n.value > std.math.maxInt(isize)) return error.NoSuchConnection;
        return @ptrFromInt(@as(usize, @intCast(n.value)));
    }
    const fd: i32 = @bitCast(@as(u32, @truncate(n.value)));
    if (fd < 0) return error.NoSuchConnection;
    return fd;
}

pub const NETPATHLEN = 40;
pub const p9dialparse = @import("dialparse.zig").p9dialparse;

fn putfd(dir: *[NETPATHLEN]u8, fd: Handle) void {
    _ = std.fmt.bufPrint(dir, "/dev/fd/{d}\x00", .{if (windows) @intFromPtr(fd) else fd}) catch unreachable;
}

fn announceTcp(io: std.Io, ip: net.IpAddress, reuse: bool) !net.Socket {
    if (!reuse)
        return (try ip.listen(io, .{ .kernel_backlog = 8, .reuse_address = reuse })).socket;

    // Io's POSIX reuse_address also sets SO_REUSEPORT, allowing two
    // announcements on the same address to receive each other's calls.
    const socket = try @import("tcpbind.zig").bind(io, ip);
    errdefer socket.close(io);
    switch (posix.errno(posix.system.listen(socket.handle, 8))) {
        .SUCCESS => return socket,
        .ADDRINUSE => return error.AddressInUse,
        else => |e| return posix.unexpectedErrno(e),
    }
}

// Zig's Windows network backend opens AFD handles directly. Winsock cannot
// query their endpoints. Keep IP announcements and calls in Winsock for the
// entire /dev/fd lifetime, including duplicates returned by p9accept.
// Unix listeners still belong to the Io backend used by post9p.
pub const Announcement = if (!windows) net.Socket else struct {
    handle: Handle,
    address: net.IpAddress,
    winsock: bool,

    pub fn asSocket(self: @This()) net.Socket {
        return .{ .handle = self.handle, .address = self.address };
    }

    pub fn close(self: @This(), io: std.Io) void {
        if (self.winsock) Win.release(self.handle) else self.asSocket().close(io);
    }
};

pub const Call = if (!windows) net.Stream else struct {
    socket: net.Socket,
    winsock: bool,

    pub fn close(self: @This(), io: std.Io) void {
        if (self.winsock) Win.release(self.socket.handle) else self.socket.close(io);
    }

    pub fn reader(self: @This(), io: std.Io, buf: []u8) net.Stream.Reader {
        return (net.Stream{ .socket = self.socket }).reader(io, buf);
    }

    pub fn writer(self: @This(), io: std.Io, buf: []u8) net.Stream.Writer {
        return (net.Stream{ .socket = self.socket }).writer(io, buf);
    }
};

/// Caller owns the socket. Stream listeners publish a connection directory,
/// while an announced datagram socket leaves dir untouched.
pub fn p9announce(io: std.Io, addr: Str, dir: *[NETPATHLEN]u8) !Announcement {
    const parsed = try p9dialparse(io, addr);
    if (windows) {
        const listener = switch (parsed.address) {
            .tcp => |ip| try Win.announce(ip, true, parsed.port != 0),
            .udp => |ip| return Win.announce(ip, false, false),
            .unix => |path| blk: {
                const socket = (try @import("post9p.zig").listenUnix(io, path, .{ .kernel_backlog = 8 })).socket;
                break :blk Announcement{ .handle = socket.handle, .address = undefined, .winsock = false };
            },
        };
        putfd(dir, listener.handle);
        return listener;
    }
    const listener = switch (parsed.address) {
        .tcp => |ip| try announceTcp(io, ip, parsed.port != 0),
        .udp => |ip| return ip.bind(io, .{ .mode = .dgram, .protocol = .udp }),
        .unix => |path| (try @import("post9p.zig").listenUnix(io, path, .{ .kernel_backlog = 8 })).socket,
    };
    putfd(dir, listener.handle);
    return listener;
}

/// Wait for one call. The listening socket remains open.
pub fn p9listen(io: std.Io, dir: Str, newdir: *[NETPATHLEN]u8) !Call {
    const fd = try connectionFd(dir);
    if (windows) {
        const call = try Win.wait(io, fd);
        putfd(newdir, call.socket.handle);
        return call;
    }
    // Directory strings may name closed descriptors or datagram sockets.
    // Validate before entering the Io backend, which assumes a stream.
    const local = try address(fd, false);
    if (!std.mem.eql(u8, try protocol(fd), "tcp")) return error.SocketNotListening;
    const unix = local.family == posix.AF.UNIX;
    const socket = try io.vtable.netAccept(io.userdata, fd, {});
    if (!unix) {
        const one: i32 = 1;
        _ = posix.system.setsockopt(socket.handle, posix.IPPROTO.TCP, posix.TCP.NODELAY, @ptrCast(&one), @sizeOf(i32));
    }
    putfd(newdir, socket.handle);
    return .{ .socket = socket };
}

/// Duplicate the descriptor named by the call directory. As in announce.c,
/// cfd is ignored and may be closed immediately after this call.
/// Copy the original Call, replace socket.handle with this result and
/// use Call.close to release the duplicate, including its Winsock reference.
pub fn p9accept(cfd: Handle, dir: Str) !Handle {
    _ = cfd;
    const fd = try connectionFd(dir);
    if (windows) if (try Win.duplicate(fd)) |copy| return copy;
    const file = std.Io.File{ .handle = fd, .flags = .{ .nonblocking = false } };
    return (try @import("fileio.zig").p9dup(file, null)).handle;
}

const Win = struct {
    const invalid = std.os.windows.INVALID_HANDLE_VALUE;
    const flags = 1 | 0x80; // WSA_FLAG_OVERLAPPED | WSA_FLAG_NO_HANDLE_INHERIT
    const ProtocolInfo = [628]u8; // WSAPROTOCOL_INFOW
    extern "ws2_32" fn WSASocketW(i32, i32, i32, ?*ProtocolInfo, u32, u32) callconv(.winapi) Handle;
    extern "ws2_32" fn WSADuplicateSocketW(Handle, u32, *ProtocolInfo) callconv(.winapi) i32;
    extern "ws2_32" fn closesocket(Handle) callconv(.winapi) i32;
    extern "ws2_32" fn bind(Handle, *const Sockaddr, i32) callconv(.winapi) i32;
    extern "ws2_32" fn listen(Handle, i32) callconv(.winapi) i32;
    extern "ws2_32" fn accept(Handle, *Sockaddr, *i32) callconv(.winapi) Handle;
    extern "ws2_32" fn WSAGetLastError() callconv(.winapi) i32;

    fn startup() !void {
        var data: [512]u8 align(8) = undefined;
        if (WSAStartup(0x202, &data) != 0) return error.NetworkDown;
    }

    fn release(fd: Handle) void {
        _ = closesocket(fd);
        _ = WSACleanup();
    }

    fn announce(ip: net.IpAddress, tcp: bool, reuse: bool) !Announcement {
        try startup();
        errdefer _ = WSACleanup();
        var addr: std.Io.Threaded.PosixAddress = undefined;
        var len: i32 = @intCast(std.Io.Threaded.addressToPosix(&ip, &addr));
        const kind: i32 = if (tcp) posix.SOCK.STREAM else posix.SOCK.DGRAM;
        const fd = WSASocketW(addr.any.family, kind, 0, null, 0, flags);
        if (fd == invalid) return error.SocketCreationFailed;
        errdefer _ = closesocket(fd);
        if (reuse) _ = setsockopt(fd, posix.SOL.SOCKET, posix.SO.REUSEADDR, &@as(i32, 1), 4);
        if (bind(fd, &addr.any, len) != 0) return switch (WSAGetLastError()) {
            10048 => error.AddressInUse,
            10049 => error.AddressUnavailable,
            10013 => error.AccessDenied,
            else => error.BindFailed,
        };
        if (tcp and listen(fd, 8) != 0) return error.ListenFailed;
        len = @sizeOf(@TypeOf(addr));
        if (getsockname(fd, &addr.any, &len) != 0) return error.NotSocket;
        return .{ .handle = fd, .address = std.Io.Threaded.addressFromPosix(&addr), .winsock = true };
    }

    fn wait(io: std.Io, fd: Handle) !Call {
        try startup();
        errdefer _ = WSACleanup();
        const network = protocol(fd) catch {
            const socket = try io.vtable.netAccept(io.userdata, fd, .{ .mode = .stream, .protocol = null });
            _ = WSACleanup();
            return .{ .socket = socket, .winsock = false };
        };
        if (!std.mem.eql(u8, network, "tcp")) return error.SocketNotListening;
        var addr: std.Io.Threaded.PosixAddress = undefined;
        var len: i32 = @sizeOf(@TypeOf(addr));
        const client = accept(fd, &addr.any, &len);
        if (client == invalid) return error.AcceptFailed;
        _ = setsockopt(client, posix.IPPROTO.TCP, posix.TCP.NODELAY, &@as(i32, 1), 4);
        return .{ .socket = .{ .handle = client, .address = std.Io.Threaded.addressFromPosix(&addr) }, .winsock = true };
    }

    fn duplicate(fd: Handle) !?Handle {
        try startup();
        errdefer _ = WSACleanup();
        var info: ProtocolInfo align(4) = undefined;
        if (WSADuplicateSocketW(fd, std.os.windows.GetCurrentProcessId(), &info) != 0) {
            if (WSAGetLastError() != 10038) return error.DupFailed;
            _ = WSACleanup();
            return null;
        }
        const copy = WSASocketW(-1, -1, -1, &info, 0, flags);
        if (copy == invalid) return error.DupFailed;
        return copy;
    }
    extern "ws2_32" fn setsockopt(Handle, i32, i32, *const i32, i32) callconv(.winapi) i32;
    extern "ws2_32" fn WSAStartup(u16, *anyopaque) callconv(.winapi) i32;
    extern "ws2_32" fn WSACleanup() callconv(.winapi) i32;
    extern "ws2_32" fn getsockname(Handle, *Sockaddr, *i32) callconv(.winapi) i32;
    extern "ws2_32" fn getpeername(Handle, *Sockaddr, *i32) callconv(.winapi) i32;
    extern "ws2_32" fn getsockopt(Handle, i32, i32, *i32, *i32) callconv(.winapi) i32;
};

fn address(fd: Handle, comptime peer: bool) !Sockaddr.storage {
    // Unbound Unix sockets can return just the family with no path.
    var addr = std.mem.zeroes(Sockaddr.storage);
    const api = if (windows) Win else posix.system;
    const query = if (peer) api.getpeername else api.getsockname;
    var len: if (windows) i32 else posix.socklen_t = @sizeOf(Sockaddr.storage);
    if (query(fd, @ptrCast(&addr), &len) != 0)
        return if (peer) error.NotConnected else error.NotSocket;
    return addr;
}

fn protocol(fd: Handle) !Str {
    var kind: i32 = 0;
    var len: if (windows) i32 else posix.socklen_t = @sizeOf(i32);
    const api = if (windows) Win else posix.system;
    if (api.getsockopt(fd, posix.SOL.SOCKET, posix.SO.TYPE, @ptrCast(&kind), &len) != 0)
        return error.UnknownNetwork;
    return switch (kind) {
        posix.SOCK.STREAM => "tcp",
        posix.SOCK.DGRAM => "udp",
        else => error.UnknownNetwork,
    };
}

const Endpoint = struct { system: Str = unknown, service: Str = unknown, addr: Str };

fn convert(a: Alloc, addr: *const Sockaddr.storage, network: Str) !Endpoint {
    var port: u16 = undefined;
    const system: Str = switch (addr.family) {
        posix.AF.UNIX => {
            const un: *const Sockaddr.un = @ptrCast(addr);
            const path = std.mem.sliceTo(&un.path, 0);
            return .{ .addr = try std.fmt.allocPrint(a, "unix!{f}", .{@import("utf.zig").fmtString(path)}) };
        },
        posix.AF.INET => blk: {
            const v4: *const Sockaddr.in = @ptrCast(addr);
            port = std.mem.bigToNative(u16, v4.port);
            if (v4.addr == 0) break :blk "*";
            const b = std.mem.asBytes(&v4.addr);
            break :blk try std.fmt.allocPrint(a, "{d}.{d}.{d}.{d}", .{ b[0], b[1], b[2], b[3] });
        },
        posix.AF.INET6 => blk: {
            const v6: *const Sockaddr.in6 = @ptrCast(addr);
            port = std.mem.bigToNative(u16, v6.port);
            if (std.mem.allEqual(u8, &v6.addr, 0)) break :blk "*";
            // Use the same host spelling as getnetconn.c, especially for
            // mixed IPv4/IPv6 notation that varies across platforms.
            if (!windows and @import("builtin").link_libc) {
                const api = struct {
                    extern "c" fn inet_ntop(c_int, *const anyopaque, [*]u8, posix.socklen_t) ?[*:0]const u8;
                };
                var buf: [46]u8 = undefined;
                const text = api.inet_ntop(posix.AF.INET6, &v6.addr, &buf, buf.len) orelse return error.InvalidAddress;
                break :blk try a.dupe(u8, std.mem.span(text));
            }
            const text = net.Ip6Address.Unresolved{ .bytes = v6.addr, .interface_name = null };
            break :blk try std.fmt.allocPrint(a, "{f}", .{text});
        },
        else => return error.UnknownSocketFamily,
    };
    const service = try std.fmt.allocPrint(a, "{d}", .{port});
    return .{
        .system = system,
        .service = service,
        .addr = try std.fmt.allocPrint(a, "{s}!{s}!{s}", .{ network, system, service }),
    };
}

/// Resolve both ends of an existing connected socket. A supplied directory
/// takes precedence over fd. The caller keeps ownership of the descriptor.
/// On Windows the handle must refer to a Winsock socket.
pub fn getnetconninfo(alloc: Alloc, directory: ?Str, fd: Handle) !NetConnInfo {
    const handle = if (directory) |dir| try connectionFd(dir) else fd;
    if (windows) try Win.startup();
    defer if (windows) {
        _ = Win.WSACleanup();
    };
    const local = try address(handle, false);
    const remote = try address(handle, true);
    const network = if (local.family == posix.AF.UNIX) "unix" else try protocol(handle);
    var arena = std.heap.ArenaAllocator.init(alloc);
    errdefer arena.deinit();
    const a = arena.allocator();
    const l = try convert(a, &local, network);
    const r = try convert(a, &remote, network);
    const dir = try std.fmt.allocPrint(a, "/dev/fd/{d}", .{if (windows) @intFromPtr(handle) else handle});
    return .{
        .arena = arena,
        .dir = dir,
        .lsys = l.system,
        .lserv = l.service,
        .rsys = r.system,
        .rserv = r.service,
        .laddr = l.addr,
        .raddr = r.addr,
    };
}

test "getnetconninfo resolves connected localhost sockets with swapped peer addresses" {
    const t = std.testing;
    if (windows) return error.SkipZigTest;
    const ip = try net.IpAddress.parse("127.0.0.1", 0);
    var listener = try ip.listen(t.io, .{});
    defer listener.deinit(t.io);
    try t.expectError(error.NotConnected, getnetconninfo(t.allocator, null, listener.socket.handle));
    const client = try listener.socket.address.connect(t.io, .{ .mode = .stream });
    defer client.close(t.io);
    const server = try listener.accept(t.io);
    defer server.close(t.io);
    var left = try getnetconninfo(t.allocator, null, client.socket.handle);
    defer freenetconninfo(&left);
    var right = try getnetconninfo(t.allocator, null, server.socket.handle);
    defer freenetconninfo(&right);
    try t.expectEqualStrings("/net", left.root);
    try t.expectEqualStrings("unknown", left.spec);
    try t.expectEqualStrings("127.0.0.1", left.rsys);
    try t.expectEqualStrings(left.laddr, right.raddr);
    try t.expectEqualStrings(right.laddr, left.raddr);
    try t.expectEqualStrings(left.rserv, right.lserv);
    try t.expect(std.mem.startsWith(u8, left.laddr, "tcp!127.0.0.1!"));
    var by_dir = try getnetconninfo(t.allocator, left.dir, server.socket.handle);
    defer freenetconninfo(&by_dir);
    try t.expectEqualStrings(left.laddr, by_dir.laddr);
}

test "connection directories parse base zero and reject trailing junk" {
    const t = std.testing;
    try t.expectEqual(try connectionFd("/dev/fd/10"), try connectionFd("/dev/fd/012"));
    try t.expectEqual(try connectionFd("/dev/fd/10"), try connectionFd("/dev/fd/0xa"));
    for ([_]Str{ "10", "/net/tcp/4", "/dev/fd/-1", "/dev/fd/1a", "/dev/fd/09" }) |name|
        try t.expectError(error.NoSuchConnection, connectionFd(name));
    freenetconninfo(null);
}

test "Unix socket pairs use unknown systems and services" {
    if (!@import("openfd.zig").supported) return error.SkipZigTest;
    const t = std.testing;
    const ends = try @import("openfd.zig").pair(t.io);
    defer for (ends) |end| end.close(t.io);
    var info = try getnetconninfo(t.allocator, null, ends[0].socket.handle);
    defer freenetconninfo(&info);
    try t.expectEqualStrings("unknown", info.lsys);
    try t.expectEqualStrings("unknown", info.rserv);
    try t.expectEqualStrings("unix!", info.raddr);
    try t.expectEqualStrings("unix!", info.laddr);
}

test "IPv6 formatting handles wildcards and unbracketed service addresses" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var storage = std.mem.zeroes(Sockaddr.storage);
    const addr: *Sockaddr.in6 = @ptrCast(&storage);
    addr.family = posix.AF.INET6;
    addr.port = std.mem.nativeToBig(u16, 564);
    const any = try convert(arena.allocator(), &storage, "tcp");
    try t.expectEqualStrings("tcp!*!564", any.addr);
    addr.addr[15] = 1;
    const loopback = try convert(arena.allocator(), &storage, "udp");
    try t.expectEqualStrings("udp!::1!564", loopback.addr);
}

test "Winsock connected UDP socket on loopback" {
    if (!windows) return error.SkipZigTest;
    const t = std.testing;
    const api = struct {
        extern "ws2_32" fn socket(i32, i32, i32) callconv(.winapi) Handle;
        extern "ws2_32" fn closesocket(Handle) callconv(.winapi) i32;
        extern "ws2_32" fn connect(Handle, *const Sockaddr.in, i32) callconv(.winapi) i32;
    };
    var startup: [512]u8 align(8) = undefined;
    try t.expectEqual(0, Win.WSAStartup(0x202, &startup));
    defer _ = Win.WSACleanup();
    const fd = api.socket(posix.AF.INET, posix.SOCK.DGRAM, 0);
    try t.expect(fd != std.os.windows.INVALID_HANDLE_VALUE);
    defer _ = api.closesocket(fd);
    // UDP connect sets the peer address without sending any packets.
    const endpoint = Sockaddr.in{ .port = std.mem.nativeToBig(u16, 564), .addr = std.mem.nativeToBig(u32, 0x7f000001) };
    try t.expectEqual(0, api.connect(fd, &endpoint, @sizeOf(Sockaddr.in)));
    var info = try getnetconninfo(t.allocator, null, fd);
    defer freenetconninfo(&info);
    try t.expectEqualStrings("udp!127.0.0.1!564", info.raddr);
}

test "announce listen accept and close original call on loopback" {
    const t = std.testing;
    var dir: [NETPATHLEN]u8 = undefined;
    var call: [NETPATHLEN]u8 = undefined;
    try t.expectError(error.NoSuchConnection, p9listen(t.io, "/net/tcp", &call));
    const listener = try p9announce(t.io, "tcp!127.0.0.1!0", &dir);
    defer listener.close(t.io);
    try t.expectEqual(listener.handle, try connectionFd(&dir));
    const client = try listener.address.connect(t.io, .{ .mode = .stream });
    defer client.close(t.io);
    const dup = blk: {
        const pending = try p9listen(t.io, &dir, &call);
        defer pending.close(t.io);
        try t.expectEqual(pending.socket.handle, try connectionFd(&call));
        if (!windows) {
            var val: i32 = 0;
            var len: posix.socklen_t = @sizeOf(i32);
            try t.expectEqual(0, posix.system.getsockopt(pending.socket.handle, posix.IPPROTO.TCP, posix.TCP.NODELAY, @ptrCast(&val), &len));
            try t.expect(val != 0); // OpenBSD returns a bit mask.
        }
        try t.expectError(error.NoSuchConnection, p9accept(listener.handle, "bad"));
        var accepted = pending;
        accepted.socket.handle = try p9accept(listener.handle, &call);
        break :blk accepted;
    };
    defer dup.close(t.io);
    var wb: [8]u8 = undefined;
    var rb: [8]u8 = undefined;
    var out = client.writer(t.io, &wb);
    var in = dup.reader(t.io, &rb);
    try out.interface.writeByte('Z');
    try out.interface.flush();
    try t.expectEqual('Z', try in.interface.takeByte());
    var info = try getnetconninfo(t.allocator, null, dup.socket.handle);
    defer freenetconninfo(&info);
    try t.expectEqualStrings("127.0.0.1", info.rsys);
}

test "UDP announce leaves the directory unchanged" {
    const t = std.testing;
    var dir: [NETPATHLEN]u8 = @splat('X');
    const socket = try p9announce(t.io, "udp!127.0.0.1!0", &dir);
    defer socket.close(t.io);
    try t.expect(socket.address.getPort() != 0);
    try t.expect(std.mem.allEqual(u8, &dir, 'X'));
    putfd(&dir, socket.handle);
    try t.expectError(error.SocketNotListening, p9listen(t.io, &dir, &dir));
}

test "Unix announce can reopen a stale socket and listen through its directory" {
    if (!net.has_unix_sockets) return error.SkipZigTest;
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fs.path.join(t.allocator, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path, "call" });
    defer t.allocator.free(path);
    const name = try std.mem.concat(t.allocator, u8, &.{ "unix!", path });
    defer t.allocator.free(name);
    var dir: [NETPATHLEN]u8 = undefined;
    const first = try p9announce(t.io, name, &dir);
    first.close(t.io);
    _ = try @import("post9p.zig").socketInode(t.io, path);
    const listener = try p9announce(t.io, name, &dir);
    defer listener.close(t.io);
    const endpoint = try net.UnixAddress.init(path);
    const client = try endpoint.connect(t.io);
    defer client.close(t.io);
    const pending = try p9listen(t.io, &dir, &dir);
    defer pending.close(t.io);
    try t.expectEqual(pending.socket.handle, try connectionFd(&dir));
}

test "explicit TCP announcements reuse the address without sharing the port" {
    if (windows) return error.SkipZigTest;
    const t = std.testing;
    var dir: [NETPATHLEN]u8 = undefined;
    const first = try p9announce(t.io, "tcp!127.0.0.1!0", &dir);
    first.close(t.io);
    var buf: [64]u8 = undefined;
    const addr = try std.fmt.bufPrint(&buf, "tcp!127.0.0.1!{d}", .{first.address.getPort()});
    const listener = try p9announce(t.io, addr, &dir);
    defer listener.close(t.io);
    try t.expectError(error.AddressInUse, p9announce(t.io, addr, &dir));
}

test "announce tests the original service number before truncating the port" {
    if (!@import("openfd.zig").supported) return error.SkipZigTest;
    const t = std.testing;
    for ([_]Str{ "tcp!127.0.0.1!65536", "tcp!127.0.0.1!-65536" }) |addr| {
        var dir: [NETPATHLEN]u8 = undefined;
        const listener = try p9announce(t.io, addr, &dir);
        defer listener.close(t.io);
        try t.expect(listener.address.getPort() != 0);
        var enabled: i32 = 0;
        var len: posix.socklen_t = @sizeOf(i32);
        try t.expect(posix.system.getsockopt(listener.handle, posix.SOL.SOCKET, posix.SO.REUSEADDR, @ptrCast(&enabled), &len) == 0);
        try t.expect(enabled != 0);
    }
}

test "Winsock IP calls retain endpoint metadata after the listener and call close" {
    if (!windows) return error.SkipZigTest;
    const t = std.testing;
    const api = struct {
        extern "ws2_32" fn connect(Handle, *const Sockaddr, i32) callconv(.winapi) i32;
    };
    var dir: [NETPATHLEN]u8 = undefined;
    const dup = blk: {
        const listener = try p9announce(t.io, "tcp!127.0.0.1!0", &dir);
        defer listener.close(t.io);
        const client = Win.WSASocketW(posix.AF.INET, posix.SOCK.STREAM, 0, null, 0, Win.flags);
        try t.expect(client != Win.invalid);
        defer _ = Win.closesocket(client);
        var addr: std.Io.Threaded.PosixAddress = undefined;
        const len = std.Io.Threaded.addressToPosix(&listener.address, &addr);
        try t.expectEqual(0, api.connect(client, &addr.any, @intCast(len)));
        const pending = try p9listen(t.io, &dir, &dir);
        defer pending.close(t.io);
        var copy = pending;
        copy.socket.handle = try p9accept(listener.handle, &dir);
        break :blk copy;
    };
    defer dup.close(t.io);
    var info = try getnetconninfo(t.allocator, null, dup.socket.handle);
    defer freenetconninfo(&info);
    try t.expectEqualStrings("127.0.0.1", info.lsys);
    try t.expectEqualStrings("127.0.0.1", info.rsys);
}
