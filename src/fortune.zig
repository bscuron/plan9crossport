const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const bio = @import("bio.zig");
const Random = @import("lrand.zig");
const utf = @import("utf.zig");

fn choose(reader: *Io.Reader, rng: *Random, index: ?*bio.Writer, out: *Io.Writer) !void {
    var input = bio.Biobuf{ .reader = reader };
    var choice: [bio.buffer_size]u8 = undefined;
    var len: usize = 0;
    var count: usize = 0;
    var offset: u32 = 0;
    while (input.rdline('\n') catch null) |line| {
        if (index) |writer| {
            var bytes: [4]u8 = undefined;
            std.mem.writeInt(u32, &bytes, offset, .little);
            writer.write(&bytes) catch {};
        }
        offset +%= @intCast(line.len);
        count += 1;
        if (rng.next() % count == 0) {
            len = line.len - 1;
            @memcpy(choice[0..len], line[0..len]);
        }
    }
    try out.print("{f}\n", .{utf.fmtString(choice[0..len])});
}

// fortune.c stores four bytes per record but steps through an existing
// index by sizeof(long). Preserve that distinction on 64-bit Unix.
fn indexed(io: Io, file: Io.File, cache: Io.File, size: u64, rng: *Random, out: *Io.Writer) !void {
    const stride = @sizeOf(c_long);
    const position = rng.next() % (size / stride) * stride;
    var bytes: [4]u8 = undefined;
    if ((cache.readPositionalAll(io, &bytes, position) catch 0) == bytes.len) {
        var buf: [bio.buffer_size]u8 = undefined;
        var reader = file.reader(io, &buf);
        try reader.seekTo(std.mem.readInt(u32, &bytes, .little));
        var input = bio.Biobuf{ .reader = &reader.interface };
        if (input.rdline('\n') catch null) |line| {
            return out.print("{f}\n", .{utf.fmtString(line[0 .. line.len - 1])});
        }
    }
    try out.writeAll("Misfortune!\n");
}

fn rebuild(io: Io, path: Str, old: Io.File.Stat) ?Io.File {
    const file = Io.Dir.cwd().openFile(io, path, .{ .mode = .write_only, .follow_symlinks = false }) catch return null;
    var keep = false;
    defer if (!keep) file.close(io);
    const stat = file.stat(io) catch return null;
    if (stat.kind != .file or stat.inode != old.inode or stat.nlink != 1) return null;
    file.setLength(io, 0) catch return null;
    keep = true;
    return file;
}

pub fn run(io: Io, a: std.mem.Allocator, root: ?Str, args: []const [:0]const u8, out: *Io.Writer) !u8 {
    const pid = switch (@import("builtin").os.tag) {
        .windows => std.os.windows.GetCurrentProcessId(),
        .linux => std.os.linux.getpid(),
        else => std.c.getpid(),
    };
    var rng = Random.init(pid);
    if (args.len == 0 and root == null) {
        var input = Io.Reader.fixed(@embedFile("data/fortunes"));
        try choose(&input, &rng, null, out);
        return 0;
    }
    const name = if (args.len != 0) args[0] else try std.fs.path.join(a, &.{ root.?, "lib", "fortunes" });
    defer if (args.len == 0) a.free(name);
    const file = Io.Dir.cwd().openFile(io, name, .{}) catch {
        try out.writeAll("Misfortune!\n");
        return 1;
    };
    defer file.close(io);
    var writer: ?bio.Writer = null;
    defer if (writer) |*w| w.term() catch {};
    if (args.len == 0) {
        const path = try std.mem.concat(a, u8, &.{ name, ".index" });
        defer a.free(path);
        if (Io.Dir.cwd().openFile(io, path, .{ .follow_symlinks = false })) |cache| {
            defer cache.close(io);
            const old = cache.stat(io) catch return statError(out);
            const data = file.stat(io) catch return statError(out);
            const stale = data.mtime.toSeconds() > old.mtime.toSeconds();
            if (stale) {
                if (rebuild(io, path, old)) |dest| writer = .{ .file = dest, .io = io, .owned = true };
            }
            // A short index makes C divide by zero. Safely rescan instead.
            if (writer == null and old.kind == .file and old.size >= @sizeOf(c_long)) {
                try indexed(io, file, cache, old.size, &rng, out);
                return 0;
            }
        } else |_| {
            if (Io.Dir.cwd().createFile(io, path, .{ .exclusive = true })) |dest| {
                writer = .{ .file = dest, .io = io, .owned = true };
            } else |_| {}
        }
    }
    var buf: [bio.buffer_size]u8 = undefined;
    var input = file.readerStreaming(io, &buf);
    try choose(&input.interface, &rng, if (writer) |*w| w else null, out);
    return 0;
}

fn statError(out: *Io.Writer) !u8 {
    try out.writeAll("Misfortune?\n");
    return 1;
}

test "fortune excludes incomplete records" {
    var in = Io.Reader.fixed("one\nincomplete");
    var buf: [16]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    var rng = Random.init(1);
    try choose(&in, &rng, null, &out);
    try std.testing.expectEqualStrings("one\n", out.buffered());
}
