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

pub fn errorText(err: anyerror) []const u8 {
    return switch (err) {
        error.FileNotFound => "No such file or directory",
        error.AccessDenied, error.PermissionDenied => "Permission denied",
        error.NotDir => "Not a directory",
        else => @errorName(err),
    };
}

pub const Owner = struct { uid: u32, gid: u32, generation: u32 = 0 };

pub fn owner(path: []const u8) ?Owner {
    switch (@import("builtin").os.tag) {
        .linux => {
            const linux = std.os.linux;
            var info: linux.Statx = undefined;
            const name = std.posix.toPosixPath(path) catch return null;
            if (linux.statx(linux.AT.FDCWD, &name, 0, .{ .UID = true, .GID = true }, &info) != 0) return null;
            if (!info.mask.UID or !info.mask.GID) return null;
            return .{ .uid = info.uid, .gid = info.gid };
        },
        .macos, .openbsd, .freebsd, .netbsd, .dragonfly => {
            var info: std.c.Stat = undefined;
            const name = std.posix.toPosixPath(path) catch return null;
            if (std.c.fstatat(std.posix.AT.FDCWD, &name, &info, 0) != 0) return null;
            return .{ .uid = info.uid, .gid = info.gid, .generation = if (@hasField(std.c.Stat, "gen")) @truncate(info.gen) else 0 };
        },
        else => return null,
    }
}

pub const Stamp = struct {
    inode: Io.File.INode,
    mtime: i96,
    size: u64,
    pub fn get(io: Io, name: []const u8) ?Stamp {
        const s = Io.Dir.cwd().statFile(io, name, .{}) catch return null;
        return .{ .inode = s.inode, .mtime = s.mtime.nanoseconds, .size = s.size };
    }
};
