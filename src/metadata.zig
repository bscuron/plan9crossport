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
