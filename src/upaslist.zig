// upas/filterkit/list.c and readaddrs.c.
const std = @import("std");
const Io = std.Io;
const Alloc = std.mem.Allocator;
const Str = []const u8;

/// The caller's arena owns the address strings and the returned slice.
/// Double quotes protect spaces and tabs but are part of the address.
pub fn readAddresses(io: Io, a: Alloc, path: Str) ![]const Str {
    const file = Io.Dir.cwd().openFile(io, path, .{}) catch return &.{};
    defer file.close(io);
    var buf: [8191]u8 = undefined;
    const n = file.readStreaming(io, &.{&buf}) catch return &.{};
    const data = std.mem.sliceTo(buf[0..n], 0);
    var fields: [128]Str = undefined;
    var count: usize = 0;
    var quoted = false;
    var start: usize = 0;
    for (0..data.len + 1) |i| {
        const ch = if (i == data.len) 0 else data[i];
        if (ch == '"') quoted = !quoted;
        if (ch == 0 or ch == '\n' or (!quoted and (ch == ' ' or ch == '\t'))) {
            if (i != start) {
                fields[count] = try a.dupe(u8, data[start..i]);
                count += 1;
                if (count == fields.len) break;
            }
            start = i + 1;
        }
    }
    return a.dupe(Str, fields[0..count]);
}

test "filterkit address reads preserve quoting and stop at the first NUL" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try std.fs.path.join(a, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path, "from" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "from", .data = "  \"a b\"@x\tfoo\nbar\x00baz" });
    const addresses = try readAddresses(t.io, a, path);
    try t.expectEqual(3, addresses.len);
    try t.expectEqualStrings("\"a b\"@x", addresses[0]);
    try t.expectEqualStrings("bar", addresses[2]);
}
