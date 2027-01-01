// Read the local binding records written by ip/dhcpd/db.c.
const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const calendar = @import("calendar.zig");

fn report(io: Io, dir: Io.Dir, timezone: ?Str, now: i64, out: *Io.Writer) !void {
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file) continue;
        _ = @import("ip.zig").parseipStrict(entry.name) catch continue;
        // syncbinding looks at the first 511 bytes. A shorter rewrite may
        // leave trailing bytes after the second newline.
        var buf: [511]u8 = undefined;
        const data = dir.readFile(io, entry.name, &buf) catch continue;
        var lines = std.mem.splitScalar(u8, std.mem.sliceTo(data, 0), '\n');
        const seconds = std.mem.trimStart(u8, lines.first(), " \t\r");
        const end = std.mem.findNone(u8, seconds, "0123456789") orelse seconds.len;
        const expiry = std.fmt.parseInt(i64, seconds[0..end], 10) catch continue;
        if (expiry <= now or expiry > std.math.maxInt(i32)) continue;
        try out.print("{s} leased by {s} until ", .{ entry.name, lines.next() orelse "" });
        try calendar.writeDate(io, timezone, expiry, out);
    }
}

pub fn run(io: Io, a: std.mem.Allocator, root: ?Str, timezone: ?Str, out: *Io.Writer) !u8 {
    const bin = if (root == null) try std.process.executableDirPathAlloc(io, a) else null;
    defer if (bin) |p| a.free(p);
    const path = try std.fs.path.join(a, &.{ root orelse std.fs.path.dirname(bin.?) orelse ".", "ndb", "dhcp" });
    defer a.free(path);
    const dir = Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |err| {
        std.debug.print("dhcpleases: opening {s}: {s}\n", .{ path, @errorName(err) });
        return 1;
    };
    defer dir.close(io);
    try report(io, dir, timezone, Io.Timestamp.now(io, .real).toSeconds(), out);
    return 0;
}

test "dhcpleases reports only active bindings and ignores old record tails" {
    const t = std.testing;
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "192.0.2.1", .data = "3600\nlaptop\nold\n" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "192.0.2.2", .data = "120\nexpired\n" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "notes", .data = "3600\nignored\n" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "192.0.2.3", .data = "invalid\n" });
    var out = Io.Writer.Allocating.init(t.allocator);
    defer out.deinit();
    try report(t.io, tmp.dir, "", 120, &out.writer);
    try t.expectEqualStrings("192.0.2.1 leased by laptop until Thu Jan  1 01:00:00 GMT 1970\n", out.written());
}
