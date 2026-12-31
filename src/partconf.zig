// Configuration sectors end immediately before the partition headers.
const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const Args = []const [:0]const u8;
const fs = @import("fossil.zig");
const va = @import("ventiarena.zig");
pub const fossil = Sector(fs.config_magic, fs.config_offset, 1024);
pub const venti = Sector("venti config\n", va.blank - 8192, 8192);

fn Sector(comptime magic: Str, comptime offset: u64, comptime size: usize) type {
    return struct {
        fn read(io: Io, f: Io.File, buf: *[size]u8) !Str {
            if (try f.readPositionalAll(io, buf, offset) != size) return error.ShortRead;
            if (!std.mem.startsWith(u8, buf, magic)) return error.BadConfigHeader;
            return if (size == 1024) std.mem.trimEnd(u8, buf[magic.len..], "\x00") else std.mem.sliceTo(buf[magic.len..], 0);
        }
        pub fn run(io: Io, argv: Args, out: *Io.Writer) !u8 {
            var args = argv;
            const write = args.len != 0 and std.mem.eql(u8, args[0], "-w");
            if (write) args = args[1..];
            if (args.len != 0 and std.mem.eql(u8, args[0], "--")) args = args[1..];
            if (args.len != 1 and !(write and args.len == 2)) return error.Usage;
            const f = try Io.Dir.cwd().openFile(io, args[0], .{ .mode = if (write) .read_write else .read_only, .follow_symlinks = !write, .lock = if (write) .exclusive else .none, .lock_nonblocking = true });
            defer f.close(io);
            const stat = try f.stat(io);
            if (stat.kind != .file) return error.RegularFileRequired;
            if (stat.size < offset + size) return error.DiskTooSmall;
            var buf: [size + 1]u8 = @splat(0);
            if (write) {
                const source = if (args.len == 2) try Io.Dir.cwd().openFile(io, args[1], .{}) else Io.File.stdin();
                defer if (args.len == 2) source.close(io);
                var input: [1024]u8 = undefined;
                var r = source.readerStreaming(io, &input);
                @memcpy(buf[0..magic.len], magic);
                const n = try r.interface.readSliceShort(buf[magic.len..]);
                if (n + magic.len > size) return error.ConfigTooLong;
                try f.writePositionalAll(io, buf[0..size], offset);
                try f.sync(io);
            } else try out.writeAll(try read(io, f, buf[0..size]));
            return 0;
        }
    };
}

pub fn ventiConfig(io: Io, a: std.mem.Allocator, path: Str) ![]u8 {
    const f = try Io.Dir.cwd().openFile(io, path, .{});
    defer f.close(io);
    const n = try f.length(io);
    if (n >= va.blank) {
        var buf: [8192]u8 = undefined;
        if (venti.read(io, f, &buf)) |embedded| return a.dupe(u8, embedded) else |err| {
            if (err != error.BadConfigHeader or n > 1024 * 1024 or std.mem.indexOfScalar(u8, &buf, 0) != null) return err;
        }
    }
    const bytes = try a.alloc(u8, @intCast(n));
    errdefer a.free(bytes);
    if (try f.readPositionalAll(io, bytes, 0) != n) return error.ShortRead;
    return bytes;
}
