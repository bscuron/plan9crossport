const std = @import("std");
const Io = std.Io;
const draw = @import("draw.zig");
const mem = @import("memdraw.zig");
const Args = []const [:0]const u8;

const metadata = @import("metadata.zig");
const atoi = @import("strtol.zig").atoi;

const Operands = struct {
    args: *Args,
    attached: []const u8,

    fn integer(o: *Operands) !i32 {
        const s = if (o.attached.len != 0) blk: {
            defer o.attached = "";
            break :blk o.attached;
        } else blk: {
            if (o.args.len == 0) return error.Usage;
            defer o.args.* = o.args.*[1..];
            break :blk o.args.*[0];
        };
        if (s.len == 0) return 0;
        return switch (s[0]) {
            '+' => atoi(s[1..]),
            '-' => -%atoi(s[1..]),
            else => atoi(s),
        };
    }

    fn pair(o: *Operands) !draw.Point {
        const x = try o.integer();
        return draw.Pt(x, try o.integer());
    }

    fn color(o: *Operands) !u32 {
        var value: u32 = 0;
        for (0..3) |_| value = (value << 8) | @as(u32, @intCast((try o.integer()) & 255));
        return (value << 8) | 255;
    }
};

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
    const per_byte: i32 = if (im.depth >= 8) 1 else @divExact(8, @as(i32, im.depth));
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

pub fn run(io: Io, a: std.mem.Allocator, name: []const u8, argv: Args, out: *Io.Writer) !u8 {
    return execute(io, a, name, argv, out) catch |err| switch (err) {
        error.Usage => {
            std.debug.print("usage: crop [-c rgb] [-i ±inset | -r R | -x ±inset | -y ±inset] [-t tx ty] [-b rgb ] [imagefile]\n" ++
                "\twhere R is a rectangle minx miny maxx maxy\n" ++
                "\twhere rgb is a color red green blue\n", .{});
            return 1;
        },
        error.WriteFailed => {
            // writememimage checks the 71-byte header, but ignores failures
            // writing subsequent compressed blocks.
            if (out.vtable.drain != Io.File.Writer.drain) return err;
            const file: *Io.File.Writer = @alignCast(@fieldParentPtr("interface", out));
            out.end = 0;
            if (file.pos >= 71) return 0;
            const reason = switch (@as(anyerror, file.err orelse return err)) {
                error.NotOpenForWriting => "Bad file descriptor",
                error.FileTooBig => "File too large",
                else => |cause| metadata.errorText(cause),
            };
            std.debug.print("{s}: write error on output: {s}\n", .{ name, reason });
            return 1;
        },
        else => return err,
    };
}

fn execute(io: Io, a: std.mem.Allocator, name: []const u8, argv: Args, out: *Io.Writer) !u8 {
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
        const flag = flags[1];
        var op = Operands{ .args = &args, .attached = flags[2..] };
        switch (flag) {
            'b' => {
                if (bg != null) return error.Usage;
                bg = try op.color();
            },
            'c' => {
                if (blank != null) return error.Usage;
                blank = try op.color();
            },
            't' => delta = try op.pair(),
            'i' => {
                if (mode != .none) return error.Usage;
                mode = .inset;
                const n = try op.integer();
                inset = draw.Pt(n, n);
            },
            'x', 'y' => {
                if (mode != .none and mode != .axes) return error.Usage;
                mode = .axes;
                if (flag == 'x') inset.x = try op.integer() else inset.y = try op.integer();
            },
            'r' => {
                if (mode != .none) return error.Usage;
                mode = .absolute;
                const min = try op.pair();
                rect = draw.Rpt(min, try op.pair());
            },
            else => return error.Usage,
        }
    }
    if (args.len > 1 or (mode == .none and blank == null and draw.eqpt(delta, draw.ZP))) return error.Usage;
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
    var source = if (blank) |v| try bounds(im, v) else im.r;
    const far = draw.Pt(try std.math.sub(i32, source.max.x, inset.x), try std.math.sub(i32, source.max.y, inset.y));
    const target = rect orelse draw.Rpt(try shift(source.min, inset), far);
    const translated = draw.Rpt(try shift(target.min, delta), try shift(target.max, delta));
    var dest = mem.Image.init(a, target, im.chan) catch |err| {
        if (err == error.InvalidRectangle) diagnostic.rectangle(target);
        std.debug.print("{s}: can't allocate new image: {s}\n", .{ name, diagnostic.message(err) });
        return 1;
    };
    defer dest.deinit();
    var padding: u8 = @truncate(mem.encode(dest.chan, bg orelse 255));
    if (dest.depth < 8) {
        // memfillcolor fills entire words, including unused edge bits.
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
    try out.flush();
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

test "crop operands consume attached numbers before separate arguments" {
    var args: Args = &.{ "-010", "255", "1tail" };
    var op = Operands{ .args = &args, .attached = "0x20" };
    try std.testing.expectEqual(draw.Pt(32, -8), try op.pair());
    try std.testing.expectEqual(draw.Pt(255, 1), try op.pair());
    try std.testing.expectError(error.Usage, op.integer());
}

test "crop retains the inverted rectangle after trimming an all-blank image" {
    var im = try mem.Image.init(std.testing.allocator, draw.Rect(0, 1, 10, 4), draw.GREY8);
    defer im.deinit();
    try std.testing.expectEqual(draw.Rect(10, 4, 1, 2), try bounds(im, 255));
}
