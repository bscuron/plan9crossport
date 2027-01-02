// Blocking, byte-oriented command streams. Unlike the general threaded
// backend these can be arbitrary inherited descriptors (including sockets
// and pseudo-files), so unexpected errno values must be ordinary I/O errors.
const std = @import("std");
const Io = std.Io;
const posix = std.posix;
const windows = @import("builtin").os.tag == .windows;
const Str = []const u8;

// NT relative opens bypass Win32 DOS device parsing. Map bare NUL names
// explicitly so tee cannot create a hidden regular file in the cwd.
pub fn nullDevice(path: Str) ?Str {
    if (!windows) return null;
    if (std.mem.findScalar(u8, path, '/') != null or std.mem.findScalar(u8, path, '\\') != null) return null;
    const stem = std.mem.sliceTo(path, '.');
    if (std.ascii.eqlIgnoreCase(std.mem.trimEnd(u8, stem, " "), "NUL")) return "\\\\.\\NUL";
    return null;
}

/// Open a literal command input, preserving errno for perror and %r.
/// On BSD a closed /dev/fd/N (or a symlink to it) returns EBADF, which
/// the general open wrapper treats as a bug in its directory handle.
pub fn openInput(io: Io, path: [:0]const u8) !Io.File {
    return openCommandInput(io, path, true);
}

/// read and sum diagnose directories as failed reads. Request a non-directory
/// handle on Windows because NtReadFile can report a generic I/O error there.
pub fn openData(io: Io, path: [:0]const u8) !Io.File {
    return openCommandInput(io, path, !windows);
}

fn openCommandInput(io: Io, path: [:0]const u8, allow_directory: bool) !Io.File {
    if (@import("builtin").link_libc and !windows) {
        const fd = std.c.openat(posix.AT.FDCWD, path.ptr, .{ .ACCMODE = .RDONLY });
        if (fd < 0) return error.NativeOpenFailed;
        return .{ .handle = fd, .flags = .{ .nonblocking = false } };
    }
    // NT opens the working directory for an empty relative name.
    if (path.len == 0) return error.FileNotFound;
    return Io.Dir.cwd().openFile(io, nullDevice(path) orelse path, .{ .allow_directory = allow_directory });
}

pub fn restorePipe(io: Io) void {
    if (comptime posix.Sigaction != void and @hasField(posix.SIG, "PIPE")) {
        if (io.vtable == Io.Threaded.global_single_threaded.io().vtable) {
            const threaded: *Io.Threaded = @ptrCast(@alignCast(io.userdata.?));
            if (threaded.have_signal_handler) posix.sigaction(.PIPE, &threaded.old_sig_pipe, null);
        }
    }
}

fn failure(code: posix.E, writing: bool) anyerror {
    return switch (code) {
        .INTR => error.Interrupted,
        .AGAIN => error.WouldBlock,
        .BADF => if (writing) error.NotOpenForWriting else error.NotOpenForReading,
        .INVAL => error.InvalidArgument,
        .ISDIR => error.IsDir,
        .PIPE => error.BrokenPipe,
        .NOSPC => error.NoSpaceLeft,
        .DQUOT => error.DiskQuota,
        .FBIG => error.FileTooBig,
        .NXIO => error.NoDevice,
        .NODEV => error.NoSuchDevice,
        .ACCES => error.AccessDenied,
        .PERM => error.PermissionDenied,
        .NOMEM => error.OutOfMemory,
        .CONNRESET => error.ConnectionResetByPeer,
        .NOTCONN => error.SocketNotConnected,
        .DESTADDRREQ => error.DestinationAddressRequired,
        .CONNABORTED => error.ConnectionAborted,
        .CONNREFUSED => error.ConnectionRefused,
        .NETUNREACH => error.NetworkUnreachable,
        .HOSTUNREACH => error.HostUnreachable,
        .NOBUFS => error.NoBufferSpace,
        .TIMEDOUT => error.Timeout,
        else => error.InputOutput,
    };
}

pub fn read(io: Io, file: Io.File, buf: []u8) !usize {
    if (windows) return @import("winbyteio.zig").read(io, file, buf);
    const n = posix.system.read(file.handle, buf.ptr, buf.len);
    const code = posix.errno(n);
    if (code != .SUCCESS) return failure(code, false);
    if (n == 0) return error.EndOfStream;
    return @intCast(n);
}

pub fn write(io: Io, file: Io.File, bytes: Str) !usize {
    if (windows) return @import("winbyteio.zig").write(io, file, bytes);
    const n = posix.system.write(file.handle, bytes.ptr, bytes.len);
    const code = posix.errno(n);
    if (code != .SUCCESS) return failure(code, true);
    return @intCast(n);
}

// lib9 p9write returns the count already written if a later call fails.
// echo diagnoses only an initial failure, while cat requires a full count.
pub fn writeAll(io: Io, file: Io.File, bytes: Str) !void {
    var rest = bytes;
    while (rest.len != 0) {
        const n = try write(io, file, rest);
        if (n == 0) return error.InputOutput;
        rest = rest[n..];
    }
}

pub fn echo(io: Io, line: Str) !void {
    if (line.len == 0) return;
    const n = try write(io, .stdout(), line);
    if (n > 0) writeAll(io, .stdout(), line[n..]) catch {};
}

// These commands deliberately ignore failed prints, as their C callers do.
// Keeping a bounded writer also avoids retaining all of cleanname's output.
pub const Output = struct {
    io: Io,
    interface: Io.Writer,

    pub fn init(io: Io, buf: []u8) Output {
        return .{ .io = io, .interface = .{ .buffer = buf, .vtable = &.{ .drain = drain } } };
    }

    fn drain(w: *Io.Writer, data: []const Str, splat: usize) Io.Writer.Error!usize {
        const self: *Output = @fieldParentPtr("interface", w);
        writeAll(self.io, .stdout(), w.buffered()) catch {};
        w.end = 0;
        var total: usize = 0;
        for (data, 0..) |bytes, i| {
            const repeat = if (i == data.len - 1) splat else 1;
            for (0..repeat) |_| writeAll(self.io, .stdout(), bytes) catch {};
            total += repeat * bytes.len;
        }
        return total;
    }
};
