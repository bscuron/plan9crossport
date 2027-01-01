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
            if (im.rgba(draw.Pt(x, y)) != blank) {
                // crop.c indexes the unloaded row from zero, while y
                // stays in image coordinates. Its maxima are inclusive.
                const col = x - im.r.min.x;
                draw.combinerect(&r, draw.Rect(col, y, col, y));
            }
        }
    }
    if (r.min.y > r.max.y) return error.EmptyImage;
    r.max = try shift(r.max, draw.Pt(1, 1));
    return r;
}
fn shift(p: draw.Point, d: draw.Point) !draw.Point {
    return draw.Pt(try std.math.add(i32, p.x, d.x), try std.math.add(i32, p.y, d.y));
}

// crop.c translates an already drawn image by adjusting its byte address.
// Packed pixels stay in their original bit positions, even for a translation
// that changes the number of bytes in a scanline.
fn writeTranslated(im: mem.Image, translated: draw.Rectangle, dx: i32, padding: u8, out: *Io.Writer) !void {
    var view = im;
    view.r = translated;
    if (im.depth >= 8) return mem.writememimage(view, out);

    const per_byte: i32 = @divExact(8, @as(i32, im.depth));
    const skip: usize = @intFromBool(@mod(im.r.min.x, per_byte) + @mod(dx, per_byte) >= per_byte);
    view.stride = draw.bytesperline(translated, im.depth);
    if (skip == 0 and view.stride == im.stride) return mem.writememimage(view, out);

    const rows: usize = @intCast(draw.Dy(im.r));
    view.data = try im.a.alloc(u8, try std.math.mul(usize, rows, view.stride));
    defer im.a.free(view.data);
    @memset(view.data, padding);
    const pitch = 4 * draw.wordsperline(im.r, im.depth);
    const n = @min(im.stride - skip, view.stride);
    for (0..rows) |y| {
        const src = y * im.stride + skip;
        const dst = y * view.stride;
        @memcpy(view.data[dst..][0..n], im.data[src..][0..n]);
        // A wider translated row can consume the first byte of the
        // next word-aligned scanline. Keep background past the final row.
        if (skip + view.stride > pitch and y + 1 < rows)
            view.data[dst + pitch - skip] = im.data[(y + 1) * im.stride];
    }
    try mem.writememimage(view, out);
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
    var dest = try mem.Image.init(a, target, im.chan);
    defer dest.deinit();
    var padding: u8 = 0;
    if (dest.depth < 8) {
        // memfillcolor fills entire words, including unused edge bits.
        padding = @intCast(mem.encode(dest.chan, bg orelse 255));
        var bits = dest.depth;
        while (bits < 8) : (bits *= 2) padding |= padding << @intCast(bits);
        @memset(dest.data, padding);
    } else dest.fill(bg orelse 255);
    if (draw.rectclip(&source, im.r) and draw.rectclip(&source, target)) {
        var y = source.min.y;
        while (y < source.max.y) : (y += 1) {
            var x = source.min.x;
            while (x < source.max.x) : (x += 1) {
                const p = draw.Pt(x, y);
                dest.put(p, im.pixel(p));
            }
        }
    }
    try writeTranslated(dest, translated, delta.x, padding, out);
    return 0;
}

test "crop uses scanline-relative columns and absolute rows at a nonzero origin" {
    var im = try mem.Image.init(std.testing.allocator, draw.Rect(-3, 2, 10, 7), draw.RGB24);
    defer im.deinit();
    im.put(draw.Pt(-1, 3), 0xff);
    im.put(draw.Pt(4, 5), 0xff);
    try std.testing.expectEqual(draw.Rect(2, 3, 8, 6), try bounds(im, 255));
}

test "crop shifts packed scanline addresses without moving individual bits" {
    const a = std.testing.allocator;
    var im = try mem.Image.init(a, draw.Rect(-2, 0, 13, 2), draw.GREY1);
    defer im.deinit();
    @memcpy(im.data, &[_]u8{ 1, 2, 3, 4, 5, 6 });
    var encoded = Io.Writer.Allocating.init(a);
    defer encoded.deinit();
    try writeTranslated(im, draw.Rect(1, 1, 16, 3), 3, 0, &encoded.writer);
    var input = Io.Reader.fixed(encoded.written());
    var got = try mem.readmemimage(a, &input);
    defer got.deinit();
    try std.testing.expectEqualSlices(u8, &.{ 2, 3, 5, 6 }, got.data);
}

test "crop extends translated scanlines safely beyond the last word" {
    const a = std.testing.allocator;
    var im = try mem.Image.init(a, draw.Rect(0, 0, 8, 2), draw.GREY4);
    defer im.deinit();
    @memcpy(im.data, &[_]u8{ 1, 2, 3, 4, 5, 6, 7, 8 });
    var encoded = Io.Writer.Allocating.init(a);
    defer encoded.deinit();
    try writeTranslated(im, draw.Rect(1, 0, 9, 2), 1, 0xaa, &encoded.writer);
    var input = Io.Reader.fixed(encoded.written());
    var got = try mem.readmemimage(a, &input);
    defer got.deinit();
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4, 5, 5, 6, 7, 8, 0xaa }, got.data);
}
