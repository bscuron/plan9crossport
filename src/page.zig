// Offscreen page viewer. Emit each displayed page in native image format so
// downstream consumers can decode it with readmemimage.
const std = @import("std");
const Io = std.Io;
const Alloc = std.mem.Allocator;
const Str = []const u8;
const mem = @import("memdraw.zig");
const ppm = @import("ppm.zig");
const draw = @import("draw.zig");
const proof = @import("proof.zig");
fn starts(s: Str, prefix: Str) bool {
    return std.mem.startsWith(u8, s, prefix);
}
fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}
const Options = struct {
    reverse: bool = false,
    ppi: ?i32 = null,
    exact: bool = false,
    fn parse(opt: *Options, args: []const [:0]const u8) !usize {
        var i: usize = 0;
        while (i < args.len and args[i].len > 1 and args[i][0] == '-') {
            const flags = args[i][1..];
            i += 1;
            if (eq(flags, "-")) break;
            for (flags, 0..) |c, j| switch (c) {
                'r' => opt.reverse = true,
                'b' => opt.exact = true,
                'P', 'i', 'f', 'R', 'w', 'v' => {},
                'p' => {
                    const val: Str = if (j + 1 < flags.len) flags[j + 1 ..] else blk: {
                        if (i == args.len) return error.Usage;
                        i += 1;
                        break :blk args[i - 1];
                    };
                    const dpi = try std.fmt.parseInt(i32, val, 10);
                    if (dpi <= 0 or dpi > 1200) return error.InvalidResolution;
                    opt.ppi = dpi;
                    break;
                },
                else => return error.Usage,
            };
        }
        return i;
    }
};
// Record byte ranges while decoding so reverse traversal need not retain all
// decompressed pages in memory.
fn native(a: Alloc, bytes: Str, reverse: bool, out: *Io.Writer) !void {
    var reader = Io.Reader.fixed(bytes);
    var offsets: std.ArrayList(usize) = .empty;
    defer offsets.deinit(a);
    while (reader.bufferedLen() > 0) {
        const start = reader.seek;
        var image = try mem.readmemimage(a, &reader);
        defer image.deinit();
        if (reverse) try offsets.append(a, start) else try mem.writememimage(image, out);
    }
    while (offsets.pop()) |start| {
        var r = Io.Reader.fixed(bytes[start..]);
        var image = try mem.readmemimage(a, &r);
        defer image.deinit();
        try mem.writememimage(image, out);
    }
}
fn document(a: Alloc, options: Options, bytes: Str, name: Str, out: *Io.Writer) !void {
    if (bytes.len == 0) return error.EmptyInput;
    if (starts(bytes, "x T ")) {
        const dpi = options.ppi orelse 100;
        if (!options.reverse) return proof.render(a, bytes, dpi, out);
        var rendered = Io.Writer.Allocating.init(a);
        defer rendered.deinit();
        try proof.render(a, bytes, dpi, &rendered.writer);
        return native(a, rendered.written(), true, out);
    }
    if (starts(bytes, "%PDF-")) return error.UnsupportedPdf;
    if (starts(bytes, "%!") or starts(bytes, "\x04%!")) return error.UnsupportedPostScript;
    if (options.ppi != null) return error.ResolutionOnGraphics;
    const opts: ppm.Options = .{ .chan = draw.RGB24 };
    var image = if (starts(bytes, "\x89PNG\r\n\x1a\n"))
        try @import("png.zig").read(a, bytes, opts)
    else if (starts(bytes, "GIF87a") or starts(bytes, "GIF89a"))
        try @import("gif.zig").read(a, bytes, opts, name)
    else if (starts(bytes, "BM"))
        try @import("bmp.zig").read(a, bytes, opts)
    else if (bytes.len > 1 and bytes[0] == 'P' and bytes[1] >= '1' and bytes[1] <= '6')
        try ppm.read(a, bytes, opts)
    else
        return native(a, bytes, options.reverse, out);
    defer image.deinit();
    try mem.writememimage(image, out);
}
pub fn run(io: Io, a: Alloc, args: []const [:0]const u8, out: *Io.Writer) !u8 {
    var opt: Options = .{};
    const files = args[try opt.parse(args)..];
    const count = @max(files.len, 1);
    for (0..count) |index| {
        const name: Str = if (files.len == 0) "-" else files[if (opt.reverse) count - index - 1 else index];
        const file = if (eq(name, "-")) Io.File.stdin() else try Io.Dir.cwd().openFile(io, name, .{});
        defer if (!eq(name, "-")) file.close(io);
        var buf: [8192]u8 = undefined;
        var reader = file.readerStreaming(io, &buf);
        const bytes = try reader.interface.allocRemaining(a, .unlimited);
        defer a.free(bytes);
        document(a, opt, bytes, name, out) catch |err| {
            if (err == error.ResolutionOnGraphics) std.debug.print("page: you can't specify -p with graphic files\n", .{}) else std.debug.print("page: {s}: {s}\n", .{ name, @errorName(err) });
            return 1;
        };
    }
    return 0;
}
test "reverse native stream and preserve truecolor PPM values" {
    const t = std.testing;
    var input = Io.Writer.Allocating.init(t.allocator);
    defer input.deinit();
    try document(t.allocator, .{}, "P3\n1 1\n255\n255 0 0\n", "red", &input.writer);
    try document(t.allocator, .{}, "P3\n1 1\n255\n0 0 255\n", "blue", &input.writer);
    var reversed = Io.Writer.Allocating.init(t.allocator);
    defer reversed.deinit();
    try native(t.allocator, input.written(), true, &reversed.writer);
    var r = Io.Reader.fixed(reversed.written());
    for ([_]u32{ 0x0000ffff, 0xff0000ff }) |expected| {
        var image = try mem.readmemimage(t.allocator, &r);
        defer image.deinit();
        try t.expectEqual(expected, image.rgba(draw.ZP));
    }
    try t.expectEqual(@as(usize, 0), r.bufferedLen());
}
test "reverse two ditroff pages using exact ppi" {
    const t = std.testing;
    var output = Io.Writer.Allocating.init(t.allocator);
    defer output.deinit();
    try document(t.allocator, .{ .reverse = true, .ppi = 20 }, "x T utf\np1\np2\nH0\nV720\nDl 720 0 .\n", "proof", &output.writer);
    var r = Io.Reader.fixed(output.written());
    for ([_]u32{ 0, 255 }) |expected| {
        var image = try mem.readmemimage(t.allocator, &r);
        defer image.deinit();
        try t.expectEqual(draw.Rect(0, 0, 170, 220), image.r);
        try t.expectEqual(expected, image.pixel(draw.Pt(10, 20)));
    }
}
