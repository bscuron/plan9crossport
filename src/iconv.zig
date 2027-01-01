const std = @import("std");
const Io = std.Io;
const draw = @import("draw.zig");
const mem = @import("memdraw.zig");
const Args = []const [:0]const u8;

const metadata = @import("metadata.zig");

fn usage() u8 {
    std.debug.print("usage: iconv [-u] [-c chanstr] [file]\n", .{});
    return 1;
}

pub fn run(io: Io, a: std.mem.Allocator, name: []const u8, argv: Args, out: *Io.Writer) !u8 {
    var args = argv;
    var compressed = true;
    var channel: ?[]const u8 = null;
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        const flags = args[0];
        args = args[1..];
        if (std.mem.eql(u8, flags, "--")) break;
        for (flags[1..], 2..) |flag, i| switch (flag) {
            'u' => compressed = false,
            'c' => {
                if (i < flags.len) {
                    channel = flags[i..];
                } else {
                    if (args.len == 0) return usage();
                    channel = args[0];
                    args = args[1..];
                }
                break;
            },
            else => return usage(),
        };
    }
    if (args.len > 1) return usage();
    const path = if (args.len == 0) "<stdin>" else args[0];
    const file = if (args.len == 0) Io.File.stdin() else Io.Dir.cwd().openFile(io, path, .{}) catch |err| {
        std.debug.print("{s}: can't open {s}: {s}\n", .{ name, path, metadata.errorText(metadata.pathError(io, path, err)) });
        return 1;
    };
    defer if (args.len != 0) file.close(io);
    var buf: [8192]u8 = undefined;
    var input = file.readerStreaming(io, &buf);
    var diagnostic: mem.ReadDiagnostic = .{};
    var im = mem.readWithDiagnostic(a, &input.interface, &diagnostic) catch |err| {
        std.debug.print("{s}: can't read {s}: {s}\n", .{ name, path, diagnostic.message(err) });
        return 1;
    };
    defer im.deinit();
    const chan = if (channel) |desc| draw.strtochan(desc) else im.chan;
    if (chan == 0) {
        std.debug.print("{s}: bad channel descriptor '{s}'\n", .{ name, channel.? });
        return 1;
    }
    var result = mem.Image.init(a, im.r, chan) catch |err| {
        if (err != error.InvalidChannel) return err;
        std.debug.print("{s}: can't allocate new image: bad channel descriptor {x:0>8}\n", .{ name, chan });
        return 1;
    };
    defer result.deinit();
    if (chan == im.chan and im.depth >= 8) {
        @memcpy(result.data, im.data);
    } else {
        try mem.memimagedraw(result, im.r, im, im.r.min, null, draw.ZP, .S);
    }
    write(result, out, compressed) catch |err| {
        if (err != error.WriteFailed or out.vtable.drain != Io.File.Writer.drain) return err;
        out.end = 0;
        // iconv.c ignores writememimage's return value, but checks raw scanlines.
        if (compressed) return 0;
        const writer: *Io.File.Writer = @alignCast(@fieldParentPtr("interface", out));
        const cause = writer.err orelse return err;
        const reason = if (cause == error.NotOpenForWriting) "Bad file descriptor" else metadata.errorText(cause);
        std.debug.print("{s}: write failed: {s}\n", .{ name, reason });
        return 1;
    };
    return 0;
}

fn write(im: mem.Image, out: *Io.Writer, compressed: bool) !void {
    try mem.writeImage(im, out, compressed);
    try out.flush();
}
