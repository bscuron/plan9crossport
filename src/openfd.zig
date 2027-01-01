// The plan9port openfd reply is a complete Ropenfd frame followed by one
// byte carrying a Unix socket descriptor. Clients then use normal file I/O.
const std = @import("std");
const Io = std.Io;
const posix = std.posix;
const net = Io.net;

pub const supported = switch (@import("builtin").os.tag) {
    .linux, .openbsd, .freebsd, .netbsd, .dragonfly, .macos => true,
    else => false,
};

pub fn pair(io: Io) ![2]net.Stream {
    // Io.net.Socket.createPair accepts only Internet address families.
    var fds: [2]posix.fd_t = undefined;
    const flags = if (@import("builtin").os.tag == .macos) 0 else posix.SOCK.CLOEXEC;
    if (posix.errno(posix.system.socketpair(posix.AF.UNIX, posix.SOCK.STREAM | flags, 0, &fds)) != .SUCCESS)
        return error.SocketPairFailed;
    var ends: [2]net.Stream = undefined;
    for (&ends, fds) |*stream, fd| stream.* = .{ .socket = .{ .handle = fd, .address = undefined } };
    errdefer for (ends) |stream| stream.close(io);
    if (flags == 0) for (fds) |fd| {
        if (posix.errno(posix.system.fcntl(fd, posix.F.SETFD, @as(usize, posix.FD_CLOEXEC))) != .SUCCESS)
            return error.CloseOnExec;
    };
    return ends;
}

pub fn send(out: *net.Stream.Writer, end: net.Stream) !void {
    const fd = end.socket.handle;
    var bytes: [net.cmsg.space(@sizeOf(posix.fd_t))]u8 align(net.cmsg_align) = @splat(0);
    const header: *align(net.cmsg_align) posix.cmsghdr = @ptrCast(&bytes);
    header.* = .{ .len = net.cmsg.len(@sizeOf(posix.fd_t)), .level = posix.SOL.SOCKET, .type = posix.SCM.RIGHTS };
    @memcpy(net.cmsg.data(header), std.mem.asBytes(&fd));
    out.control = &bytes;
    defer out.control = &.{};
    try out.interface.writeByte(0);
    try out.interface.flush();
}

// The accompanying control message contains the process-local handle.
// The numeric unixfd field in Ropenfd belongs to the sender.
pub fn receive(io: Io, stream: net.Stream) !Io.File {
    var control: [net.cmsg.space(@sizeOf(posix.fd_t))]u8 align(net.cmsg_align) = undefined;
    var byte: [1]u8 = undefined;
    var buffers = [_][]u8{&byte};
    const read = try stream.readWithControl(io, &buffers, &control);
    if (read.data_len == 0 and read.control_len == 0) return error.UnexpectedEof;
    var messages = net.cmsg.Iterator{ .control = control[0..read.control_len] };
    var file: ?Io.File = null;
    errdefer if (file) |f| f.close(io);
    var invalid = read.control_truncated or read.data_len != 1 or byte[0] != 0;
    while (messages.next()) |msg| {
        if (msg.header.level != posix.SOL.SOCKET or msg.header.type != posix.SCM.RIGHTS) continue;
        var fds = std.mem.window(u8, msg.data, @sizeOf(posix.fd_t), @sizeOf(posix.fd_t));
        while (fds.next()) |bytes| {
            if (bytes.len != @sizeOf(posix.fd_t)) return error.InvalidDescriptor;
            const f = Io.File{ .handle = std.mem.bytesToValue(posix.fd_t, bytes), .flags = .{ .nonblocking = false } };
            if (file == null) {
                file = f;
            } else {
                f.close(io);
                invalid = true;
            }
        }
    }
    if (invalid) return error.InvalidDescriptor;
    const result = file orelse return error.MissingDescriptor;
    if (posix.errno(posix.system.fcntl(result.handle, posix.F.SETFD, @as(usize, posix.FD_CLOEXEC))) != .SUCCESS)
        return error.CloseOnExec;
    return result;
}

test "openfd transfers a connected descriptor on its own control byte" {
    if (!supported) return error.SkipZigTest;
    const t = std.testing;
    const io = t.io;
    const transport = try pair(io);
    defer for (transport) |stream| stream.close(io);
    const ends = try pair(io);
    defer for (ends) |stream| stream.close(io);
    var frame: [32]u8 = undefined;
    var writer = transport[0].writer(io, &frame);
    try send(&writer, ends[1]);

    var bytes: [net.cmsg.space(@sizeOf(posix.fd_t))]u8 align(net.cmsg_align) = undefined;
    var byte: [1]u8 = undefined;
    var buffers = [_][]u8{&byte};
    const read = try transport[1].readWithControl(io, &buffers, &bytes);
    try t.expectEqual(1, read.data_len);
    try t.expectEqual(0, byte[0]);
    var messages = net.cmsg.Iterator{ .control = bytes[0..read.control_len] };
    const control = messages.next().?;
    try t.expectEqual(posix.SOL.SOCKET, control.header.level);
    try t.expectEqual(posix.SCM.RIGHTS, control.header.type);
    const fd = std.mem.bytesToValue(posix.fd_t, control.data);
    const received = net.Stream{ .socket = .{ .handle = fd, .address = undefined } };
    defer received.close(io);
    var sender = ends[0].writer(io, &.{});
    try sender.interface.writeAll("x");
    try t.expectEqual(1, try received.read(io, &buffers));
    try t.expectEqual('x', byte[0]);
}

test "openfd receiver accepts the control byte only with a descriptor" {
    if (!supported) return error.SkipZigTest;
    const t = std.testing;
    const io = t.io;
    const transport = try pair(io);
    defer for (transport) |stream| stream.close(io);
    var writer = transport[0].writer(io, &.{});
    try writer.interface.writeAll("\x00");
    try t.expectError(error.MissingDescriptor, receive(io, transport[1]));
    const ends = try pair(io);
    defer for (ends) |stream| stream.close(io);
    var frame: [32]u8 = undefined;
    writer = transport[0].writer(io, &frame);
    try send(&writer, ends[1]);
    const file = try receive(io, transport[1]);
    defer file.close(io);
    try file.writeStreamingAll(io, "hello");
    var buf: [5]u8 = undefined;
    var slices = [_][]u8{&buf};
    try t.expectEqual(5, try ends[0].read(io, &slices));
    try t.expectEqualStrings("hello", &buf);
}
