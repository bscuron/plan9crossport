const std = @import("std");
const Io = std.Io;
const mem = @import("memdraw.zig");
const d = @import("draw.zig");
const Alloc = std.mem.Allocator;
const Str = []const u8;
const Args = []const [:0]const u8;

pub fn write(im: mem.Image, comment: Str, out: *Io.Writer) !void {
    const grey = switch (im.chan) {
        d.GREY1, d.GREY2, d.GREY4, d.GREY8 => true,
        else => false,
    };
    try out.writeAll(if (im.chan == d.GREY1) "P1\n" else if (grey) "P2\n" else "P3\n");
    if (comment.len != 0) try out.print("# {s}\n", .{comment});
    try out.print("{d} {d}\n", .{ d.Dx(im.r), d.Dy(im.r) });
    if (im.chan != d.GREY1) try out.print("{d}\n", .{@as(u32, if (grey and im.depth == 2) 3 else if (grey and im.depth == 4) 15 else 255)});
    var col: usize = 0;
    var y = im.r.min.y;
    while (y < im.r.max.y) : (y += 1) {
        var x = im.r.min.x;
        while (x < im.r.max.x) : (x += 1) {
            const p = d.Pt(x, y);
            var buf: [16]u8 = undefined;
            const c = im.rgba(p);
            const word = if (grey) try std.fmt.bufPrint(&buf, "{d} ", .{im.pixel(p)}) else try std.fmt.bufPrint(&buf, "{d} {d} {d}", .{ c >> 24, c >> 16 & 255, c >> 8 & 255 });
            try out.writeAll(word);
            col += word.len;
            const limit: usize = if (!grey) 57 else if (im.depth == 8) 65 else 67;
            if (col >= limit) {
                try out.writeByte('\n');
                col = 0;
            } else {
                try out.writeByte(' ');
                col += 1;
            }
        }
    }
    try out.writeByte('\n');
}
fn usage() u8 {
    std.debug.print("usage: toppm [-c 'comment'] [file]\n", .{});
    return 1;
}
pub fn toppm(io: Io, a: Alloc, argv: Args, out: *Io.Writer) !u8 {
    var args = argv;
    var comment: ?Str = null;
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        const flag = args[0];
        args = args[1..];
        if (std.mem.eql(u8, flag, "--")) break;
        if (flag[1] != 'c') return usage();
        if (flag.len > 2) comment = flag[2..] else {
            if (args.len == 0) return usage();
            comment = args[0];
            args = args[1..];
        }
        if (std.mem.findScalar(u8, comment.?, '\n') != null) {
            std.debug.print("ppm: comment cannot contain newlines\n", .{});
            return usage();
        }
    }
    if (args.len > 1) return usage();
    const file = if (args.len == 0) Io.File.stdin() else try Io.Dir.cwd().openFile(io, args[0], .{});
    defer if (args.len > 0) file.close(io);
    var buf: [8192]u8 = undefined;
    var input = file.readerStreaming(io, &buf);
    var im = try mem.readmemimage(a, &input.interface);
    defer im.deinit();
    var desc: [256]u8 = undefined;
    if (args.len != 0 and comment == null) comment = try std.fmt.bufPrint(&desc, "Converted by Plan 9 from {s}", .{args[0][0..@min(args[0].len, 230)]});
    try write(im, comment orelse "", out);
    return 0;
}
