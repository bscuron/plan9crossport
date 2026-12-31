const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const Args = []const [:0]const u8;
const Alloc = std.mem.Allocator;
const vt = @import("venti.zig");
const fs = @import("fossil.zig");
const Disk = @import("diskfs.zig").Disk;
const value = @import("services.zig").value;
const Command = @import("command.zig").Command;

fn blockSize(text: Str) !u16 {
    const kilo = std.mem.endsWith(u8, text, "K") or std.mem.endsWith(u8, text, "k");
    const raw = if (kilo) text[0 .. text.len - 1] else text;
    const n = try std.fmt.parseInt(u16, raw, 0);
    return std.math.mul(u16, n, if (kilo) 1024 else 1);
}
fn format(io: Io, a: Alloc, env: *const std.process.Environ.Map, argv: Args) !void {
    var args = argv;
    var host = env.get("venti");
    var score: ?vt.Score = null;
    var force = false;
    var name: Str = "vfs";
    var size: u16 = 8192;
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        const arg = args[0];
        args = args[1..];
        if (std.mem.eql(u8, arg, "--")) break;
        for (arg[1..], 2..) |flag, end| switch (flag) {
            'y' => force = true,
            'l', 'b', 'h', 'v' => {
                const v = try value(arg[end..], &args);
                switch (flag) {
                    'l' => name = v,
                    'b' => size = try blockSize(v),
                    'h' => host = v,
                    else => score = try vt.parse(v),
                }
                break;
            },
            else => return error.Usage,
        };
    }
    if (args.len != 1) return error.Usage;
    const f = try Io.Dir.cwd().openFile(io, args[0], .{ .mode = .read_write, .follow_symlinks = false });
    defer f.close(io);
    var archive: ?fs.Archive = null;
    if (score) |link| {
        var session: vt.Session = undefined;
        try session.connect(io, host orelse return error.NoVentiAddress);
        defer session.close(io);
        archive = try fs.Archive.load(a, &session.client, link, size);
    }
    try fs.formatArchive(io, a, f, size, name, force, archive);
}

fn config(io: Io, argv: Args, out: *Io.Writer) !void {
    var args = argv;
    const write = args.len > 0 and std.mem.eql(u8, args[0], "-w");
    if (write) args = args[1..];
    if (args.len > 0 and std.mem.eql(u8, args[0], "--")) args = args[1..];
    if (args.len != 1 and !(write and args.len == 2)) return error.Usage;
    const f = try Io.Dir.cwd().openFile(io, args[0], .{ .mode = if (write) .read_write else .read_only, .follow_symlinks = !write });
    defer f.close(io);
    const stat = try f.stat(io);
    if (stat.kind != .file) return error.RegularFileRequired;
    if (stat.size < fs.offset) return error.DiskTooSmall;
    const magic = fs.config_magic;
    var buf: [1025]u8 = @splat(0);
    if (write) {
        const input = if (args.len == 2) try Io.Dir.cwd().openFile(io, args[1], .{}) else Io.File.stdin();
        defer if (args.len == 2) input.close(io);
        var rb: [1024]u8 = undefined;
        var reader = input.readerStreaming(io, &rb);
        @memcpy(buf[0..magic.len], magic);
        const length = try reader.interface.readSliceShort(buf[magic.len..]);
        if (length + magic.len > 1024) return error.ConfigTooLong;
        try f.writePositionalAll(io, buf[0..1024], fs.config_offset);
        try f.sync(io);
    } else {
        if (try f.readPositionalAll(io, buf[0..1024], fs.config_offset) != 1024) return error.ShortRead;
        if (!std.mem.startsWith(u8, &buf, magic)) return error.BadConfigHeader;
        try out.writeAll(std.mem.trimEnd(u8, buf[magic.len..1024], "\x00"));
    }
}
pub fn run(io: Io, a: Alloc, env: *const std.process.Environ.Map, cmd: Command, args: Args, out: *Io.Writer) !u8 {
    switch (cmd) {
        .@"fossil/conf" => try config(io, args, out),
        .@"fossil/flfmt" => try format(io, a, env, args),
        .@"fossil/last" => {
            if (args.len != 1) return error.Usage;
            const d = try Disk.open(io, .cwd(), args[0]);
            defer d.close();
            const image = try fs.Image.open(d);
            try out.print("vac:{x}\n", .{&image.super.last});
        },
        else => unreachable,
    }
    return 0;
}
