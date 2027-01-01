// Filename completion following plan9port's libcomplete.
const std = @import("std");
const utf = @import("utf.zig");
const Io = std.Io;
const Str = []const u8;

pub const Completion = struct {
    advance: bool,
    complete: bool,
    string: ?Str,
    nmatch: usize,
    filename: []const Str,
    arena: std.heap.ArenaAllocator,

    pub fn deinit(self: *Completion) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

fn common(a: Str, b: Str) Str {
    var i: usize = 0;
    while (i < a.len and i < b.len) {
        const r = utf.decode(a[i..]).?;
        // longestprefixlength compares runes, including Runeerror, and
        // advances both names by the width in the first name.
        if (r.value != utf.decode(b[i..]).?.value) break;
        i += r.width;
    }
    return a[0..i];
}

fn less(_: void, a: Str, b: Str) bool {
    return std.mem.order(u8, a, b) == .lt;
}

/// An empty directory yields null. With no matches, return all candidates
/// and no insertion string. The caller owns the result and calls deinit.
pub fn complete(gpa: std.mem.Allocator, io: Io, base: Io.Dir, path: Str, input: Str) !?Completion {
    const prefix = std.mem.sliceTo(input, 0);
    if (std.mem.findScalar(u8, prefix, '/') != null) return error.SlashInName;
    var dir = try base.openDir(io, std.mem.sliceTo(path, 0), .{ .iterate = true });
    defer dir.close(io);
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    var names: std.ArrayList(Str) = .empty;
    var matched = false;
    var shared: Str = "";
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        const match = std.mem.startsWith(u8, entry.name, prefix);
        if (!match and matched) continue;
        // lib9 dirreadall skips entries that fail fstatat, even when
        // readdir already identified the file type. Inspect the link
        // itself so directory targets do not acquire a trailing slash.
        const info = dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.Canceled => return err,
            else => continue,
        };
        if (match and !matched) {
            matched = true;
            names.clearRetainingCapacity();
        }
        const name = if (info.kind == .directory) try std.mem.concat(a, u8, &.{ entry.name, "/" }) else try a.dupe(u8, entry.name);
        if (match) shared = if (names.items.len == 0) name[0..entry.name.len] else common(shared, entry.name);
        try names.append(a, name);
    }
    if (names.items.len == 0) {
        arena.deinit();
        return null;
    }
    const count = if (matched) names.items.len else 0;
    const suffix: ?Str = if (!matched) null else if (count == 1) blk: {
        const name = names.items[0];
        break :blk if (name.len > shared.len) name[prefix.len..] else try std.mem.concat(a, u8, &.{ name[prefix.len..], " " });
    } else shared[@min(shared.len, prefix.len)..];
    std.mem.sort(Str, names.items, {}, less);
    const result = Completion{
        .advance = count == 1 or shared.len > prefix.len,
        .complete = count == 1,
        .string = suffix,
        .nmatch = count,
        .filename = names.items,
        .arena = arena,
    };
    return result;
}

test "completion distinguishes empty, unmatched, shared and unique names" {
    const t = std.testing;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const d = tmp.dir;
    try t.expect(try complete(t.allocator, io, d, ".", "") == null);
    try t.expectError(error.SlashInName, complete(t.allocator, io, d, ".", "a/b"));
    try d.createDir(io, "dir", .default_dir);
    for ([_]Str{ "café", "cafè", "cabin" }) |name| try d.writeFile(io, .{ .sub_path = name, .data = "" });
    const cases = [_]struct { Str, ?Str, usize }{
        .{ "missing", null, 0 }, .{ "c", "a", 3 }, .{ "ca", "", 3 }, .{ "caf", "", 2 }, .{ "cabi", "n ", 1 },
        .{ "café", " ", 1 },
        .{ "di", "r/", 1 },
    };
    for (cases) |case| {
        var result = (try complete(t.allocator, io, d, ".", case[0])).?;
        defer result.deinit();
        try t.expectEqual(case[2], result.nmatch);
        try t.expectEqual(case[2] == 1, result.complete);
        try t.expectEqual(case[1] != null and case[1].?.len != 0, result.advance);
        if (case[1]) |suffix| try t.expectEqualStrings(suffix, result.string.?) else {
            try t.expect(result.string == null);
            try t.expectEqual(4, result.filename.len);
            try t.expectEqualStrings("cabin", result.filename[0]);
            try t.expectEqualStrings("dir/", result.filename[3]);
        }
    }
}

test "completion advances through equivalent malformed runes" {
    try std.testing.expectEqualStrings("x\x80a", common("x\x80a1", "x\xffa2"));
    try std.testing.expectEqualStrings("x", common("xé", "xè"));
}

test "completion leaves links to directories and broken links unsuffixed in listings" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.symLink(t.io, ".", "good", .{ .is_directory = true });
    try tmp.dir.symLink(t.io, "absent", "bad", .{});
    for ([_]Str{ "good", "bad" }) |name| {
        var result = (try complete(t.allocator, t.io, tmp.dir, ".", name)).?;
        defer result.deinit();
        try t.expectEqualStrings(" ", result.string.?);
        try t.expectEqualStrings(name, result.filename[0]);
    }
}

test "completion skips directory entries whose metadata cannot be read" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(t.io, "blocked", .default_dir);
    var blocked = try tmp.dir.openDir(t.io, "blocked", .{ .iterate = true });
    defer blocked.close(t.io);
    try blocked.writeFile(t.io, .{ .sub_path = "name", .data = "" });
    try blocked.setPermissions(t.io, .fromMode(0o400));
    defer blocked.setPermissions(t.io, .fromMode(0o700)) catch {};
    // Privileged test processes may still be able to search this directory.
    if (blocked.statFile(t.io, "name", .{ .follow_symlinks = false })) |_| {
        return error.SkipZigTest;
    } else |err| switch (err) {
        error.AccessDenied, error.PermissionDenied => {},
        else => return err,
    }
    for ([_]Str{ "", "n", "missing" }) |prefix| {
        if (try complete(t.allocator, t.io, tmp.dir, "blocked", prefix)) |result| {
            var unexpected = result;
            defer unexpected.deinit();
            return error.UnexpectedCandidate;
        }
    }
}

test "case-sensitive prefixes, NUL arguments and sorted directory suffixes" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const d = tmp.dir;
    try d.createDir(t.io, "am", .default_dir);
    for ([_]Str{ "Ambient", "amber", "am.bak" }) |name|
        try d.writeFile(t.io, .{ .sub_path = name, .data = "" });
    const all = [_]Str{ "Ambient", "am.bak", "am/", "amber" };
    const cases = [_]struct { Str, ?Str, usize, []const Str }{
        .{ "", "", 4, &all },
        .{ "AM", null, 0, &all },
        .{ "A", "mbient ", 1, all[0..1] },
        .{ "a", "m", 3, all[1..] },
        .{ "am", "", 3, all[1..] },
        .{ "am.b\x00/ignored", "ak ", 1, all[1..2] },
    };
    for (cases) |case| {
        var result = (try complete(t.allocator, t.io, d, ".\x00ignored", case[0])).?;
        defer result.deinit();
        try t.expectEqual(case[2], result.nmatch);
        try t.expectEqual(case[2] == 1, result.complete);
        try t.expectEqual(case[1] != null and case[1].?.len != 0, result.advance);
        if (case[1]) |suffix| try t.expectEqualStrings(suffix, result.string.?) else try t.expect(result.string == null);
        try t.expectEqual(case[3].len, result.filename.len);
        for (case[3], result.filename) |expected, actual| try t.expectEqualStrings(expected, actual);
    }
    try d.createDir(t.io, "am/amber", .default_dir);
    for ([_]Str{ "", "amber" }, [_]Str{ "amber/", "/" }) |prefix, suffix| {
        var result = (try complete(t.allocator, t.io, d, "am", prefix)).?;
        defer result.deinit();
        try t.expect(result.advance and result.complete);
        try t.expectEqualStrings(suffix, result.string.?);
        try t.expectEqualStrings("amber/", result.filename[0]);
    }
}

test "malformed names match by bytes before comparison by rune" {
    switch (@import("builtin").os.tag) {
        .windows, .macos, .wasi => return error.SkipZigTest,
        else => {},
    }
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    for ([_]Str{ "x\x80a1", "x\xffa2" }) |name|
        try tmp.dir.writeFile(t.io, .{ .sub_path = name, .data = "" });
    var shared = (try complete(t.allocator, t.io, tmp.dir, ".", "x")).?;
    defer shared.deinit();
    try t.expect(shared.advance and !shared.complete);
    try t.expectEqual(2, shared.nmatch);
    // The inserted byte is the first one in directory enumeration order.
    try t.expectEqual(2, shared.string.?.len);
    try t.expect(shared.string.?[0] == 0x80 or shared.string.?[0] == 0xff);
    try t.expectEqual('a', shared.string.?[1]);
    try t.expectEqualStrings("x\x80a1", shared.filename[0]);
    try t.expectEqualStrings("x\xffa2", shared.filename[1]);
    var exact = (try complete(t.allocator, t.io, tmp.dir, ".", "x\x80")).?;
    defer exact.deinit();
    try t.expect(exact.complete);
    try t.expectEqualStrings("a1 ", exact.string.?);
}
