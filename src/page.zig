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
    search: ?@import("dvi.zig").Search = null,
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
    const post = starts(bytes, "%!") or starts(bytes, "\x04%!");
    const dvi = starts(bytes, "\xf7\x02");
    if (starts(bytes, "x T ") or post or dvi) {
        const dpi = options.ppi orelse 100;
        var rendered = Io.Writer.Allocating.init(a);
        defer rendered.deinit();
        const target = if (options.reverse) &rendered.writer else out;
        if (dvi) try @import("dvi.zig").render(a, bytes, dpi, target, options.search) else if (post) try @import("postscript/dpost.zig").render(a, bytes, dpi, target) else try proof.render(a, bytes, dpi, target);
        if (options.reverse) try native(a, rendered.written(), true, out);
        return;
    }
    if (starts(bytes, "%PDF-")) return @import("pdf/render.zig").render(a, bytes, options.ppi orelse 100, options.exact, options.reverse, out);
    if (options.ppi != null) return error.ResolutionOnGraphics;
    if (starts(bytes, "\x00\x00\x01\x00")) return @import("ico.zig").read(a, bytes, false, false, out);
    const opts: ppm.Options = .{ .chan = draw.RGB24 };
    var image = if (starts(bytes, "\x89PNG\r\n\x1a\n"))
        try @import("png.zig").read(a, bytes, opts)
    else if (starts(bytes, "GIF87a") or starts(bytes, "GIF89a"))
        try @import("gif.zig").read(a, bytes, opts, name)
    else if (starts(bytes, "\xff\xd8"))
        try @import("jpeg.zig").read(a, bytes, opts, .{})
    else if (starts(bytes, "BM"))
        try @import("bmp.zig").read(a, bytes, opts)
    else if (bytes.len > 1 and bytes[0] == 'P' and bytes[1] >= '1' and bytes[1] <= '6')
        try ppm.read(a, bytes, opts)
    else
        return native(a, bytes, options.reverse, out);
    defer image.deinit();
    try mem.writememimage(image, out);
}
pub fn run(io: Io, a: Alloc, env: *const std.process.Environ.Map, args: []const [:0]const u8, out: *Io.Writer, title: Str) !u8 {
    var opt: Options = .{};
    if (env.get("TEXFONTS")) |dirs| opt.search = .{ .io = io, .dirs = dirs };
    const interactive = @import("window.zig").enabled(env);
    var data = Io.Writer.Allocating.init(a);
    defer data.deinit();
    const target = if (interactive) &data.writer else out;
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
        document(a, opt, bytes, name, target) catch |err| {
            if (err == error.ResolutionOnGraphics) std.debug.print("page: you can't specify -p with graphic files\n", .{}) else std.debug.print("page: {s}: {s}\n", .{ name, @errorName(err) });
            return 1;
        };
    }
    if (interactive) try @import("pageview.zig").run(io, a, env, title, data.written(), args);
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

test "dpost and ditroff render identical glyphs, escaped text, and vectors" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const data = "x T utf\np1\ns10\nf1\nH720\nV240\ncA\n72B\n67(\n33)\nf3\nH1440\nV720\ncZ\nDl 200 300 .\nDc 300\nDa 50 50 50 -50\nD~ 100 200 100 -200\n";
    var post = Io.Writer.Allocating.init(a);
    try @import("tr2post.zig").convertInput(t.io, a, ".", &.{}, data, &post.writer);
    var direct = Io.Writer.Allocating.init(a);
    var from_ps = Io.Writer.Allocating.init(a);
    try document(a, .{ .ppi = 50 }, data, "input", &direct.writer);
    try document(a, .{ .ppi = 50 }, post.written(), "output", &from_ps.writer);
    try t.expectEqualSlices(u8, direct.written(), from_ps.written());
}
test "text2post tab, overstrike, escaping and form feed reach the preview" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var post = Io.Writer.Allocating.init(a);
    _ = try @import("text2post.zig").convert(t.io, a, ".", null, &.{"-fCourier"}, "A\tB\x08C\n(Ω)\x0cZ\n", &post.writer);
    var images = Io.Writer.Allocating.init(a);
    try document(a, .{ .ppi = 72 }, post.written(), "text", &images.writer);
    var reader = Io.Reader.fixed(images.written());
    for (0..2) |i| {
        var im = try mem.readmemimage(a, &reader);
        defer im.deinit();
        var first = false;
        var far = false;
        for (20..38) |y| for (18..82) |x| {
            if (im.pixel(draw.Pt(@intCast(x), @intCast(y))) != 255) {
                if (x < 38) first = true;
                if (x >= 67) far = true;
            }
        };
        try t.expect(first);
        try t.expectEqual(i == 0, far);
    }
    try t.expectEqual(0, reader.bufferedLen());
}

test "tr2post offsets, magnification and aspect precede landscape rotation" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const data = "x T utf\np1\nH720\nV720\nDl 720 0 .\np2\nH720\nV1440\nDl 720 0 .\n";
    var post = Io.Writer.Allocating.init(a);
    try @import("tr2post.zig").convertInput(t.io, a, ".", &.{ "-x1", "-y1", "-m2", "-a2", "-pl" }, data, &post.writer);
    var images = Io.Writer.Allocating.init(a);
    try document(a, .{ .ppi = 20 }, post.written(), "landscape", &images.writer);
    var reader = Io.Reader.fixed(images.written());
    for ([_]u32{ 0, 255 }) |ink| {
        var image = try mem.readmemimage(a, &reader);
        defer image.deinit();
        try t.expectEqual(draw.Rect(0, 0, 170, 220), image.r);
        try t.expectEqual(ink, image.pixel(draw.Pt(100, 139)));
        try t.expectEqual(255, image.pixel(draw.Pt(100, 99)));
        try t.expectEqual(255, image.pixel(draw.Pt(20, 20)));
    }
}

test "text2post magnifies glyphs after translating physical margins" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var post = Io.Writer.Allocating.init(a);
    _ = try @import("text2post.zig").convert(t.io, a, ".", null, &.{ "-fCourier", "-x1", "-y1", "-m2" }, "A\n", &post.writer);
    var images = Io.Writer.Allocating.init(a);
    try document(a, .{ .ppi = 72 }, post.written(), "offset", &images.writer);
    var reader = Io.Reader.fixed(images.written());
    var im = try mem.readmemimage(a, &reader);
    defer im.deinit();
    var count: usize = 0;
    for (im.data, 0..) |gray, index| {
        if (gray == 255) continue;
        count += 1;
        const x = index % im.stride;
        const y = index / im.stride;
        try t.expect(x >= 76 and x < 98 and y >= 78 and y <= 102);
    }
    try t.expect(count > 20);
}

test "tr2post forms rotate, outline and flush a partial last sheet" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const data = "x T utf\np1\nH720\nV720\nDl 720 0 .\np2\nH720\nV1440\nDl 720 0 .\np3\nH720\nV2160\nDl 720 0 .\n";
    var post = Io.Writer.Allocating.init(a);
    try @import("tr2post.zig").convertInput(t.io, a, ".", &.{"-n2"}, data, &post.writer);
    var images = Io.Writer.Allocating.init(a);
    try document(a, .{ .ppi = 72 }, post.written(), "forms", &images.writer);
    var reader = Io.Reader.fixed(images.written());
    for (0..2) |index| {
        var image = try mem.readmemimage(a, &reader);
        defer image.deinit();
        try t.expectEqual(draw.Rect(0, 0, 612, 792), image.r);
        try t.expectEqual(0, image.pixel(draw.Pt(300, 396)));
        try t.expectEqual(0, image.pixel(draw.Pt(53, 200)));
        try t.expectEqual(0, image.pixel(draw.Pt(if (index == 0) 99 else 191, 720)));
        try t.expectEqual(@as(u32, if (index == 0) 0 else 255), image.pixel(draw.Pt(145, 320)));
    }
    try t.expectEqual(0, reader.bufferedLen());
}

test "selected dpost picture pages scale and clip without DSC page markers" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source = "%!PS\n% Version 3.3.2 prologue for troff files.\n%%Page: 1 1\n" ++
        "%ps_include: begin\n%ps_include: variables begin\n" ++
        "/llx 0 def\n/lly 0 def\n/urx 612 def\n/ury 792 def\n/w 0 def\n/o 0 def\n/s 0 def\n" ++
        "/cx 2250 def\n/cy -2700 def\n/sx 3060 def\n/sy 3960 def\n/ax 0.5 def\n/ay 0.5 def\n/rot 0 def\n" ++
        "%ps_include: variables end\n%ps_include: inclusion begin\n" ++
        " % Version 3.3.2 prologue for troff files.\n %%EndSetup\n720 720 3600 720 Dl\n %%EndPage: 1 1\n" ++
        "%ps_include: inclusion end\n%ps_include: end\n%%EndPage: 1 1\n";
    var images = Io.Writer.Allocating.init(a);
    try document(a, .{ .ppi = 72 }, source, "embedded", &images.writer);
    var reader = Io.Reader.fixed(images.written());
    var im = try mem.readmemimage(a, &reader);
    defer im.deinit();
    try t.expectEqual(0, im.pixel(draw.Pt(108, 108)));
    try t.expectEqual(0, im.pixel(draw.Pt(252, 108)));
    try t.expectEqual(255, im.pixel(draw.Pt(253, 108)));
    try t.expectEqual(255, im.pixel(draw.Pt(72, 72)));
    try t.expectEqual(0, reader.bufferedLen());
}
