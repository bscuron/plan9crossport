const std = @import("std");
const Io = std.Io;
const Str = []const u8;

fn copy(in: *Io.Reader, out: *Io.Writer) anyerror!void {
    while (true) {
        const data = in.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => return,
            else => return err,
        };
        try out.writeAll(data);
        try out.flush();
        in.toss(data.len);
    }
}

pub fn relay(io: Io, stream: Io.net.Stream, input: *Io.Reader, output: *Io.Writer, wait: bool) !void {
    var rb: [8192]u8 = undefined;
    var wb: [8192]u8 = undefined;
    var r = stream.reader(io, &rb);
    var w = stream.writer(io, &wb);
    try exchange(io, input, output, &r.interface, &w.interface, wait);
}

fn exchange(io: Io, input: *Io.Reader, output: *Io.Writer, remote_in: *Io.Reader, remote_out: *Io.Writer, wait: bool) !void {
    const Result = union(enum) { local: anyerror!void, remote: anyerror!void };
    var storage: [2]Result = undefined;
    var group = Io.Select(Result).init(io, &storage);
    defer group.cancelDiscard();
    try group.concurrent(.local, copy, .{ input, remote_out });
    try group.concurrent(.remote, copy, .{ remote_in, output });
    while (true) switch (try group.await()) {
        .remote => |result| return result,
        .local => |result| {
            try result;
            if (!wait) return;
        },
    };
}

const dial = @import("dialparse.zig");

pub fn connect(io: Io, endpoint: dial.Address) !Io.net.Stream {
    return connectFrom(io, endpoint, null);
}

pub fn connectFrom(io: Io, endpoint: dial.Address, local: ?Str) !Io.net.Stream {
    switch (endpoint) {
        .unix => |path| {
            if (local != null) return error.InvalidLocalAddress;
            const socket = try Io.net.UnixAddress.init(path);
            return socket.connect(io);
        },
        .tcp, .udp => |ip| {
            const wildcard = switch (ip) {
                inline else => |value| std.mem.allEqual(u8, &value.bytes, 0),
            };
            if (wildcard) return error.InvalidDialAddress;
            const mode: Io.net.Socket.Mode = if (endpoint == .udp) .dgram else .stream;
            const source = local orelse {
                const stream = try ip.connect(io, .{ .mode = mode });
                errdefer stream.close(io);
                if (mode == .stream) try noDelay(io, stream.socket);
                return stream;
            };
            const bind_ip = switch (try dial.parse(io, source)) {
                .unix => return error.InvalidLocalAddress,
                .tcp, .udp => |addr| addr,
            };
            if (std.meta.activeTag(ip) != std.meta.activeTag(bind_ip)) return error.AddressFamilyUnsupported;
            const socket = if (@import("openfd.zig").supported and mode == .stream and bind_ip.getPort() != 0)
                try bindTcpPort(io, bind_ip)
            else
                try bind_ip.bind(io, .{ .mode = mode, .allow_broadcast = mode == .dgram });
            errdefer socket.close(io);
            try connectBound(io, socket, ip);
            if (mode == .stream) try noDelay(io, socket);
            return .{ .socket = socket };
        },
    }
}

// Only TCP with an explicit local port requests SO_REUSEADDR. This must
// happen before bind, which Io.net currently combines with socket creation.
fn bindTcpPort(io: Io, ip: Io.net.IpAddress) !Io.net.Socket {
    const p = std.posix;
    const flags = if (@import("builtin").os.tag == .macos) 0 else p.SOCK.CLOEXEC;
    const family = Io.Threaded.posixAddressFamily(&ip);
    const fd = while (true) {
        const result = p.system.socket(family, p.SOCK.STREAM | flags, 0);
        switch (p.errno(result)) {
            .SUCCESS => break @as(p.socket_t, @intCast(result)),
            .INTR => try io.checkCancel(),
            .AFNOSUPPORT => return error.AddressFamilyUnsupported,
            .MFILE => return error.ProcessFdQuotaExceeded,
            .NFILE => return error.SystemFdQuotaExceeded,
            .NOBUFS, .NOMEM => return error.SystemResources,
            else => |err| return p.unexpectedErrno(err),
        }
    };
    const socket = Io.net.Socket{ .handle = fd, .address = ip };
    errdefer socket.close(io);
    if (flags == 0 and p.errno(p.system.fcntl(fd, p.F.SETFD, @as(usize, p.FD_CLOEXEC))) != .SUCCESS)
        return error.CloseOnExec;
    const one: i32 = 1;
    p.setsockopt(fd, p.SOL.SOCKET, p.SO.REUSEADDR, std.mem.asBytes(&one)) catch {};
    var addr: Io.Threaded.PosixAddress = undefined;
    const len = Io.Threaded.addressToPosix(&ip, &addr);
    while (true) switch (p.errno(p.system.bind(fd, &addr.any, len))) {
        .SUCCESS => return socket,
        .INTR => try io.checkCancel(),
        .ACCES, .PERM => return error.AccessDenied,
        .ADDRINUSE => return error.AddressInUse,
        .ADDRNOTAVAIL => return error.AddressUnavailable,
        else => |err| return p.unexpectedErrno(err),
    };
}

// lib9 enables TCP_NODELAY on both locally bound and ordinary dials.
// A rejected socket option does not invalidate a successful connection.
fn noDelay(io: Io, socket: Io.net.Socket) Io.Cancelable!void {
    var one: i32 = 1;
    const posix = std.posix;
    if (@import("builtin").os.tag == .windows) {
        const win = std.os.windows;
        const option = win.AFD.SOCKOPT_INFO{
            .mode = .set,
            .level = posix.IPPROTO.TCP,
            .optname = posix.TCP.NODELAY,
            .optval = @ptrCast(&one),
            .optlen = @sizeOf(i32),
        };
        _ = try io.operate(.{ .device_io_control = .{
            .file = .{ .handle = socket.handle, .flags = .{ .nonblocking = true } },
            .code = win.IOCTL.AFD.SOCKOPT,
            .in = std.mem.asBytes(&option),
        } });
    } else {
        posix.setsockopt(socket.handle, posix.IPPROTO.TCP, posix.TCP.NODELAY, std.mem.asBytes(&one)) catch {};
    }
}

// Io.net.connect always creates its own socket. Connect the one already
// bound above using the same backend as Io.Threaded.
fn connectBound(io: Io, socket: Io.net.Socket, ip: Io.net.IpAddress) !void {
    const T = Io.Threaded;
    if (@import("builtin").os.tag == .windows) {
        const win = std.os.windows;
        const Request = extern struct { reserved: [3]usize = @splat(0), address: T.PosixAddress };
        var req = Request{ .address = undefined };
        const len = T.addressToPosix(&ip, &req.address);
        const response = try io.operate(.{ .device_io_control = .{
            .file = .{ .handle = socket.handle, .flags = .{ .nonblocking = true } },
            .code = win.IOCTL.AFD.CONNECT,
            .in = std.mem.asBytes(&req)[0 .. @offsetOf(Request, "address") + len],
        } });
        switch (response.device_io_control.u.Status) {
            .SUCCESS => return,
            .CONNECTION_REFUSED => return error.ConnectionRefused,
            .INSUFFICIENT_RESOURCES => return error.SystemResources,
            .CANCELLED => return error.Canceled,
            else => |status| return win.unexpectedStatus(status),
        }
    }
    const posix = std.posix;
    var address: T.PosixAddress = undefined;
    const len = T.addressToPosix(&ip, &address);
    while (true) switch (posix.errno(posix.system.connect(socket.handle, &address.any, len))) {
        .SUCCESS, .ISCONN => return,
        .INTR => try io.checkCancel(),
        .ACCES, .PERM => return error.AccessDenied,
        .ADDRNOTAVAIL => return error.AddressUnavailable,
        .CONNREFUSED => return error.ConnectionRefused,
        .CONNRESET => return error.ConnectionResetByPeer,
        .HOSTUNREACH => return error.HostUnreachable,
        .NETUNREACH => return error.NetworkUnreachable,
        .TIMEDOUT => return error.Timeout,
        else => |err| return posix.unexpectedErrno(err),
    };
}

fn usage() u8 {
    std.debug.print("usage: dial [-e] addr\n", .{});
    return 1;
}
pub fn run(io: Io, self: Str, argv: []const [:0]const u8, out: *Io.Writer) !u8 {
    var args = argv;
    var wait = false;
    while (args.len > 0 and args[0].len > 1 and std.mem.startsWith(u8, args[0], "-")) {
        const arg = args[0];
        args = args[1..];
        if (std.mem.eql(u8, arg, "--")) break;
        for (arg[1..]) |flag| if (flag == 'e') {
            wait = true;
        } else return usage();
    }
    if (args.len != 1) return usage();
    const endpoint = dial.parse(io, args[0]) catch |err| {
        std.debug.print("{s}: dial: ", .{self});
        dial.report(args[0], err);
        return 1;
    };
    var buf: [8192]u8 = undefined;
    var in = Io.File.stdin().readerStreaming(io, &buf);
    // lib9 tries ORDWR before connecting a Unix socket. Both directions
    // share the open file offset, so use streaming I/O even for disk files.
    if (endpoint == .unix) {
        if (Io.Dir.cwd().openFile(io, endpoint.unix, .{ .mode = .read_write })) |file| {
            defer file.close(io);
            var rb: [8192]u8 = undefined;
            var wb: [8192]u8 = undefined;
            var r = file.readerStreaming(io, &rb);
            var w = file.writerStreaming(io, &wb);
            try exchange(io, &in.interface, out, &r.interface, &w.interface, wait);
            return 0;
        } else |err| if (err == error.Canceled) return err;
    }
    const stream = connect(io, endpoint) catch |err| {
        std.debug.print("{s}: dial: ", .{self});
        if (endpoint == .unix) std.debug.print("connect {s}: ", .{endpoint.unix});
        dial.report(args[0], err);
        return 1;
    };
    defer stream.close(io);
    try relay(io, stream, &in.interface, out, wait);
    return 0;
}
