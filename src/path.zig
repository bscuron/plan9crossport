//! Plan 9 slash paths use the same syntax on every host.
const std = @import("std");

/// Compact the path in place. An empty result is represented by a static dot.
pub fn cleanname(buf: []u8) []const u8 {
    const path = std.mem.sliceTo(buf, 0);
    const root: usize = @intFromBool(std.mem.startsWith(u8, path, "/"));
    var end = root;
    var floor = root;
    var it = std.mem.tokenizeScalar(u8, path, '/');
    while (it.next()) |part| {
        if (std.mem.eql(u8, part, ".")) continue;
        const parent = std.mem.eql(u8, part, "..");
        if (parent and end > floor) {
            end = std.mem.findScalarLast(u8, path[floor..end], '/') orelse 0;
            end += floor;
            continue;
        }
        if (parent and root != 0) continue;
        if (end > root) {
            path[end] = '/';
            end += 1;
        }
        @memmove(path[end..][0..part.len], part);
        end += part.len;
        if (parent) floor = end;
    }
    return if (end == 0) "." else path[0..end];
}

/// Pass the effective PLAN9 root explicitly. The returned path always
/// belongs to the caller, including when the prefix was left unchanged.
pub fn unsharp(a: std.mem.Allocator, root: []const u8, name: []const u8) ![]u8 {
    const old = std.mem.sliceTo(name, 0);
    if (old.len >= 2 and old[0] == '#' and (old.len == 2 or old[2] == '/')) {
        const prefix = switch (old[1]) {
            '9' => std.mem.sliceTo(root, 0),
            'd' => "/dev/fd",
            else => return a.dupe(u8, old),
        };
        return std.mem.concat(a, u8, &.{ prefix, old[2..] });
    }
    return a.dupe(u8, old);
}

test "Plan 9 paths keep slash and prefix rules on every host" {
    var path = "../../a/b/../..//c/.".*;
    try std.testing.expectEqualStrings("../../c", cleanname(&path));
    const a = std.testing.allocator;
    for ([_][]const u8{ "#9", "#9/sys", "#d/2", "#dog", "#9x", "x/#9" }, [_][]const u8{ "C:/p/", "C:/p//sys", "/dev/fd/2", "#dog", "#9x", "x/#9" }) |in, expected| {
        const got = try unsharp(a, "C:/p/", in);
        defer a.free(got);
        try std.testing.expectEqualStrings(expected, got);
    }
}
