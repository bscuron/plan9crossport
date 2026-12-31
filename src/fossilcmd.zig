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
    var iso: ?Str = null;
    var offset: u64 = 0;
    var force = false;
    var name: Str = "vfs";
    var size: u16 = 8192;
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        const arg = args[0];
        args = args[1..];
        if (std.mem.eql(u8, arg, "--")) break;
        for (arg[1..], 2..) |flag, end| switch (flag) {
            'y' => force = true,
            'i' => {
                iso = try value(arg[end..], &args);
                offset = try std.fmt.parseInt(u64, try value("", &args), 0);
                break;
            },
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
    if (args.len != 1 or (iso != null and score != null)) return error.Usage;
    if (iso) |path| return @import("fossiliso.zig").format(io, a, args[0], path, offset, size, name, force, env.get("timezone"));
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

pub fn run(io: Io, a: Alloc, env: *const std.process.Environ.Map, cmd: Command, args: Args, out: *Io.Writer) !u8 {
    switch (cmd) {
        .@"fossil/conf" => return @import("partconf.zig").fossil.run(io, args, out),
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
