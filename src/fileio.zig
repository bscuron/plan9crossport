// File and descriptor operations from lib9.
const std = @import("std");
const Io = std.Io;

const windows = @import("builtin").os.tag == .windows;
const posix = std.posix;

pub const OREAD = 0;
pub const OWRITE = 1;
pub const ORDWR = 2;
pub const OEXEC = 3;
pub const OTRUNC = 16;
pub const OCEXEC = 32;
pub const ORCLOSE = 64;
pub const ODIRECT = 128;
pub const ONONBLOCK = 256;
pub const OEXCL = 0x1000;
pub const OLOCK = 0x2000;
pub const OAPPEND = 0x4000;
pub const DMDIR = 0x80000000;

/// As in lib9/open.c, ORCLOSE removes the name immediately. Close the
/// returned descriptor with File.close, including for directory opens.
pub fn p9open(io: Io, dir: Io.Dir, name: []const u8, mode: u32) !Io.File {
    return openAt(io, dir, name, mode, .open);
}

pub fn p9create(io: Io, dir: Io.Dir, name: []const u8, mode: u32, perm: u32) !Io.File {
    return openAt(io, dir, name, mode, .{ .create = perm });
}

/// The lib9 opentemp interface accepts open flags. Reserve the new name
/// exclusively with those flags so an intervening path replacement cannot
/// redirect the open to another file.
pub fn opentemp(io: Io, dir: Io.Dir, template: []u8, mode: u32) !Io.File {
    const candidate = try @import("path.zig").TempName.init(template);
    for (0..128) |_| {
        const name = try candidate.next(io);
        return openAt(io, dir, name, mode, .temporary) catch |err| switch (err) {
            error.PathAlreadyExists => continue,
            else => return err,
        };
    }
    return error.PathAlreadyExists;
}

const Action = union(enum) { open, create: u32, temporary };

fn openAt(io: Io, dir: Io.Dir, name: []const u8, mode: u32, action: Action) !Io.File {
    const perm: ?u32 = switch (action) {
        .open => null,
        .create => |bits| bits,
        .temporary => 0o600,
    };
    const temporary = action == .temporary;
    const creating_dir = (perm orelse 0) & DMDIR != 0;
    const creating_file = perm != null and !creating_dir;
    const common: u32 = OCEXEC | ORCLOSE | OLOCK;
    const extra: u32 = if (creating_file and !temporary) OEXCL else ONONBLOCK;
    if (creating_dir) {
        if (mode & ~common != OREAD) return error.BadDirectoryMode;
    } else if (mode & ~(common | 3 | OTRUNC | ODIRECT | OAPPEND | extra) != 0 or mode & 3 == OEXEC) {
        return error.UnsupportedMode;
    }
    if (std.mem.findScalar(u8, name, 0) != null) return error.BadPathName;
    if (creating_dir) {
        try dir.createDir(io, name, if (windows) .default_dir else .fromMode(@intCast(perm.? & 0o777)));
    }
    const file = if (windows)
        try openWindows(io, dir, name, if (temporary) mode | OEXCL else mode, creating_file, temporary)
    else
        try openPosix(io, dir, name, mode, if (creating_file) perm else null, temporary);
    if (mode & ORCLOSE != 0) {
        // remove(3) accepts either a file or an empty directory. Failure
        // (for example a nonempty directory) does not invalidate the open.
        dir.deleteFile(io, name) catch |err| switch (err) {
            error.IsDir => dir.deleteDir(io, name) catch {},
            else => {},
        };
    }
    return file;
}

fn openPosix(io: Io, dir: Io.Dir, name: []const u8, mode: u32, perm: ?u32, temporary: bool) !Io.File {
    const access = mode & 3;
    var flags: posix.O = .{
        .ACCMODE = @fromBackingInt(@intCast(access)),
        .CREAT = perm != null,
        .TRUNC = (perm != null and !temporary) or mode & OTRUNC != 0,
        .EXCL = temporary or mode & OEXCL != 0,
        .APPEND = mode & OAPPEND != 0,
        .NONBLOCK = mode & ONONBLOCK != 0,
        .CLOEXEC = mode & OCEXEC != 0,
    };
    // u.h defines O_DIRECT as zero on systems without it.
    if (@hasField(posix.O, "DIRECT")) flags.DIRECT = mode & ODIRECT != 0;
    const fd = try posix.openat(dir.handle, name, flags, @intCast((perm orelse 0) & 0o7777));
    errdefer if (temporary) dir.deleteFile(io, name) catch {};
    var file = Io.File{ .handle = fd, .flags = .{ .nonblocking = flags.NONBLOCK } };
    errdefer file.close(io);
    if (mode & OLOCK != 0) {
        // Plan 9 uses nonblocking POSIX record locks, which are distinct
        // from the BSD flock locks used by Io.File.tryLock on Unix.
        var lock = std.mem.zeroes(posix.Flock);
        lock.type = if (access == OREAD) posix.F.RDLCK else posix.F.WRLCK;
        switch (posix.errno(posix.system.fcntl(fd, posix.F.SETLK, @intFromPtr(&lock)))) {
            .SUCCESS => {},
            .ACCES, .AGAIN => return error.WouldBlock,
            else => return error.LockFailed,
        }
    }
    // lib9 passes FD_CLOEXEC to F_SETFL, which clears append and
    // nonblocking status after open. Set close-on-exec at open time too.
    if (flags.CLOEXEC and (flags.APPEND or flags.NONBLOCK or mode & ODIRECT != 0)) {
        if (posix.errno(posix.system.fcntl(fd, posix.F.SETFL, @as(usize, posix.FD_CLOEXEC))) == .SUCCESS)
            file.flags.nonblocking = false;
    }
    return file;
}

/// GENERIC_WRITE lacks READ_ATTRIBUTES, which Windows needs for a full
/// file.stat even though OWRITE permits querying metadata. Keep READ_DATA
/// separate. APPEND_DATA without WRITE_DATA makes the kernel position
/// each append, including writes from independent handles.
fn openSpecialWindows(dir: Io.Dir, name: []const u8, mode: u32, create: bool, append: bool) !Io.File {
    const w = std.os.windows;
    const wide = try Io.Threaded.sliceToPrefixedFileW(dir.handle, name, .{});
    const path = wide.span();
    var handle: w.HANDLE = undefined;
    var result: w.IO_STATUS_BLOCK = undefined;
    const disposition: w.FILE.CREATE_DISPOSITION = if (create)
        (if (mode & OEXCL != 0) .CREATE else .OVERWRITE_IF)
    else if (append and mode & OTRUNC != 0) .OVERWRITE else .OPEN;
    switch (w.ntdll.NtCreateFile(
        &handle,
        .{
            .GENERIC = .{ .WRITE = mode & 3 == OWRITE and !append },
            .SPECIFIC = .{ .FILE = .{ .READ_DATA = mode & 3 != OWRITE, .APPEND_DATA = append, .READ_ATTRIBUTES = true } },
            .STANDARD = .{ .SYNCHRONIZE = true },
        },
        &.{
            .RootDirectory = if (Io.Dir.path.isAbsoluteWindowsWtf16(path)) null else dir.handle,
            .ObjectName = @constCast(&w.UNICODE_STRING.init(path)),
        },
        &result,
        null,
        .{ .NORMAL = true },
        .VALID_FLAGS,
        disposition,
        .{ .NON_DIRECTORY_FILE = true, .IO = .SYNCHRONOUS_NONALERT },
        null,
        0,
    )) {
        .SUCCESS => return .{ .handle = handle, .flags = .{ .nonblocking = false } },
        .OBJECT_NAME_COLLISION => return error.PathAlreadyExists,
        .OBJECT_NAME_NOT_FOUND, .OBJECT_PATH_NOT_FOUND => return error.FileNotFound,
        .FILE_IS_A_DIRECTORY => return error.IsDir,
        .ACCESS_DENIED => return error.AccessDenied,
        .SHARING_VIOLATION => return error.FileBusy,
        else => return error.InputOutput,
    }
}

// LockFileEx takes a byte range. Cover the whole file and fail immediately,
// as lib9 does with an F_SETLK lock of length zero.
fn lockWindows(file: Io.File, shared: bool) !void {
    const w = std.os.windows;
    const api = struct {
        const Overlapped = extern struct {
            internal: usize = 0,
            high: usize = 0,
            offset: u64 = 0,
            event: ?w.HANDLE = null,
        };
        extern "kernel32" fn LockFileEx(w.HANDLE, u32, u32, u32, u32, *Overlapped) callconv(.winapi) i32;
    };
    var op: api.Overlapped = .{};
    const fail_immediately = 1;
    const exclusive = 2;
    const flags: u32 = if (shared) fail_immediately else fail_immediately | exclusive;
    if (api.LockFileEx(file.handle, flags, 0, 0xffffffff, 0x7fffffff, &op) == 0)
        return switch (w.GetLastError()) {
            .LOCK_VIOLATION => error.WouldBlock,
            else => error.LockFailed,
        };
}

/// Open an existing file without following a final symlink and immediately
/// take a shared reader or exclusive writer lock. Keep the native Unix flock
/// protocol, but use LockFileEx on Windows where Wine rejects Zig's NtLockFile.
pub fn openLockedNoFollow(io: Io, dir: Io.Dir, name: []const u8, writable: bool) !Io.File {
    const file = try dir.openFile(io, name, .{
        .mode = if (writable) .read_write else .read_only,
        .follow_symlinks = false,
        .lock = if (windows) .none else if (writable) .exclusive else .shared,
        .lock_nonblocking = true,
    });
    errdefer file.close(io);
    if (windows) try lockWindows(file, !writable);
    return file;
}

fn openWindows(io: Io, dir: Io.Dir, name: []const u8, mode: u32, create: bool, temporary: bool) !Io.File {
    if (mode & ONONBLOCK != 0) return error.UnsupportedMode;
    const access: Io.Dir.OpenFileOptions.Mode = switch (mode & 3) {
        OREAD => .read_only,
        OWRITE => .write_only,
        else => .read_write,
    };
    if ((!create or temporary) and mode & OTRUNC != 0 and access == .read_only) return error.AccessDenied;
    // Match the status flags left by lib9 after its OCEXEC handling.
    const append = access != .read_only and mode & (OAPPEND | OCEXEC) == OAPPEND;
    const file = if (access == .write_only or append or (temporary and access == .read_only))
        try openSpecialWindows(dir, name, mode, create, append)
    else if (create) blk: {
        const created = try dir.createFile(io, name, .{ .read = access == .read_write, .exclusive = mode & OEXCL != 0 });
        if (access != .read_only) break :blk created;
        defer created.close(io);
        break :blk try dir.openFile(io, name, .{});
    } else try dir.openFile(io, name, .{ .mode = access });
    errdefer if (temporary) dir.deleteFile(io, name) catch {};
    errdefer file.close(io);
    if (!append and !create and mode & OTRUNC != 0) try file.setLength(io, 0);
    if (mode & OLOCK != 0) try lockWindows(file, access == .read_only);
    return file;
}

const fdpass = @import("openfd.zig");
const Whence = @import("bio.zig").Whence;

/// Pass null (or -1 on Unix) to allocate a new descriptor. A successful
/// targeted duplication replaces the destination, including its file flags.
pub fn p9dup(file: Io.File, target: ?Io.File.Handle) !Io.File {
    if (windows) {
        if (target) |dest| {
            if (dest == file.handle) return file;
            return error.Unsupported;
        }
        const w = std.os.windows;
        const api = struct {
            extern "kernel32" fn DuplicateHandle(w.HANDLE, w.HANDLE, w.HANDLE, *w.HANDLE, u32, i32, u32) callconv(.winapi) i32;
        };
        var handle: w.HANDLE = undefined;
        const same_access = 2;
        if (api.DuplicateHandle(w.current_process, file.handle, w.current_process, &handle, 0, 0, same_access) == 0)
            return error.DuplicateFailed;
        return .{ .handle = handle, .flags = file.flags };
    }
    const dest = target orelse -1;
    if (dest == file.handle) {
        if (posix.errno(posix.system.fcntl(file.handle, posix.F.GETFD, @as(usize, 0))) != .SUCCESS)
            return error.BadDescriptor;
        return file;
    }
    const result = if (dest == -1) posix.system.dup(file.handle) else posix.system.dup2(file.handle, dest);
    switch (posix.errno(result)) {
        .SUCCESS => return .{ .handle = @intCast(result), .flags = file.flags },
        .BADF => return error.BadDescriptor,
        .MFILE => return error.ProcessFdQuotaExceeded,
        else => return error.DuplicateFailed,
    }
}

/// Reposition the shared open file description. DirectoryReader.seek
/// handles the opaque positions of directory streams.
pub fn p9seek(file: Io.File, offset: i64, whence: Whence) !i64 {
    const origin: u32 = switch (whence) {
        .start => 0,
        .current => 1,
        .end => 2,
    };
    if (windows) {
        const api = struct {
            extern "kernel32" fn GetFileType(std.os.windows.HANDLE) callconv(.winapi) u32;
            extern "kernel32" fn SetFilePointerEx(std.os.windows.HANDLE, i64, *i64, u32) callconv(.winapi) i32;
        };
        // SetFilePointerEx has undefined results for non-seekable handles.
        const file_type_pipe = 3;
        if (api.GetFileType(file.handle) == file_type_pipe) return error.Unseekable;
        var position: i64 = undefined;
        if (api.SetFilePointerEx(file.handle, offset, &position, origin) == 0) return error.Unseekable;
        return position;
    }
    const builtin = @import("builtin");
    if (builtin.os.tag == .linux and !builtin.link_libc and @sizeOf(posix.system.syscall_arg_t) == 4) {
        var position: i64 = undefined;
        if (posix.errno(posix.system.llseek(file.handle, offset, &position, origin)) != .SUCCESS)
            return error.Unseekable;
        return position;
    }
    const lseek = if (posix.lfs64_abi) posix.system.lseek64 else posix.system.lseek;
    const position = lseek(file.handle, offset, @intCast(origin));
    if (posix.errno(position) != .SUCCESS) return error.Unseekable;
    return @intCast(position);
}

/// lib9/pipe.c uses a stream socket pair. Both ends can read and write.
pub fn p9pipe() ![2]Io.File {
    const fds = if (windows) blk: {
        // The client opens relative to the server handle. No pipe name
        // is published, and both ends use synchronous byte-stream I/O.
        var threaded: Io.Threaded = .init_single_threaded;
        defer threaded.deinit();
        break :blk try threaded.windowsCreatePipe(.{
            .server = .{ .mode = .{ .IO = .SYNCHRONOUS_NONALERT } },
            .client = .{ .mode = .{ .IO = .SYNCHRONOUS_NONALERT } },
            .inbound = true,
            .outbound = true,
        });
    } else blk: {
        if (!fdpass.supported) return error.Unsupported;
        var pair: [2]posix.fd_t = undefined;
        if (posix.errno(posix.system.socketpair(posix.AF.UNIX, posix.SOCK.STREAM, 0, &pair)) != .SUCCESS)
            return error.SocketPairFailed;
        break :blk pair;
    };
    var ends: [2]Io.File = undefined;
    for (&ends, fds) |*end, fd| end.* = .{ .handle = fd, .flags = .{ .nonblocking = false } };
    return ends;
}

fn stream(file: Io.File) Io.net.Stream {
    return .{ .socket = .{ .handle = file.handle, .address = undefined } };
}

pub fn sendfd(io: Io, socket: Io.File, file: Io.File) !void {
    if (!fdpass.supported) return error.Unsupported;
    var byte: [1]u8 = undefined;
    var writer = stream(socket).writer(io, &byte);
    try fdpass.send(&writer, stream(file));
}

pub fn recvfd(io: Io, socket: Io.File) !Io.File {
    if (!fdpass.supported) return error.Unsupported;
    return fdpass.recvfd(io, stream(socket));
}

/// Close a native file and report delayed write errors. DirectoryReader
/// owns its descriptor and closes it through DirectoryReader.close.
pub fn p9close(file: Io.File) !void {
    if (windows) {
        if (std.os.windows.ntdll.NtClose(file.handle) != .SUCCESS) return error.CloseFailed;
        return;
    }
    // Never retry close after EINTR: the number may already be reused.
    switch (posix.errno(posix.system.close(file.handle))) {
        .SUCCESS => {},
        .BADF => return error.BadDescriptor,
        .IO => return error.InputOutput,
        else => return error.CloseFailed,
    }
}

pub const p9write = write;
pub const readcons = @import("console.zig").readPrompt;

/// Read exactly one 9P record without buffering bytes of the next frame.
pub fn read9pmsg(io: Io, file: Io.File, buf: []u8) !usize {
    var reader = file.readerStreaming(io, &.{});
    return @import("ninep.zig").read9pmsg(&reader.interface, buf);
}

/// Read through short transfers. EOF before any data returns zero.
pub fn readn(io: Io, file: Io.File, buf: []u8) !usize {
    var total: usize = 0;
    while (total < buf.len) {
        const n = file.readStreaming(io, &.{buf[total..]}) catch |err| {
            if (total != 0 or err == error.EndOfStream) break;
            return err;
        };
        if (n == 0) break;
        total += n;
    }
    return total;
}

/// Plan 9 write retries short writes and reports an error only when
/// the first transfer fails. A zero-length transfer ends the loop.
pub fn write(io: Io, file: Io.File, data: []const u8) !usize {
    var total: usize = 0;
    while (total < data.len) {
        const n = file.writeStreaming(io, &.{}, &.{data[total..]}, 1) catch |err| {
            if (total != 0) break;
            return err;
        };
        if (n == 0) break;
        total += n;
    }
    return total;
}

test "readn and write retry short transfers and preserve progress on error" {
    const t = std.testing;
    const Fixture = struct {
        bytes: [5]u8 = undefined,
        offset: usize = 0,
        stop: usize,
        fail: bool,

        fn operate(userdata: ?*anyopaque, op: Io.Operation) Io.Cancelable!Io.Operation.Result {
            const self: *@This() = @ptrCast(@alignCast(userdata.?));
            const pos = self.offset;
            const left = @min(2, self.stop - pos);
            switch (op) {
                .file_read_streaming => |req| {
                    if (left == 0 and self.fail) return .{ .file_read_streaming = error.InputOutput };
                    const n = @min(left, req.data[0].len);
                    @memcpy(req.data[0][0..n], self.bytes[pos..][0..n]);
                    self.offset += n;
                    return .{ .file_read_streaming = n };
                },
                .file_write_streaming => |req| {
                    if (left == 0 and self.fail) return .{ .file_write_streaming = error.InputOutput };
                    const n = @min(left, req.data[0].len);
                    @memcpy(self.bytes[pos..][0..n], req.data[0][0..n]);
                    self.offset += n;
                    return .{ .file_write_streaming = n };
                },
                else => unreachable,
            }
        }
    };
    var vtable = Io.failing.vtable.*;
    vtable.operate = Fixture.operate;
    for ([_]bool{ true, false }) |fail| {
        for (0..6) |stop| {
            var fixture = Fixture{ .stop = stop, .fail = fail };
            const io = Io{ .userdata = &fixture, .vtable = &vtable };
            var buf: [5]u8 = undefined;
            const data = "a\x00bcd";
            if (stop == 0 and fail) {
                try t.expectError(error.InputOutput, write(io, .stdout(), data));
                try t.expectError(error.InputOutput, readn(io, .stdin(), &buf));
                continue;
            }
            try t.expectEqual(stop, try write(io, .stdout(), data));
            fixture.offset = 0;
            try t.expectEqual(stop, try readn(io, .stdin(), &buf));
            try t.expectEqualStrings(data[0..stop], buf[0..stop]);
        }
    }
}

test "lib9 open/create flags, append, truncation and immediate remove" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const d = tmp.dir;
    try t.expectError(error.UnsupportedMode, p9open(t.io, d, "a", OEXCL));
    try t.expectError(error.UnsupportedMode, p9create(t.io, d, "a", ONONBLOCK, 0o600));
    try t.expectError(error.UnsupportedMode, p9create(t.io, d, "a", 8, 0o600));
    const created = try p9create(t.io, d, "a", ORDWR | OEXCL | OLOCK, 0o600);
    try created.writeStreamingAll(t.io, "abc");
    created.close(t.io);
    try t.expectError(error.PathAlreadyExists, p9create(t.io, d, "a", OWRITE | OEXCL, 0o600));
    if (!windows) {
        const append = try p9open(t.io, d, "a", ORDWR | OAPPEND);
        defer append.close(t.io);
        try append.writeStreamingAll(t.io, "d");
        var bytes: [4]u8 = undefined;
        try t.expectEqual(4, try append.readPositionalAll(t.io, &bytes, 0));
        try t.expectEqualStrings("abcd", &bytes);
        const reset = try p9open(t.io, d, "a", ORDWR | OAPPEND | ONONBLOCK | OCEXEC);
        defer reset.close(t.io);
        try t.expect(!reset.flags.nonblocking);
        try reset.writeStreamingAll(t.io, "e");
        try t.expectEqual(4, try reset.readPositionalAll(t.io, &bytes, 0));
        try t.expectEqualStrings("ebcd", &bytes);
    }
    const truncated = try p9open(t.io, d, "a", OWRITE | OTRUNC);
    try t.expectEqual(0, (try truncated.stat(t.io)).size);
    try truncated.writeStreamingAll(t.io, "ok");
    truncated.close(t.io);
    const reader = try p9open(t.io, d, "a", OREAD | ORCLOSE | OLOCK);
    defer reader.close(t.io);
    try t.expectError(error.FileNotFound, d.access(t.io, "a", .{}));
    var data: [2]u8 = undefined;
    try t.expectEqual(2, try readn(t.io, reader, &data));
    try t.expectEqualStrings("ok", &data);
}

test "lib9 directory create allows only read access and common flags" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const d = tmp.dir;
    for ([_]u32{ OWRITE, ORDWR, OEXCL, OTRUNC, OAPPEND, ODIRECT, ONONBLOCK }) |flag|
        try t.expectError(error.BadDirectoryMode, p9create(t.io, d, "dir", flag, DMDIR | 0o700));
    const dir = try p9create(t.io, d, "dir", OCEXEC | ORCLOSE, DMDIR | 0o700);
    defer dir.close(t.io);
    try t.expectEqual(.directory, (try dir.stat(t.io)).kind);
    try t.expectError(error.FileNotFound, d.access(t.io, "dir", .{}));
}

test "lib9 create truncates existing files and ignores failed removal of nonempty directories" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const d = tmp.dir;
    try d.createDirPath(t.io, "sub");
    try d.writeFile(t.io, .{ .sub_path = "sub/file", .data = "old contents" });
    const dir = try p9open(t.io, d, "sub", OREAD | ORCLOSE);
    defer dir.close(t.io);
    _ = try d.statFile(t.io, "sub/file", .{});
    const f = try p9create(t.io, d, "sub/file", OWRITE | ORCLOSE, 0o600);
    defer f.close(t.io);
    try t.expectEqual(0, (try f.stat(t.io)).size);
    try t.expectError(error.FileNotFound, d.statFile(t.io, "sub/file", .{}));
    try f.writeStreamingAll(t.io, "still writable");
}

test "append follows concurrent writers and preserves create and truncate modes" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const d = tmp.dir;
    try t.expectError(error.FileNotFound, p9open(t.io, d, "data", OWRITE | OAPPEND));
    const initial = try p9create(t.io, d, "data", OWRITE | OAPPEND | OEXCL, 0o600);
    try initial.writeStreamingAll(t.io, "old");
    initial.close(t.io);
    try t.expectError(error.PathAlreadyExists, p9create(t.io, d, "data", OWRITE | OAPPEND | OEXCL, 0o600));
    const a = try p9create(t.io, d, "data", ORDWR | OAPPEND, 0o600);
    defer a.close(t.io);
    const b = try p9open(t.io, d, "data", OWRITE | OAPPEND);
    defer b.close(t.io);
    try a.writeStreamingAll(t.io, "abc");
    try b.writeStreamingAll(t.io, "d");
    try a.writeStreamingAll(t.io, "ef");
    var bytes: [6]u8 = undefined;
    try t.expectEqual(6, try a.readPositionalAll(t.io, &bytes, 0));
    try t.expectEqualStrings("abcdef", &bytes);
    const trunc = try p9open(t.io, d, "data", OWRITE | OAPPEND | OTRUNC);
    defer trunc.close(t.io);
    try b.writeStreamingAll(t.io, "b");
    try trunc.writeStreamingAll(t.io, "a");
    try t.expectEqual(2, try a.readPositionalAll(t.io, &bytes, 0));
    try t.expectEqualStrings("ba", bytes[0..2]);
    const reset = try p9open(t.io, d, "data", OWRITE | OAPPEND | OCEXEC);
    defer reset.close(t.io);
    try reset.writeStreamingAll(t.io, "r");
    try t.expectEqual(2, try a.readPositionalAll(t.io, &bytes, 0));
    try t.expectEqualStrings("ra", bytes[0..2]);
}

test "Windows lib9 shared locks block an independent writer until the last reader closes" {
    if (!windows) return error.SkipZigTest;
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const d = tmp.dir;
    try d.writeFile(t.io, .{ .sub_path = "locked", .data = "123" });
    {
        const a = try p9open(t.io, d, "locked", OREAD | OLOCK);
        defer a.close(t.io);
        const b = try p9open(t.io, d, "locked", OREAD | OLOCK);
        b.close(t.io);
        try t.expectError(error.WouldBlock, p9open(t.io, d, "locked", OWRITE | OLOCK));
    }
    const writer = try p9open(t.io, d, "locked", OWRITE | OLOCK);
    writer.close(t.io);
}

const meta = @import("metadata.zig");
const Stat = @import("ninep.zig").Stat;
const Names = @import("ls.zig").Names;
const native_dir = !windows and @import("builtin").link_libc;

pub const OwnedStat = struct {
    entry: Stat,
    arena: std.heap.ArenaAllocator,

    pub fn deinit(result: *OwnedStat) void {
        result.arena.deinit();
        result.* = undefined;
    }
};

fn statName(path: []const u8) []const u8 {
    const separators = if (windows) "/\\" else "/";
    const i = std.mem.findLastAny(u8, path, separators) orelse return path;
    if (i + 1 < path.len) return path[i + 1 ..];
    // _p9dir keeps the path when the basename is empty, dropping a
    // single leading slash unless the path itself is root.
    return if (path.len > 1 and path[0] == '/') path[1..] else path;
}

const StatSource = union(enum) {
    path: struct { dir: Io.Dir, name: []const u8 },
    fd: Io.File,
};

/// libthread and diff disable lib9's password database lookups.
/// Each query and directory reader controls its own setting.
pub const StatOptions = struct {
    /// Report signed decimal uid/gid strings on Unix. Windows has no
    /// Unix account IDs and uses the usual "none" fallback.
    numeric_ids: bool = false,
};

const StatBuilder = struct {
    options: StatOptions,
    a: std.mem.Allocator,
    users: Names,
    groups: Names,
    accounts: @import("ls.zig").WindowsNames = .{},

    fn init(io: Io, a: std.mem.Allocator, options: StatOptions) StatBuilder {
        return .{
            .a = a,
            .options = options,
            .users = if (options.numeric_ids) .{} else Names.init(io, a, false),
            .groups = if (options.numeric_ids) .{} else Names.init(io, a, true),
        };
    }

    fn ownerName(b: *StatBuilder, id: u32, comptime group: bool) ![]const u8 {
        if (b.options.numeric_ids)
            return std.fmt.allocPrint(b.a, "{d}", .{@as(i32, @bitCast(id))});
        const names = if (group) &b.groups else &b.users;
        return names.resolve(b.a, id, group);
    }

    fn make(b: *StatBuilder, io: Io, source: StatSource, info: Io.File.Stat) !Stat {
        const name = switch (source) {
            .path => |p| try b.a.dupe(u8, statName(p.name)),
            .fd => |f| try std.fmt.allocPrint(b.a, "{d}", .{if (windows) @intFromPtr(f.handle) else f.handle}),
        };
        var entry = Stat{
            .name = name,
            .kind = 'M',
            .qid = .{
                .kind = if (info.kind == .directory) 0x80 else 0,
                .version = meta.qidVersion(info),
                .path = switch (source) {
                    .path => |p| meta.qidPathIn(p.dir, p.name, info),
                    .fd => |f| meta.qidPathFd(f, info),
                },
            },
            .atime = meta.seconds(info, true),
            .mtime = meta.seconds(info, false),
            .length = if (info.kind == .directory) 0 else info.size,
            .mode = meta.dirMode(name, info, false),
            .uid = "none",
            .gid = "none",
        };
        if (windows) {
            const file = switch (source) {
                .path => |p| p.dir.openFile(io, p.name, .{}) catch return entry,
                .fd => |f| f,
            };
            defer if (source == .path) file.close(io);
            const w = std.os.windows;
            var attributes: w.FILE.BASIC_INFORMATION = undefined;
            var iosb: w.IO_STATUS_BLOCK = undefined;
            if (w.ntdll.NtQueryInformationFile(file.handle, &iosb, &attributes, @sizeOf(w.FILE.BASIC_INFORMATION), .Basic) == .SUCCESS)
                entry.mode = meta.dirMode(name, info, attributes.FileAttributes.READONLY);
            if (!b.options.numeric_ids)
                try b.accounts.fromHandle(b.a, file.handle, &entry.uid, &entry.gid);
        } else {
            const owner = switch (source) {
                .path => |p| meta.ownerIn(p.dir, p.name, true) orelse meta.ownerIn(p.dir, p.name, false),
                .fd => |f| meta.ownerFd(f),
            } orelse return entry;
            if (owner.generation != 0) entry.qid.version = owner.generation;
            entry.uid = try b.ownerName(owner.uid, false);
            entry.gid = try b.ownerName(owner.gid, true);
        }
        return entry;
    }
};

/// The returned entry owns all its strings. Call deinit when finished.
pub fn dirstat(io: Io, a: std.mem.Allocator, dir: Io.Dir, path: []const u8) !OwnedStat {
    return dirstatWithOptions(io, a, dir, path, .{});
}

pub fn dirstatWithOptions(io: Io, a: std.mem.Allocator, dir: Io.Dir, path: []const u8, options: StatOptions) !OwnedStat {
    return ownedStat(io, a, .{ .path = .{ .dir = dir, .name = path } }, try meta.stat(io, dir, path), options);
}

/// Use the open descriptor even after its name has changed or disappeared.
/// lib9 names these entries after the final component of /dev/fd/N.
pub fn dirfstat(io: Io, a: std.mem.Allocator, file: Io.File) !OwnedStat {
    return dirfstatWithOptions(io, a, file, .{});
}

pub fn dirfstatWithOptions(io: Io, a: std.mem.Allocator, file: Io.File, options: StatOptions) !OwnedStat {
    return ownedStat(io, a, .{ .fd = file }, try file.stat(io), options);
}

fn ownedStat(io: Io, a: std.mem.Allocator, source: StatSource, info: Io.File.Stat, options: StatOptions) !OwnedStat {
    var arena = std.heap.ArenaAllocator.init(a);
    errdefer arena.deinit();
    var builder = StatBuilder.init(io, arena.allocator(), options);
    const entry = try builder.make(io, source, info);
    return .{ .entry = entry, .arena = arena };
}

/// Apply lib9's writable fields. A failed operation does not prevent the
/// remaining updates, including the final rename using the original path.
pub fn dirwstat(io: Io, dir: Io.Dir, path: []const u8, changes: Stat) !void {
    return writeStat(io, .{ .path = .{ .dir = dir, .name = path } }, changes);
}

/// Like dirwstat, except changes.name has no effect on an open descriptor.
pub fn dirfwstat(io: Io, file: Io.File, changes: Stat) !void {
    return writeStat(io, .{ .fd = file }, changes);
}

fn writeStat(io: Io, source: StatSource, changes: Stat) !void {
    const none = Stat.nulldir();
    var failure: ?anyerror = null;
    if (changes.mode != none.mode) changeMode(io, source, changes.mode) catch |err| {
        failure = err;
    };
    if (changes.mtime != none.mtime) changeTime(io, source, changes.mtime) catch |err| {
        failure = failure orelse err;
    };
    if (changes.length != none.length) changeLength(io, source, changes.length) catch |err| {
        failure = failure orelse err;
    };
    const name = std.mem.sliceTo(changes.name, 0);
    if (source == .path and name.len != 0) {
        const old = source.path;
        const prefix = if (std.mem.findLastAny(u8, old.name, if (windows) "/\\" else "/")) |i| old.name[0 .. i + 1] else "";
        var buffer: [Io.Dir.max_path_bytes]u8 = undefined;
        const dest = std.fmt.bufPrint(&buffer, "{s}{s}", .{ prefix, name }) catch return failure orelse error.NameTooLong;
        old.dir.rename(old.name, old.dir, dest, io) catch |err| {
            failure = failure orelse err;
        };
    }
    if (failure) |err| return err;
}

fn changeMode(io: Io, source: StatSource, mode: u32) !void {
    if (windows) {
        const file = switch (source) {
            .path => |p| try meta.openAttributes(p.dir, p.name, true),
            .fd => |f| f,
        };
        defer if (source == .path) file.close(io);
        // Windows maps the three write bits to its read-only attribute.
        const w = std.os.windows;
        var info: w.FILE.BASIC_INFORMATION = undefined;
        var status: w.IO_STATUS_BLOCK = undefined;
        if (w.ntdll.NtQueryInformationFile(file.handle, &status, &info, @sizeOf(w.FILE.BASIC_INFORMATION), .Basic) != .SUCCESS)
            return error.AccessDenied;
        var attrs = info.FileAttributes;
        attrs.READONLY = mode & 0o222 == 0;
        attrs.NORMAL = false;
        if (@as(u32, @bitCast(attrs)) == 0) attrs.NORMAL = true;
        return file.setPermissions(io, @fromBackingInt(@bitCast(attrs)));
    }
    const permissions: Io.File.Permissions = .fromMode(@intCast(mode & 0o7777));
    switch (source) {
        .path => |p| try p.dir.setFilePermissions(io, p.name, permissions, .{}),
        .fd => |f| try f.setPermissions(io, permissions),
    }
}

fn changeTime(io: Io, source: StatSource, seconds: u32) !void {
    const stamp: Io.File.SetTimestamp = .{ .new = .{ .nanoseconds = @as(i96, seconds) * std.time.ns_per_s } };
    switch (source) {
        .path => |p| {
            if (windows) {
                const file = try meta.openAttributes(p.dir, p.name, false);
                defer file.close(io);
                return file.setTimestamps(io, .{ .access_timestamp = stamp, .modify_timestamp = stamp });
            }
            // Dir.setTimestamps treats ENOENT as unexpected on some hosts.
            _ = try p.dir.statFile(io, p.name, .{});
            try p.dir.setTimestamps(io, p.name, .{ .access_timestamp = stamp, .modify_timestamp = stamp });
        },
        .fd => |f| try f.setTimestamps(io, .{ .access_timestamp = stamp, .modify_timestamp = stamp }),
    }
}

fn changeLength(io: Io, source: StatSource, length: u64) !void {
    if (length > std.math.maxInt(i64)) return error.FileTooBig;
    // Opening a named pipe for a path-based truncate must not wait for a reader.
    const file = switch (source) {
        .path => |p| try p9open(io, p.dir, p.name, if (windows) OWRITE else OWRITE | ONONBLOCK),
        .fd => |f| f,
    };
    defer if (source == .path) file.close(io);
    if (!windows and source == .fd) {
        // File.setLength assumes a writable file descriptor.
        const flags = posix.system.fcntl(file.handle, posix.F.GETFL, @as(usize, 0));
        if (posix.errno(flags) != .SUCCESS or flags & 3 == OREAD) return error.AccessDenied;
    }
    try file.setLength(io, length);
}

/// A dirread result owns its names and remains valid after further reads,
/// seeks and closing the reader.
pub const Directory = struct {
    entries: []const Stat,
    arena: std.heap.ArenaAllocator,

    pub fn deinit(d: *Directory) void {
        d.arena.deinit();
        d.* = undefined;
    }
};

/// A directory stream with its own cursor, corresponding to the DIR kept
/// for an open directory descriptor in lib9/open.c.
pub const DirectoryReader = struct {
    dir: Io.Dir,
    options: StatOptions = .{},
    stream: if (native_dir) *std.c.DIR else Io.Dir.Iterator,
    index: i64 = 0,
    save_start: bool = native_dir and @import("builtin").os.tag.isDarwin(),

    /// Takes ownership of the p9open descriptor on success.
    pub fn init(io: Io, file: Io.File) !DirectoryReader {
        if ((try file.stat(io)).kind != .directory) return error.NotDir;
        const dir = Io.Dir{ .handle = file.handle };
        return .{
            .dir = dir,
            .stream = if (native_dir) std.c.fdopendir(file.handle) orelse return error.OpenDirectoryFailed else dir.iterate(),
        };
    }

    pub fn close(reader: *DirectoryReader, io: Io) void {
        if (native_dir) {
            _ = std.c.closedir(reader.stream);
        } else reader.dir.close(io);
        reader.* = undefined;
    }

    /// Current position queries and absolute seeks only. Like p9seek on
    /// directories, a successful absolute seek returns zero.
    pub fn seek(reader: *DirectoryReader, io: Io, offset: i64, whence: @import("bio.zig").Whence) !i64 {
        if (whence == .current and offset == 0)
            return if (native_dir) std.c.telldir(reader.stream) else reader.index;
        if (whence != .start) return error.BadDirectorySeek;
        if (native_dir) {
            std.c.seekdir(reader.stream, std.math.cast(c_long, offset) orelse return error.BadDirectorySeek);
        } else {
            if (offset < 0) return error.BadDirectorySeek;
            reader.stream.reader.reset();
            reader.index = 0;
            while (reader.index < offset) _ = try reader.next(io) orelse break;
        }
        return 0;
    }

    fn next(reader: *DirectoryReader, io: Io) !?[]const u8 {
        if (native_dir) {
            // Darwin assigns cookie zero on the first telldir call. Save the
            // start before reading so seekdir(0) works even without a tell,
            // and later positions cannot take the reserved cookie.
            if (reader.save_start) {
                if (std.c.telldir(reader.stream) == -1) return error.ReadDirectoryFailed;
                reader.save_start = false;
            }
            std.c._errno().* = 0;
            const entry = std.c.readdir(reader.stream) orelse {
                if (std.c._errno().* != 0) return error.ReadDirectoryFailed;
                return null;
            };
            return std.mem.sliceTo(&entry.name, 0);
        }
        // Io.Dir.Iterator hides the two entries that count against the
        // first dirread limit in lib9.
        const name = switch (reader.index) {
            0 => ".",
            1 => "..",
            else => (try reader.stream.next(io) orelse return null).name,
        };
        reader.index += 1;
        return name;
    }

    pub fn dirread(reader: *DirectoryReader, io: Io, a: std.mem.Allocator) !Directory {
        return reader.readEntries(io, a, 10);
    }

    pub fn dirreadall(reader: *DirectoryReader, io: Io, a: std.mem.Allocator) !Directory {
        return reader.readEntries(io, a, std.math.maxInt(usize));
    }

    fn readEntries(reader: *DirectoryReader, io: Io, alloc: std.mem.Allocator, limit: usize) !Directory {
        var arena = std.heap.ArenaAllocator.init(alloc);
        errdefer arena.deinit();
        const a = arena.allocator();
        var entries: std.ArrayList(Stat) = .empty;
        var builder = StatBuilder.init(io, a, reader.options);
        for (0..limit) |_| {
            const name = reader.next(io) catch |err| {
                if (entries.items.len == 0) return err;
                break;
            } orelse break;
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
            const info = meta.stat(io, reader.dir, name) catch continue;
            const entry = try builder.make(io, .{ .path = .{ .dir = reader.dir, .name = name } }, info);
            try entries.append(a, entry);
        }
        return .{ .entries = entries.items, .arena = arena };
    }
};

pub const dirread = DirectoryReader.dirread;
pub const dirreadall = DirectoryReader.dirreadall;

test "dirread counts ten raw entries and dirreadall resumes from a saved directory offset" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const d = tmp.dir;
    try d.createDirPath(t.io, "items");
    for (0..23) |i| {
        var buf: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&buf, "items/{d}", .{i});
        try d.writeFile(t.io, .{ .sub_path = name, .data = "abc" });
    }
    const file = try p9open(t.io, d, "items/0", OREAD);
    defer file.close(t.io);
    try t.expectError(error.NotDir, DirectoryReader.init(t.io, file));
    var reader = try DirectoryReader.init(t.io, try p9open(t.io, d, "items", OREAD));
    defer reader.close(t.io);
    const start = try reader.seek(t.io, 0, .current);
    var first = try dirread(&reader, t.io, t.allocator);
    defer first.deinit();
    const saved = try reader.seek(t.io, 0, .current);
    var second = try dirread(&reader, t.io, t.allocator);
    defer second.deinit();
    var rest = try dirreadall(&reader, t.io, t.allocator);
    defer rest.deinit();
    try t.expectEqual(23, first.entries.len + second.entries.len + rest.entries.len);
    try t.expect(first.entries.len <= 10 and second.entries.len <= 10);
    if (!native_dir or @import("builtin").os.tag == .openbsd) {
        try t.expectEqual(8, first.entries.len);
        try t.expectEqual(10, second.entries.len);
    }
    var eof = try dirread(&reader, t.io, t.allocator);
    defer eof.deinit();
    try t.expectEqual(0, eof.entries.len);
    try t.expectError(error.BadDirectorySeek, reader.seek(t.io, 1, .current));
    try t.expectError(error.BadDirectorySeek, reader.seek(t.io, 0, .end));
    try t.expectEqual(0, try reader.seek(t.io, saved, .start));
    var tail = try dirreadall(&reader, t.io, t.allocator);
    defer tail.deinit();
    try t.expectEqual(23 - first.entries.len, tail.entries.len);
    for (second.entries, 0..) |entry, i| try t.expectEqualStrings(entry.name, tail.entries[i].name);
    try t.expectEqual(0, try reader.seek(t.io, start, .start));
    var all = try dirreadall(&reader, t.io, t.allocator);
    defer all.deinit();
    try t.expectEqual(23, all.entries.len);
    for (first.entries, 0..) |entry, i| {
        try t.expectEqualStrings(entry.name, all.entries[i].name);
        try t.expectEqual(3, entry.length);
        try t.expectEqual('M', entry.kind);
    }
}

test "directory seek to zero preserves the first position saved after reading" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(t.io, "items");
    for (0..13) |i| {
        var buf: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&buf, "items/{d}", .{i});
        try tmp.dir.writeFile(t.io, .{ .sub_path = name, .data = "" });
    }
    var reader = try DirectoryReader.init(t.io, try p9open(t.io, tmp.dir, "items", OREAD));
    defer reader.close(t.io);
    var first = try reader.dirread(t.io, t.allocator);
    defer first.deinit();
    const saved = try reader.seek(t.io, 0, .current);
    try t.expect(saved != 0);
    try t.expectEqual(0, try reader.seek(t.io, 0, .start));
    var all = try reader.dirreadall(t.io, t.allocator);
    defer all.deinit();
    try t.expectEqual(13, all.entries.len);
    try t.expectEqual(0, try reader.seek(t.io, saved, .start));
    var rest = try reader.dirreadall(t.io, t.allocator);
    defer rest.deinit();
    try t.expectEqual(all.entries.len - first.entries.len, rest.entries.len);
    for (rest.entries, all.entries[first.entries.len..]) |a, b| try t.expectEqualStrings(a.name, b.name);
}

test "dirreadall retains link lengths, target qids and dangling links" {
    if (windows) return error.SkipZigTest;
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const d = tmp.dir;
    try d.createDirPath(t.io, "sub");
    try d.symLink(t.io, "sub", "link", .{});
    try d.symLink(t.io, "missing", "bad", .{});
    var reader = try DirectoryReader.init(t.io, try p9open(t.io, d, ".", OREAD));
    var result = try dirreadall(&reader, t.io, t.allocator);
    reader.close(t.io);
    defer result.deinit();
    try t.expectEqual(3, result.entries.len);
    const info = try d.statFile(t.io, "sub", .{});
    for (result.entries) |entry| {
        if (std.mem.eql(u8, entry.name, "sub")) {
            try t.expectEqual(DMDIR, entry.mode & ~@as(u32, 0o777));
            try t.expectEqual(0, entry.length);
            try t.expectEqual(0x80, entry.qid.kind);
        } else {
            try t.expectEqual(0x02000000, entry.mode & ~@as(u32, 0o777));
            try t.expectEqual(0, entry.qid.kind);
            if (std.mem.eql(u8, entry.name, "link")) {
                try t.expectEqual(3, entry.length);
                try t.expectEqual(meta.qidPathIn(d, "sub", info), entry.qid.path);
            } else try t.expectEqual(7, entry.length);
        }
        try t.expect(entry.uid.len > 0 and entry.gid.len > 0);
    }
}

test "dirstat owns names and dirfstat preserves file metadata after unlink" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const d = tmp.dir;
    try d.createDirPath(t.io, "sample/sub");
    var name = "sample/data".*;
    const file = try p9create(t.io, d, &name, ORDWR, 0o600);
    defer file.close(t.io);
    try file.writeStreamingAll(t.io, "abc");
    var path = try dirstat(t.io, t.allocator, d, &name);
    defer path.deinit();
    try d.deleteFile(t.io, &name);
    @memset(&name, '?');
    try t.expectEqualStrings("data", path.entry.name);
    try t.expectEqual('M', path.entry.kind);
    try t.expectEqual(3, path.entry.length);
    var fd = try dirfstat(t.io, t.allocator, file);
    defer fd.deinit();
    var buf: [40]u8 = undefined;
    const number = if (windows) @intFromPtr(file.handle) else file.handle;
    try t.expectEqualStrings(try std.fmt.bufPrint(&buf, "{d}", .{number}), fd.entry.name);
    try t.expectEqual(path.entry.qid.path, fd.entry.qid.path);
    try t.expectEqual(path.entry.mode, fd.entry.mode);
    try t.expectEqual(path.entry.length, fd.entry.length);
    try t.expectEqualStrings(path.entry.uid, fd.entry.uid);
    try t.expectEqualStrings(path.entry.gid, fd.entry.gid);
    try t.expect(path.entry.uid.len != 0);
    try t.expectEqualStrings("sample/sub/", statName("/sample/sub/"));
    try t.expectEqualStrings("/", statName("/"));
    if (!windows) {
        var sub = try dirstat(t.io, t.allocator, d, "sample/sub/");
        defer sub.deinit();
        try t.expectEqualStrings("sample/sub/", sub.entry.name);
        try t.expectEqual(0, sub.entry.length);
        try t.expectEqual(0x80, sub.entry.qid.kind);
    }
}

test "dirfwstat ignores name and atime, dirwstat renames last even when truncation fails" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const d = tmp.dir;
    try d.createDirPath(t.io, "sample");
    const fd = try p9create(t.io, d, "sample/data", ORDWR, 0o600);
    defer fd.close(t.io);
    try fd.writeStreamingAll(t.io, "abc");
    var x = Stat.nulldir();
    x.name = "ignored";
    x.mode = 0o640;
    x.mtime = 1234567890;
    x.atime = 11;
    try dirfwstat(t.io, fd, x);
    const before = try d.statFile(t.io, "sample/data", .{});
    try t.expectEqual(1234567890, meta.seconds(before, false));
    try t.expectEqual(1234567890, meta.seconds(before, true));
    if (!windows) try t.expectEqual(0o640, before.permissions.toMode() & 0o777);
    x = Stat.nulldir();
    x.length = 1;
    x.name = "new";
    try dirwstat(t.io, d, "sample/data", x);
    try t.expectEqual(1, (try d.statFile(t.io, "sample/new", .{})).size);
    x.length = std.math.maxInt(u64) - 1;
    x.mode = 0o600;
    x.name = "later";
    try t.expectError(error.FileTooBig, dirwstat(t.io, d, "sample/new", x));
    const late = try d.statFile(t.io, "sample/later", .{});
    try t.expectEqual(1, late.size);
    if (!windows) try t.expectEqual(0o600, late.permissions.toMode() & 0o777);
    x = Stat.nulldir();
    x.atime = 22;
    x.uid = "unrelated";
    try dirwstat(t.io, d, "absent", x);
    x.mtime = 1234567891;
    try dirwstat(t.io, d, "sample/later", x);
    const updated = try fd.stat(t.io);
    try t.expectEqual(x.mtime, meta.seconds(updated, true));
    try t.expectEqual(x.mtime, meta.seconds(updated, false));
    x = Stat.nulldir();
    x.length = 8;
    try dirfwstat(t.io, fd, x);
    try t.expectEqual(8, (try fd.stat(t.io)).size);
}

test "dirfwstat reports a read-only truncate without discarding earlier changes" {
    if (windows) return error.SkipZigTest;
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "data", .data = "123" });
    const file = try p9open(t.io, tmp.dir, "data", OREAD);
    defer file.close(t.io);
    var changes = Stat.nulldir();
    changes.mtime = 1000000000;
    changes.length = 0;
    try t.expectError(error.AccessDenied, dirfwstat(t.io, file, changes));
    const info = try file.stat(t.io);
    try t.expectEqual(3, info.size);
    try t.expectEqual(changes.mtime, meta.seconds(info, false));
}

test "Windows dirwstat changes read-only without dropping existing attributes" {
    if (!windows) return error.SkipZigTest;
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const d = tmp.dir;
    const file = try p9create(t.io, d, "data", ORDWR, 0o600);
    defer file.close(t.io);
    const w = std.os.windows;
    const attrs = w.FILE.ATTRIBUTE{ .HIDDEN = true };
    try file.setPermissions(t.io, @fromBackingInt(@bitCast(attrs)));
    var before: w.FILE.BASIC_INFORMATION = undefined;
    var iosb: w.IO_STATUS_BLOCK = undefined;
    try t.expectEqual(.SUCCESS, w.ntdll.NtQueryInformationFile(file.handle, &iosb, &before, @sizeOf(w.FILE.BASIC_INFORMATION), .Basic));
    // Some filesystems ignore HIDDEN. Compare the flags the host stored.
    var changes = Stat.nulldir();
    for ([_]u32{ 0o444, 0o644 }) |mode| {
        changes.mode = mode;
        try dirwstat(t.io, d, "data", changes);
        var info: w.FILE.BASIC_INFORMATION = undefined;
        var status: w.IO_STATUS_BLOCK = undefined;
        try t.expectEqual(.SUCCESS, w.ntdll.NtQueryInformationFile(file.handle, &status, &info, @sizeOf(w.FILE.BASIC_INFORMATION), .Basic));
        try t.expectEqual(mode == 0o444, info.FileAttributes.READONLY);
        try t.expectEqual(before.FileAttributes.HIDDEN, info.FileAttributes.HIDDEN);
        try t.expectEqual(before.FileAttributes.ARCHIVE, info.FileAttributes.ARCHIVE);
    }
}

test "p9dup shares the open file position for all p9seek origins" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const file = try p9create(t.io, tmp.dir, "data", ORDWR, 0o600);
    defer file.close(t.io);
    try file.writeStreamingAll(t.io, "abcde");
    const copy = try p9dup(file, null);
    defer copy.close(t.io);
    try t.expect(file.handle != copy.handle);
    try t.expectEqual(copy.handle, (try p9dup(copy, copy.handle)).handle);
    try t.expectEqual(2, try p9seek(copy, -3, .end));
    try t.expectEqual(2, try p9seek(file, 0, .current));
    try t.expectEqual(0, try p9seek(file, 0, .start));
    try t.expectError(error.Unseekable, p9seek(file, -1, .current));
    try t.expectEqual(2, try p9seek(copy, 2, .current));
    var buf: [3]u8 = undefined;
    try t.expectEqual(3, try readn(t.io, file, &buf));
    try t.expectEqualStrings("cde", &buf);
    try t.expectEqual(5, try p9seek(copy, 0, .current));
    try t.expectEqual(0x100000001, try p9seek(file, 0x100000001, .start));
    try t.expectEqual(0x100000001, try p9seek(copy, 0, .current));
}

test "two-way p9pipe passes a descriptor and targeted p9dup replaces the sender" {
    if (!fdpass.supported) return error.SkipZigTest;
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const file = try p9create(t.io, tmp.dir, "data", ORDWR, 0o600);
    defer file.close(t.io);
    try file.writeStreamingAll(t.io, "abcde");
    const ends = try p9pipe();
    defer for (ends) |end| end.close(t.io);
    var buf: [4]u8 = undefined;
    const copy = try p9dup(file, -1);
    defer copy.close(t.io);
    _ = try p9seek(file, 2, .start);
    try sendfd(t.io, ends[0], file);
    const received = try recvfd(t.io, ends[1]);
    defer received.close(t.io);
    try t.expectEqual(3, try readn(t.io, received, buf[0..3]));
    try t.expectEqualStrings("cde", buf[0..3]);
    try t.expectEqual(5, try p9seek(copy, 0, .current));
    const replacement = try p9dup(file, ends[0].handle);
    try t.expectEqual(ends[0].handle, replacement.handle);
    try t.expectEqual(5, try p9seek(replacement, 0, .current));
    try t.expectError(error.UnexpectedEof, recvfd(t.io, ends[1]));
}

test "p9pipe carries byte streams both ways and delivers EOF after the last duplicate closes" {
    if (!windows and !fdpass.supported) return error.SkipZigTest;
    const t = std.testing;
    for (0..2) |i| {
        const ends = try p9pipe();
        const peer = ends[1 - i];
        defer peer.close(t.io);
        var buf: [4]u8 = undefined;
        const copy = blk: {
            const original = ends[i];
            defer original.close(t.io);
            try original.writeStreamingAll(t.io, "ab");
            try original.writeStreamingAll(t.io, "cd");
            try peer.writeStreamingAll(t.io, "z");
            try t.expectEqual(4, try readn(t.io, peer, &buf));
            try t.expectEqualStrings("abcd", &buf);
            try t.expectEqual(1, try readn(t.io, original, buf[0..1]));
            try t.expectEqual('z', buf[0]);
            try t.expectError(error.Unseekable, p9seek(peer, 0, .current));
            break :blk try p9dup(original, null);
        };
        {
            defer copy.close(t.io);
            try peer.writeStreamingAll(t.io, "ef");
            try t.expectEqual(2, try readn(t.io, copy, buf[0..2]));
            try t.expectEqualStrings("ef", buf[0..2]);
            try copy.writeStreamingAll(t.io, "a\x00b");
        }
        try t.expectEqual(3, try readn(t.io, peer, &buf));
        try t.expectEqualStrings("a\x00b", buf[0..3]);
        try t.expectEqual(0, try readn(t.io, peer, &buf));
    }
}

test "opentemp uses open flags, private permissions and immediate removal" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const d = tmp.dir;
    var invalid = "tmp.XXXXX".*;
    try t.expectError(error.InvalidTemplate, opentemp(t.io, d, &invalid, ORDWR));
    var bad_mode = "bad.XXXXXX".*;
    try t.expectError(error.UnsupportedMode, opentemp(t.io, d, &bad_mode, OWRITE | OEXCL));
    try t.expectError(error.FileNotFound, d.statFile(t.io, &bad_mode, .{}));
    for ([_]u32{ OREAD, OWRITE, ORDWR }) |mode| {
        var template = "trial.XXXXXXXX\x00tail".*;
        const file = try opentemp(t.io, d, &template, mode);
        const name = std.mem.sliceTo(&template, 0);
        try t.expectEqualStrings("trial.", name[0..6]);
        try t.expectEqualStrings("\x00tail", template[name.len..]);
        const info = try d.statFile(t.io, name, .{});
        if (!windows) {
            try t.expectEqual(0, info.permissions.toMode() & 0o077);
            const flags = posix.system.fcntl(file.handle, posix.F.GETFL, @as(usize, 0));
            try t.expectEqual(mode, @as(u32, @intCast(flags & 3)));
        }
        try p9close(file);
    }
    var temp = "private.XXXXXX".*;
    const file = try opentemp(t.io, d, &temp, ORDWR | OAPPEND | ORCLOSE);
    defer file.close(t.io);
    try t.expectError(error.FileNotFound, d.statFile(t.io, &temp, .{}));
    try t.expectEqual(3, try p9write(t.io, file, "abc"));
    _ = try p9seek(file, 0, .start);
    try t.expectEqual(1, try p9write(t.io, file, "d"));
    var buf: [4]u8 = undefined;
    try t.expectEqual(4, try file.readPositionalAll(t.io, &buf, 0));
    try t.expectEqualStrings("abcd", &buf);
}

test "descriptor read9pmsg stops at record boundaries and tolerates truncated headers" {
    if (!windows and !fdpass.supported) return error.SkipZigTest;
    const t = std.testing;
    const pipe = try p9pipe();
    defer pipe[1].close(t.io);
    {
        defer pipe[0].close(t.io);
        _ = try p9write(t.io, pipe[0], "\x05\x00\x00\x00a\x05\x00\x00\x00b\x03");
    }
    var buf: [10]u8 = undefined;
    for ("ab") |c| {
        try t.expectEqual(5, try read9pmsg(t.io, pipe[1], &buf));
        try t.expectEqual(c, buf[4]);
    }
    try t.expectEqual(0, try read9pmsg(t.io, pipe[1], &buf));
    if (!windows) try t.expectError(error.BadDescriptor, p9close(.{ .handle = -1, .flags = .{ .nonblocking = false } }));
}

test "Windows OWRITE permits full file metadata without granting data reads" {
    if (!windows) return error.SkipZigTest;
    const t = std.testing;
    const w = std.os.windows;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    for ([_]u32{ OWRITE, OWRITE | OTRUNC, OWRITE | OAPPEND }, 0..) |mode, i| {
        const f = if (i == 0) try p9create(t.io, tmp.dir, "out", mode, 0o600) else try p9open(t.io, tmp.dir, "out", mode);
        defer f.close(t.io);
        var info: w.FILE.ACCESS_INFORMATION = undefined;
        var status: w.IO_STATUS_BLOCK = undefined;
        try t.expectEqual(.SUCCESS, w.ntdll.NtQueryInformationFile(f.handle, &status, &info, @sizeOf(w.FILE.ACCESS_INFORMATION), .Access));
        const granted = info.AccessFlags.SPECIFIC.FILE;
        try t.expect(granted.READ_ATTRIBUTES);
        try t.expect(!granted.READ_DATA);
        try t.expectEqual(mode & OAPPEND == 0, granted.WRITE_DATA);
        try f.writeStreamingAll(t.io, "x");
        try t.expectEqual(@as(u64, if (i == 2) 2 else 1), (try f.stat(t.io)).size);
    }
}

test "numeric owner mode covers path, descriptor and directory records without changing qids" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const d = tmp.dir;
    try d.createDirPath(t.io, "items");
    const file = try p9create(t.io, d, "items/file", ORDWR, 0o600);
    defer file.close(t.io);

    const options = StatOptions{ .numeric_ids = true };
    var path = try dirstatWithOptions(t.io, t.allocator, d, "items/file", options);
    defer path.deinit();
    var fd = try dirfstatWithOptions(t.io, t.allocator, file, options);
    defer fd.deinit();
    var reader = try DirectoryReader.init(t.io, try p9open(t.io, d, "items", OREAD));
    defer reader.close(t.io);
    reader.options = options;
    var batch = try dirread(&reader, t.io, t.allocator);
    defer batch.deinit();
    try t.expectEqual(1, batch.entries.len);
    _ = try reader.seek(t.io, 0, .start);
    var all = try dirreadall(&reader, t.io, t.allocator);
    defer all.deinit();
    try t.expectEqual(1, all.entries.len);

    var named = try dirfstat(t.io, t.allocator, file);
    defer named.deinit();
    for ([_]Stat{ path.entry, fd.entry, batch.entries[0], all.entries[0] }) |entry| {
        try t.expectEqual(named.entry.qid, entry.qid);
        try t.expectEqual(named.entry.mode, entry.mode);
        try t.expectEqualStrings(path.entry.uid, entry.uid);
        try t.expectEqualStrings(path.entry.gid, entry.gid);
    }
    if (windows) {
        try t.expectEqualStrings("none", path.entry.uid);
        try t.expectEqualStrings("none", path.entry.gid);
    } else {
        const owner = meta.ownerFd(file).?;
        try t.expectEqual(@as(i32, @bitCast(owner.uid)), try std.fmt.parseInt(i32, path.entry.uid, 10));
        try t.expectEqual(@as(i32, @bitCast(owner.gid)), try std.fmt.parseInt(i32, path.entry.gid, 10));
    }
}

test "locked no-follow opens share readers and exclude writers without truncation" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const d = tmp.dir;
    try d.writeFile(t.io, .{ .sub_path = "arena", .data = "data" });
    {
        const first = try openLockedNoFollow(t.io, d, "arena", false);
        defer first.close(t.io);
        const second = try openLockedNoFollow(t.io, d, "arena", false);
        second.close(t.io);
        try t.expectError(error.WouldBlock, openLockedNoFollow(t.io, d, "arena", true));
    }
    {
        const writer = try openLockedNoFollow(t.io, d, "arena", true);
        defer writer.close(t.io);
        try t.expectError(error.WouldBlock, openLockedNoFollow(t.io, d, "arena", false));
        try t.expectError(error.WouldBlock, openLockedNoFollow(t.io, d, "arena", true));
        try writer.writePositionalAll(t.io, "D", 0);
    }
    const final = try openLockedNoFollow(t.io, d, "arena", false);
    defer final.close(t.io);
    var buf: [4]u8 = undefined;
    try t.expectEqual(4, try final.readPositionalAll(t.io, &buf, 0));
    try t.expectEqualStrings("Data", &buf);
}

test "locked no-follow opens reject final Unix symlinks" {
    if (windows) return error.SkipZigTest;
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const d = tmp.dir;
    try d.writeFile(t.io, .{ .sub_path = "arena", .data = "data" });
    try d.symLink(t.io, "arena", "link", .{});
    for ([_]bool{ false, true }) |writable| {
        if (openLockedNoFollow(t.io, d, "link", writable)) |f| {
            f.close(t.io);
            return error.FollowedSymbolicLink;
        } else |err| switch (err) {
            error.SymLinkLoop, error.AccessDenied => {},
            else => return err,
        }
    }
}
