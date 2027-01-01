const std = @import("std");
const Io = std.Io;

// Only TCP with an explicit local port requests SO_REUSEADDR. This must
// happen before bind, which Io.net currently combines with socket creation.
pub fn bind(io: Io, ip: Io.net.IpAddress) !Io.net.Socket {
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
        .SUCCESS => break,
        .INTR => try io.checkCancel(),
        .ACCES, .PERM => return error.AccessDenied,
        .ADDRINUSE => return error.AddressInUse,
        .ADDRNOTAVAIL => return error.AddressUnavailable,
        else => |err| return p.unexpectedErrno(err),
    };
    if (ip.getPort() != 0) return socket;
    // A nonzero service such as 65536 can still request an ephemeral
    // port after conversion to the 16-bit socket field.
    var actual_len = len;
    if (p.system.getsockname(fd, &addr.any, &actual_len) != 0) return error.GetSockNameFailed;
    return .{ .handle = fd, .address = Io.Threaded.addressFromPosix(&addr) };
}
