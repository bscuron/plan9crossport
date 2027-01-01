const std = @import("std");
const Io = std.Io;
const Str = []const u8;

// Archive member names always use slashes. Strip the Windows drive or UNC
// share from the stored name only, retaining the source path for file I/O.
fn windowsTail(path: Str) Str {
    var tail = path;
    const initial = std.fs.path.parsePathWindows(u8, tail);
    if (initial.kind == .local_device) tail = tail[initial.root.len..];
    const root = std.fs.path.parsePathWindows(u8, tail).root;
    const relative = std.mem.trim(u8, tail[root.len..], "/\\");
    return if (relative.len == 0) "." else relative;
}

pub fn windowsName(alloc: std.mem.Allocator, path: Str) ![]u8 {
    const name = try alloc.dupe(u8, windowsTail(path));
    for (name) |*c| {
        if (c.* == '\\') c.* = '/';
    }
    return name;
}

pub fn selected(name: Str, filter: Str) bool {
    if (@import("builtin").os.tag == .windows) return selectedWindows(name, filter);
    return std.mem.startsWith(u8, name, filter) and (name.len == filter.len or name[filter.len] == '/');
}

fn selectedWindows(name: Str, filter: Str) bool {
    const relative = windowsTail(filter);
    if (name.len < relative.len or (name.len > relative.len and name[relative.len] != '/')) return false;
    for (relative, 0..) |c, i| {
        if (name[i] != (if (c == '\\') @as(u8, '/') else c)) return false;
    }
    return true;
}

test "Windows archive paths and filters use relative slash-separated components" {
    const t = std.testing;
    for ([_]Str{ "nested\\file", "C:\\nested\\file", "C:/nested/file", "\\\\server\\share\\nested\\file" }) |path| {
        const name = try windowsName(t.allocator, path);
        defer t.allocator.free(name);
        try t.expectEqualStrings("nested/file", name);
        try t.expect(selectedWindows(name, path));
        try t.expect(selectedWindows(name, "nested\\"));
        try t.expect(!selectedWindows(name, "nest"));
    }
}

pub fn validPath(path: Str) bool {
    if (std.mem.findAny(u8, path, "\\:\x00") != null) return false;
    var parts = std.mem.tokenizeScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, "..")) return false;
        if (@import("builtin").os.tag == .windows and !std.mem.eql(u8, part, ".") and std.mem.endsWith(u8, part, ".")) return false;
    }
    return true;
}

// Walk each component relative to a directory handle and reject links.
// Publish only after all archive checks for the member have passed.
pub const Destination = struct {
    dir: Io.Dir,
    owned: bool = false,
    created: bool = false,
    file: ?Io.File.Atomic = null,

    pub fn open(io: Io, path: Str, directory: bool, perms: Io.File.Permissions, keep: bool) !Destination {
        return openAt(io, .cwd(), path, directory, perms, keep);
    }

    pub fn openAt(io: Io, root: Io.Dir, path: Str, directory: bool, perms: Io.File.Permissions, keep: bool) !Destination {
        if (!validPath(path)) return error.UnsafeArchivePath;
        var dest: Destination = .{ .dir = root };
        errdefer dest.close(io);
        var parts = std.mem.tokenizeScalar(u8, path, '/');
        while (parts.next()) |part| {
            if (std.mem.eql(u8, part, ".")) continue;
            const last = parts.peek() == null;
            if (last and !directory) {
                if (keep) {
                    if (dest.dir.statFile(io, part, .{ .follow_symlinks = false })) |_| return dest else |err| if (err != error.FileNotFound) return err;
                }
                dest.file = try dest.dir.createFileAtomic(io, part, .{ .permissions = perms, .replace = !keep });
            } else {
                if (dest.dir.createDir(io, part, if (last) perms else .default_dir)) {
                    if (last) dest.created = true;
                } else |err| if (err != error.PathAlreadyExists) return err;
                const next = try dest.dir.openDir(io, part, .{ .follow_symlinks = false });
                if (dest.owned) dest.dir.close(io);
                dest.dir = next;
                dest.owned = true;
            }
        }
        return dest;
    }

    // Target the opened directory or the existing destination, never the
    // temporary file. Keep the lookup relative to the validated parent.
    pub fn setExistingMtime(self: *const Destination, io: Io, seconds: u32) !void {
        const name = if (self.file) |f| f.dest_sub_path else ".";
        const stamp: Io.File.SetTimestamp = .{ .new = .{ .nanoseconds = @as(i96, seconds) * std.time.ns_per_s } };
        if (@import("builtin").os.tag == .windows) {
            const handle = try @import("metadata.zig").openAttributesNoFollow(self.dir, name);
            defer handle.close(io);
            return handle.setTimestamps(io, .{ .modify_timestamp = stamp });
        }
        try self.dir.setTimestamps(io, name, .{ .follow_symlinks = false, .modify_timestamp = stamp });
    }

    pub fn finish(self: *Destination, io: Io, mtime: ?i64, keep: bool) !void {
        if (self.file) |*f| {
            if (mtime) |stamp| try f.file.setTimestamps(io, .{ .modify_timestamp = .{ .new = .{ .nanoseconds = @as(i96, stamp) * std.time.ns_per_s } } });
            if (keep) try f.link(io) else try f.replace(io);
        }
    }

    pub fn close(self: *Destination, io: Io) void {
        if (self.file) |*f| f.deinit(io);
        if (self.owned) self.dir.close(io);
    }
};
