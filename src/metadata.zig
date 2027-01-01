const std = @import("std");
const Io = std.Io;

// Plan 9 reports the target's permissions and qid but keeps a symlink's
// own length and type, so directory walks never recurse through links.
pub fn stat(io: Io, dir: Io.Dir, path: []const u8) !Io.File.Stat {
    const info = try dir.statFile(io, path, .{ .follow_symlinks = false });
    if (info.kind == .sym_link) {
        var target = dir.statFile(io, path, .{}) catch return info;
        target.kind = .sym_link;
        target.size = info.size;
        return target;
    }
    var result = info;
    if (result.kind == .directory) result.size = 0;
    return result;
}

pub fn seconds(info: Io.File.Stat, access: bool) u32 {
    const ts = if (access) info.atime orelse info.mtime else info.mtime;
    return @truncate(@as(u64, @bitCast(ts.toSeconds())));
}

// statFile folds ENOTDIR into FileNotFound on Unix. Check the parent
// only on failure so diagnostics can distinguish a bad path component.
pub fn pathError(io: Io, path: []const u8, err: anyerror) anyerror {
    if (err != error.FileNotFound) return err;
    const parent = std.fs.path.dirname(path) orelse return err;
    const dir = Io.Dir.cwd().openDir(io, parent, .{}) catch |cause| return if (cause == error.NotDir) cause else err;
    dir.close(io);
    return err;
}

pub fn errorText(err: anyerror) []const u8 {
    return switch (err) {
        error.FileNotFound => "No such file or directory",
        error.AccessDenied, error.PermissionDenied => "Permission denied",
        error.NotDir => "Not a directory",
        error.IsDir => "Is a directory",
        error.SymLinkLoop => "Too many levels of symbolic links",
        error.InputOutput => "Input/output error",
        error.DiskQuota => "Disk quota exceeded",
        error.FileTooBig => "File too large",
        error.NoSpaceLeft => "No space left on device",
        error.BrokenPipe => "Broken pipe",
        else => @errorName(err),
    };
}

// A write-only file handle excludes directories. Request just the
// attribute right so Windows can timestamp both files and directories.
pub fn openAttributes(dir: Io.Dir, name: []const u8, read: bool) !Io.File {
    return openAttributesImpl(dir, name, read, true);
}

pub fn openAttributesNoFollow(dir: Io.Dir, name: []const u8) !Io.File {
    return openAttributesImpl(dir, name, false, false);
}

fn openAttributesImpl(dir: Io.Dir, name: []const u8, read: bool, follow: bool) !Io.File {
    const w = std.os.windows;
    const wide = try Io.Threaded.sliceToPrefixedFileW(dir.handle, name, .{});
    const path = wide.span();
    var handle: w.HANDLE = undefined;
    var result: w.IO_STATUS_BLOCK = undefined;
    switch (w.ntdll.NtCreateFile(
        &handle,
        .{ .SPECIFIC = .{ .FILE = .{ .WRITE_ATTRIBUTES = true, .READ_ATTRIBUTES = read } }, .STANDARD = .{ .SYNCHRONIZE = true } },
        &.{
            .RootDirectory = if (Io.Dir.path.isAbsoluteWindowsWtf16(path)) null else dir.handle,
            .ObjectName = @constCast(&w.UNICODE_STRING.init(path)),
        },
        &result,
        null,
        .{ .NORMAL = true },
        .VALID_FLAGS,
        .OPEN,
        .{ .IO = .SYNCHRONOUS_NONALERT, .OPEN_REPARSE_POINT = !follow },
        null,
        0,
    )) {
        .SUCCESS => return .{ .handle = handle, .flags = .{ .nonblocking = false } },
        .OBJECT_NAME_NOT_FOUND, .OBJECT_PATH_NOT_FOUND => return error.FileNotFound,
        .ACCESS_DENIED => return error.AccessDenied,
        else => return error.InputOutput,
    }
}

extern "kernel32" fn GetFileAttributesW([*:0]const u16) callconv(.winapi) u32;

pub fn windowsReadOnlyW(path: [*:0]const u16) bool {
    const raw = GetFileAttributesW(path);
    if (raw == std.math.maxInt(u32)) return false;
    const attrs: std.os.windows.FILE.ATTRIBUTE = @bitCast(raw);
    return attrs.READONLY;
}

pub fn windowsReadOnly(path: []const u8) bool {
    const win = std.os.windows;
    var wide: [win.PATH_MAX_WIDE + 1]u16 = undefined;
    const n = win.wtf8ToWtf16Le(wide[0..win.PATH_MAX_WIDE], path) catch return false;
    wide[n] = 0;
    return windowsReadOnlyW(wide[0..n :0].ptr);
}

pub fn windowsMode(name: []const u8, directory: bool, read_only: bool) u32 {
    var bits: u32 = if (read_only) 0o444 else 0o666;
    if (directory) return bits | 0o111;
    const ext = std.fs.path.extension(name);
    for ([_][]const u8{ ".exe", ".com", ".bat", ".cmd" }) |executable| {
        if (std.ascii.eqlIgnoreCase(ext, executable)) bits |= 0o111;
    }
    return bits;
}

pub fn dirMode(name: []const u8, info: Io.File.Stat, readonly: bool) u32 {
    const kind: u32 = switch (info.kind) {
        .directory => 0x80000000,
        .block_device, .character_device => 0x00800000,
        .named_pipe => 0x00200000,
        .unix_domain_socket => 0x00100000,
        .sym_link => 0x02000000,
        else => 0,
    };
    const bits: u32 = if (@import("builtin").os.tag == .windows)
        windowsMode(name, info.kind == .directory, readonly)
    else
        info.permissions.toMode();
    return kind | (bits & 0o777);
}

pub fn qidVersion(info: Io.File.Stat) u32 {
    return seconds(info, false) +% @as(u32, @truncate(@as(u64, @bitCast(info.ctime.toSeconds()))));
}

// _p9dir uses a tagged device number for device nodes. A symlink to
// one still has the ordinary target inode as its qid.
pub fn qidPath(path: []const u8, info: Io.File.Stat) u64 {
    return qidPathIn(.cwd(), path, info);
}

pub fn qidPathIn(dir: Io.Dir, path: []const u8, info: Io.File.Stat) u64 {
    return qidPathAt(dir.handle, path, info);
}

pub fn qidPathFd(file: Io.File, info: Io.File.Stat) u64 {
    return qidPathAt(file.handle, null, info);
}

fn qidPathAt(handle: Io.File.Handle, path: ?[]const u8, info: Io.File.Stat) u64 {
    const inode: u64 = @as(@Int(.unsigned, @bitSizeOf(Io.File.INode)), @bitCast(info.inode));
    const tag: u64 = switch (info.kind) {
        .block_device => 'b',
        .character_device => 'c',
        else => return inode,
    };
    const name = std.posix.toPosixPath(path orelse "") catch return inode;
    const dev: u64 = switch (@import("builtin").os.tag) {
        .linux => blk: {
            const linux = std.os.linux;
            var st: linux.Statx = undefined;
            if (linux.statx(handle, &name, if (path == null) linux.AT.EMPTY_PATH else linux.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true }, &st) != 0) return inode;
            // Linux makedev packs 12:8 low bits before the extensions.
            const major: u64 = st.rdev_major;
            const minor: u64 = st.rdev_minor;
            break :blk ((major & 0xfff) << 8) | (minor & 0xff) | ((major >> 12) << 44) | ((minor >> 8) << 20);
        },
        .macos, .openbsd, .freebsd, .netbsd, .dragonfly => blk: {
            var st: std.c.Stat = undefined;
            const rc = if (path == null) std.c.fstat(handle, &st) else std.c.fstatat(handle, &name, &st, std.posix.AT.SYMLINK_NOFOLLOW);
            if (rc != 0) return inode;
            break :blk @as(@Int(.unsigned, @bitSizeOf(@TypeOf(st.rdev))), @bitCast(st.rdev));
        },
        else => return inode,
    };
    return (tag << 16) | dev;
}

pub const Owner = struct { uid: u32, gid: u32, generation: u32 = 0 };

pub fn owner(path: []const u8) ?Owner {
    return ownerAt(path, true);
}

pub fn ownerAt(path: []const u8, follow: bool) ?Owner {
    return ownerIn(.cwd(), path, follow);
}

pub fn ownerIn(dir: Io.Dir, path: []const u8, follow: bool) ?Owner {
    return ownerOf(dir.handle, path, follow);
}

pub fn ownerFd(file: Io.File) ?Owner {
    return ownerOf(file.handle, null, true);
}

fn ownerOf(handle: Io.File.Handle, path: ?[]const u8, follow: bool) ?Owner {
    switch (@import("builtin").os.tag) {
        .linux => {
            const linux = std.os.linux;
            var info: linux.Statx = undefined;
            const name = std.posix.toPosixPath(path orelse "") catch return null;
            if (linux.statx(handle, &name, if (path == null) linux.AT.EMPTY_PATH else if (follow) 0 else linux.AT.SYMLINK_NOFOLLOW, .{ .UID = true, .GID = true }, &info) != 0) return null;
            if (!info.mask.UID or !info.mask.GID) return null;
            return .{ .uid = info.uid, .gid = info.gid };
        },
        .macos, .openbsd, .freebsd, .netbsd, .dragonfly => {
            var info: std.c.Stat = undefined;
            const name = std.posix.toPosixPath(path orelse "") catch return null;
            const rc = if (path == null) std.c.fstat(handle, &info) else std.c.fstatat(handle, &name, &info, if (follow) 0 else std.posix.AT.SYMLINK_NOFOLLOW);
            if (rc != 0) return null;
            return .{ .uid = info.uid, .gid = info.gid, .generation = if (@hasField(std.c.Stat, "gen")) @truncate(info.gen) else 0 };
        },
        else => return null,
    }
}

pub const Stamp = struct {
    inode: Io.File.INode,
    mtime: i96,
    size: u64,
    // Compare the opened file before replacing its bytes. A missing expected
    // stamp permits creation only, protecting a concurrently created file.
    pub fn save(io: Io, name: []const u8, expected: ?Stamp, contents: []const u8) !Stamp {
        const dir = Io.Dir.cwd();
        const saved = blk: {
            // Windows File.stat queries FILE_ALL_INFORMATION, which requires
            // read attributes even when the file was just created for writing.
            const file = if (expected != null)
                try dir.openFile(io, name, .{ .mode = .read_write })
            else
                try dir.createFile(io, name, .{ .exclusive = true, .read = @import("builtin").os.tag == .windows });
            defer file.close(io);
            if (expected) |old| {
                const info = try file.stat(io);
                if (info.kind != .file or info.inode != old.inode or info.mtime.nanoseconds != old.mtime or info.size != old.size) return error.FileChanged;
            }
            try file.writeStreamingAll(io, contents);
            try file.setLength(io, contents.len);
            try file.sync(io);
            break :blk try file.stat(io);
        };
        var stamp: Stamp = .{ .inode = saved.inode, .mtime = saved.mtime.nanoseconds, .size = saved.size };
        if (@import("builtin").os.tag == .windows) {
            // NTFS may defer the final write time until the last writer
            // closes. Accept a later stamp only for the identical saved
            // file, never for a replacement or a concurrent editor's data.
            const closed = Stamp.get(io, name) orelse return error.FileChanged;
            if (closed.inode != stamp.inode or closed.size != contents.len) return error.FileChanged;
            if (closed.mtime != stamp.mtime) {
                const check = try dir.openFile(io, name, .{});
                defer check.close(io);
                var buf: [16384]u8 = undefined;
                var offset: usize = 0;
                while (offset < contents.len) {
                    const chunk = buf[0..@min(buf.len, contents.len - offset)];
                    if (try check.readPositionalAll(io, chunk, offset) != chunk.len or !std.mem.eql(u8, chunk, contents[offset..][0..chunk.len])) return error.FileChanged;
                    offset += chunk.len;
                }
                if (!std.meta.eql(closed, Stamp.get(io, name) orelse return error.FileChanged)) return error.FileChanged;
                stamp = closed;
            }
        }
        return stamp;
    }
    pub fn get(io: Io, name: []const u8) ?Stamp {
        const s = Io.Dir.cwd().statFile(io, name, .{}) catch return null;
        return .{ .inode = s.inode, .mtime = s.mtime.nanoseconds, .size = s.size };
    }
};

/// Inode numbers are local to a filesystem. Use the open handle to
/// identify the volume even if the path has been renamed during a walk.
pub const Identity = struct {
    inode: Io.File.INode,
    device: u64,

    pub fn init(handle: Io.File.Handle, inode: Io.File.INode) Identity {
        return .{ .inode = inode, .device = volume(handle) orelse 0 };
    }

    fn volume(handle: Io.File.Handle) ?u64 {
        switch (@import("builtin").os.tag) {
            .linux => {
                const linux = std.os.linux;
                var info: linux.Statx = undefined;
                if (linux.statx(handle, "", linux.AT.EMPTY_PATH, .{ .INO = true }, &info) != 0) return null;
                return (@as(u64, info.dev_major) << 32) | info.dev_minor;
            },
            .macos, .openbsd, .netbsd, .freebsd, .dragonfly => {
                var info: std.c.Stat = undefined;
                if (std.c.fstat(handle, &info) != 0) return null;
                return @as(@Int(.unsigned, @bitSizeOf(@TypeOf(info.dev))), @bitCast(info.dev));
            },
            .windows => {
                const win = std.os.windows;
                var status: win.IO_STATUS_BLOCK = undefined;
                var info: win.FILE.FS_VOLUME_INFORMATION = undefined;
                switch (win.ntdll.NtQueryVolumeInformationFile(handle, &status, &info, @sizeOf(@TypeOf(info)), .Volume)) {
                    // The volume label may be truncated. Its serial number
                    // in the fixed part of the record is still available.
                    .SUCCESS, .BUFFER_OVERFLOW => return info.VolumeSerialNumber,
                    else => return null,
                }
            },
            else => return null,
        }
    }

    pub fn enter(id: Identity, ancestors: []Identity, depth: usize) !void {
        if (depth >= ancestors.len) return error.DirectoryCycle;
        for (ancestors[0..depth]) |previous| {
            if (std.meta.eql(id, previous)) return error.DirectoryCycle;
        }
        ancestors[depth] = id;
    }
};

test "directory identities distinguish equal inodes on different volumes" {
    const t = std.testing;
    var ancestors: [2]Identity = undefined;
    const a: Identity = .{ .inode = 42, .device = 12 };
    const b: Identity = .{ .inode = 42, .device = 13 };
    try a.enter(&ancestors, 0);
    try b.enter(&ancestors, 1);
    try t.expectError(error.DirectoryCycle, a.enter(&ancestors, 1));
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(t.io, "sample", .{});
    defer file.close(t.io);
    try t.expectEqual(Identity.volume(tmp.dir.handle), Identity.volume(file.handle));
}
