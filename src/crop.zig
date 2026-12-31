const std = @import("std");
const Io = std.Io;
const draw = @import("draw.zig");
const mem = @import("memdraw.zig");
const Args = []const [:0]const u8;

fn integer(args: *Args) !i32 {
    if (args.len == 0) return error.Usage;
    const s = args.*[0];
    args.* = args.*[1..];
    return std.fmt.parseInt(i32, s, 10) catch error.Usage;
}
fn pair(args: *Args) !draw.Point {
    const x = try integer(args);
    return draw.Pt(x, try integer(args));
}
fn color(args: *Args) !u32 {
    var value: u32 = 0;
    for (0..3) |_| value = (value << 8) | @as(u32, @intCast((try integer(args)) & 255));
    return (value << 8) | 255;
}
pub fn bounds(im: mem.Image, blank: u32) !draw.Rectangle {
    var r = draw.Rpt(im.r.max, im.r.min);
    var y = im.r.min.y;
    while (y < im.r.max.y) : (y += 1) {
        var x = im.r.min.x;
        while (x < im.r.max.x) : (x += 1) {
            if (im.rgba(draw.Pt(x, y)) != blank) draw.combinerect(&r, draw.Rect(x, y, x + 1, y + 1));
        }
    }
    if (r.min.x >= r.max.x) return error.EmptyImage;
    return r;
}
fn shift(p: draw.Point, d: draw.Point) !draw.Point {
    return draw.Pt(try std.math.add(i32, p.x, d.x), try std.math.add(i32, p.y, d.y));
}

pub fn run(io: Io, a: std.mem.Allocator, argv: Args, out: *Io.Writer) !u8 {
    var args = argv;
    var inset = draw.ZP;
    var delta = draw.ZP;
    var bg: ?u32 = null;
    var blank: ?u32 = null;
    var rect: ?draw.Rectangle = null;
    var mode: enum { none, inset, axes, absolute } = .none;
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        const flags = args[0];
        args = args[1..];
        if (std.mem.eql(u8, flags, "--")) break;
        for (flags[1..]) |flag| switch (flag) {
            'b' => {
                if (bg != null) return error.Usage;
                bg = try color(&args);
            },
            'c' => {
                if (blank != null) return error.Usage;
                blank = try color(&args);
            },
            't' => delta = try pair(&args),
            'i' => {
                if (mode != .none) return error.Usage;
                mode = .inset;
                const n = try integer(&args);
                inset = draw.Pt(n, n);
            },
            'x', 'y' => {
                if (mode != .none and mode != .axes) return error.Usage;
                mode = .axes;
                if (flag == 'x') inset.x = try integer(&args) else inset.y = try integer(&args);
            },
            'r' => {
                if (mode != .none) return error.Usage;
                mode = .absolute;
                const min = try pair(&args);
                rect = draw.Rpt(min, try pair(&args));
            },
            else => return error.Usage,
        };
    }
    if (args.len > 1 or (mode == .none and blank == null and draw.eqpt(delta, draw.ZP))) return error.Usage;
    const file = if (args.len == 0) Io.File.stdin() else try Io.Dir.cwd().openFile(io, args[0], .{});
    defer if (args.len != 0) file.close(io);
    var buf: [8192]u8 = undefined;
    var input = file.readerStreaming(io, &buf);
    var im = try mem.readmemimage(a, &input.interface);
    defer im.deinit();
    var source = if (blank) |v| try bounds(im, v) else im.r;
    const far = draw.Pt(try std.math.sub(i32, source.max.x, inset.x), try std.math.sub(i32, source.max.y, inset.y));
    const target = rect orelse draw.Rpt(try shift(source.min, inset), far);
    const translated = draw.Rpt(try shift(target.min, delta), try shift(target.max, delta));
    var dest = try mem.Image.init(a, translated, im.chan);
    defer dest.deinit();
    dest.fill(bg orelse 255);
    if (draw.rectclip(&source, target)) {
        var y = source.min.y;
        while (y < source.max.y) : (y += 1) {
            var x = source.min.x;
            while (x < source.max.x) : (x += 1) {
                const p = draw.Pt(x, y);
                dest.put(draw.addpt(p, delta), im.pixel(p));
            }
        }
    }
    try mem.writememimage(dest, out);
    return 0;
}

test "crop finds the nonblank region at a nonzero origin" {
    var im = try mem.Image.init(std.testing.allocator, draw.Rect(-3, 2, 10, 7), draw.RGB24);
    defer im.deinit();
    im.put(draw.Pt(-1, 3), 0xff);
    im.put(draw.Pt(4, 5), 0xff);
    try std.testing.expectEqual(draw.Rect(-1, 3, 5, 6), try bounds(im, 255));
}
