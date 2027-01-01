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
    return openAt(io, dir, name, mode, null);
}

pub fn p9create(io: Io, dir: Io.Dir, name: []const u8, mode: u32, perm: u32) !Io.File {
    return openAt(io, dir, name, mode, perm);
}

fn openAt(io: Io, dir: Io.Dir, name: []const u8, mode: u32, perm: ?u32) !Io.File {
    const creating_dir = (perm orelse 0) & DMDIR != 0;
    const creating_file = perm != null and !creating_dir;
    const common: u32 = OCEXEC | ORCLOSE | OLOCK;
    const extra: u32 = if (creating_file) OEXCL else ONONBLOCK;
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
        try openWindows(io, dir, name, mode, creating_file)
    else
        try openPosix(io, dir, name, mode, if (creating_file) perm else null);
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

fn openPosix(io: Io, dir: Io.Dir, name: []const u8, mode: u32, perm: ?u32) !Io.File {
    const access = mode & 3;
    var flags: posix.O = .{
        .ACCMODE = @fromBackingInt(@intCast(access)),
        .CREAT = perm != null,
        .TRUNC = perm != null or mode & OTRUNC != 0,
        .EXCL = mode & OEXCL != 0,
        .APPEND = mode & OAPPEND != 0,
        .NONBLOCK = mode & ONONBLOCK != 0,
        .CLOEXEC = mode & OCEXEC != 0,
    };
    // u.h defines O_DIRECT as zero on systems without it.
    if (@hasField(posix.O, "DIRECT")) flags.DIRECT = mode & ODIRECT != 0;
    const fd = try posix.openat(dir.handle, name, flags, @intCast((perm orelse 0) & 0o7777));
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

/// Request APPEND_DATA without WRITE_DATA so the kernel selects the end
/// of the file for each write, including writes from independent handles.
fn appendWindows(dir: Io.Dir, name: []const u8, mode: u32, create: bool) !Io.File {
    const w = std.os.windows;
    const wide = try Io.Threaded.sliceToPrefixedFileW(dir.handle, name, .{});
    const path = wide.span();
    var handle: w.HANDLE = undefined;
    var result: w.IO_STATUS_BLOCK = undefined;
    const disposition: w.FILE.CREATE_DISPOSITION = if (create)
        (if (mode & OEXCL != 0) .CREATE else .OVERWRITE_IF)
    else if (mode & OTRUNC != 0) .OVERWRITE else .OPEN;
    switch (w.ntdll.NtCreateFile(
        &handle,
        .{
            .SPECIFIC = .{ .FILE = .{ .READ_DATA = mode & 3 == ORDWR, .APPEND_DATA = true, .READ_ATTRIBUTES = true } },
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

fn openWindows(io: Io, dir: Io.Dir, name: []const u8, mode: u32, create: bool) !Io.File {
    if (mode & ONONBLOCK != 0) return error.UnsupportedMode;
    const access: Io.Dir.OpenFileOptions.Mode = switch (mode & 3) {
        OREAD => .read_only,
        OWRITE => .write_only,
        else => .read_write,
    };
    if (!create and mode & OTRUNC != 0 and access == .read_only) return error.AccessDenied;
    // Match the status flags left by lib9 after its OCEXEC handling.
    const append = access != .read_only and mode & (OAPPEND | OCEXEC) == OAPPEND;
    const file = if (append) try appendWindows(dir, name, mode, create) else if (create) blk: {
        const created = try dir.createFile(io, name, .{ .read = access == .read_write, .exclusive = mode & OEXCL != 0 });
        if (access != .read_only) break :blk created;
        defer created.close(io);
        break :blk try dir.openFile(io, name, .{});
    } else try dir.openFile(io, name, .{ .mode = access });
    errdefer file.close(io);
    if (!append and !create and mode & OTRUNC != 0) try file.setLength(io, 0);
    if (mode & OLOCK != 0) try lockWindows(file, access == .read_only);
    return file;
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
