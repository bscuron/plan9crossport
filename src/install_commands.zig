// Runs on the build host, including for cross-installs.
const std = @import("std");
const Dir = std.Io.Dir;
extern "kernel32" fn CreateHardLinkW([*:0]const u16, [*:0]const u16, ?*anyopaque) callconv(.winapi) i32;

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(a);
    const dir = Dir.cwd();
    const src = try std.fs.path.join(a, &.{ args[1], args[2] });
    for (args[3..]) |name| {
        const dest = try std.fs.path.join(a, &.{ args[1], name });
        const parent = std.fs.path.dirname(dest).?;
        try dir.createDirPath(io, parent);
        var nonce: [12]u8 = undefined;
        io.random(&nonce);
        const tmp = try std.fmt.allocPrint(a, "{s}/.9-{x}", .{ parent, &nonce });
        if (@import("builtin").os.tag == .windows) {
            const wide = std.unicode.wtf8ToWtf16LeAllocZ;
            if (CreateHardLinkW(try wide(a, tmp), try wide(a, src), null) == 0) {
                try dir.copyFile(src, dir, dest, io, .{});
                continue;
            }
        } else {
            dir.hardLink(src, dir, tmp, io, .{}) catch |err| switch (err) {
                error.OperationUnsupported, error.CrossDevice, error.LinkQuotaExceeded => {
                    try dir.copyFile(src, dir, dest, io, .{});
                    continue;
                },
                else => return err,
            };
        }
        // POSIX rename may leave both names when they already share an inode.
        defer dir.deleteFile(io, tmp) catch {};
        try dir.rename(tmp, dir, dest, io);
    }
}
