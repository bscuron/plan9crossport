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

fn announceTcp(io: std.Io, ip: net.IpAddress) !net.Socket {
    if (windows or ip.getPort() == 0)
        return (try ip.listen(io, .{ .kernel_backlog = 8, .reuse_address = ip.getPort() != 0 })).socket;

    // Io's POSIX reuse_address also sets SO_REUSEPORT, allowing two
    // announcements on the same address to receive each other's calls.
    const T = std.Io.Threaded;
    const sys = posix.system;
    var addr: T.PosixAddress = undefined;
    const len = T.addressToPosix(&ip, &addr);
    const rc = sys.socket(addr.any.family, posix.SOCK.STREAM, 0);
    switch (posix.errno(rc)) {
        .SUCCESS => {},
        .MFILE => return error.ProcessFdQuotaExceeded,
        .NFILE => return error.SystemFdQuotaExceeded,
        .AFNOSUPPORT => return error.AddressFamilyUnsupported,
        else => |e| return posix.unexpectedErrno(e),
    }
    const socket = net.Socket{ .handle = @intCast(rc), .address = ip };
    errdefer socket.close(io);
    const one: i32 = 1;
    _ = sys.setsockopt(socket.handle, posix.SOL.SOCKET, posix.SO.REUSEADDR, @ptrCast(&one), @sizeOf(i32));
    switch (posix.errno(sys.bind(socket.handle, &addr.any, len))) {
        .SUCCESS => {},
        .ACCES, .PERM => return error.AccessDenied,
        .ADDRINUSE => return error.AddressInUse,
        .ADDRNOTAVAIL => return error.AddressUnavailable,
        else => |e| return posix.unexpectedErrno(e),
    }
    switch (posix.errno(sys.listen(socket.handle, 8))) {
        .SUCCESS => return socket,
        .ADDRINUSE => return error.AddressInUse,
        else => |e| return posix.unexpectedErrno(e),
    }
}

/// Caller owns the socket. Stream listeners publish a connection directory,
/// while an announced datagram socket leaves dir untouched.
pub fn p9announce(io: std.Io, addr: Str, dir: *[NETPATHLEN]u8) !net.Socket {
    const listener = switch (try @import("dialparse.zig").parse(io, std.mem.sliceTo(addr, 0))) {
        .tcp => |ip| try announceTcp(io, ip),
        .udp => |ip| return ip.bind(io, .{ .mode = .dgram, .protocol = .udp }),
        .unix => |path| (try @import("post9p.zig").listenUnix(io, path, .{ .kernel_backlog = 8 })).socket,
    };
    putfd(dir, listener.handle);
    return listener;
}

/// Wait for one call. The listening socket remains open.
pub fn p9listen(io: std.Io, dir: Str, newdir: *[NETPATHLEN]u8) !net.Stream {
    const fd = try connectionFd(dir);
    if (windows) {
        var startup: [512]u8 align(8) = undefined;
        if (Win.WSAStartup(0x202, &startup) != 0) return error.NetworkDown;
    }
    defer if (windows) {
        _ = Win.WSACleanup();
    };
    // Directory strings may name closed descriptors or datagram sockets.
    // Validate before entering the Io backend, which assumes a stream.
    const local = try address(fd, false);
    if (!std.mem.eql(u8, try protocol(fd), "tcp")) return error.SocketNotListening;
    const unix = local.family == posix.AF.UNIX;
    const socket = try io.vtable.netAccept(io.userdata, fd, if (windows) .{ .mode = .stream, .protocol = if (unix) null else .tcp });
    if (!unix) {
        const one: i32 = 1;
        const api = if (windows) Win else posix.system;
        _ = api.setsockopt(socket.handle, posix.IPPROTO.TCP, posix.TCP.NODELAY, @ptrCast(&one), @sizeOf(i32));
    }
    putfd(newdir, socket.handle);
    return .{ .socket = socket };
}

/// Duplicate the descriptor named by the call directory. As in announce.c,
/// cfd is ignored and may be closed immediately after this call.
pub fn p9accept(cfd: Handle, dir: Str) !Handle {
    _ = cfd;
    const file = std.Io.File{ .handle = try connectionFd(dir), .flags = .{ .nonblocking = false } };
    return (try @import("fileio.zig").p9dup(file, null)).handle;
}

const Win = struct {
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
    if (windows) {
        var startup: [512]u8 align(8) = undefined;
        if (Win.WSAStartup(0x202, &startup) != 0) return error.NetworkDown;
    }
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
    _ = try tmp.dir.statFile(t.io, "call", .{});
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
