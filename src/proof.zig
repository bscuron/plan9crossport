// Offscreen proof device. Emit one compressed Plan 9 image per sheet.
const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const Alloc = std.mem.Allocator;
const mem = @import("memdraw.zig");
const draw = @import("draw.zig");
const Book = @import("proofmap.zig").Book;
const Raster = @import("raster.zig").Raster;
const ditroff = @import("ditroff.zig");
const plot = @import("plot/canvas.zig");
const XY = plot.XY;
const word = ditroff.word;
const number = ditroff.number;
fn real(n: anytype) f64 {
    return @floatFromInt(n);
}
fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}
const Options = struct {
    ppi: ?i32 = null,
    font_dir: ?Str = null,
    debug: bool = false,
    views: i32 = 1,
    mag: f64 = 10.0 / 11.0,
    offset: XY = .{},
    fn parse(o: *Options, args: []const [:0]const u8) !usize {
        var i: usize = 0;
        while (i < args.len and args[i].len > 1 and args[i][0] == '-') {
            const arg = args[i];
            i += 1;
            if (eq(arg, "--")) break;
            if (eq(arg, "-d")) {
                o.debug = !o.debug;
                continue;
            }
            const value: Str = if (arg.len > 2) arg[2..] else blk: {
                if (i == args.len) return error.Usage;
                i += 1;
                break :blk args[i - 1];
            };
            if (arg[1] == 'F') {
                o.font_dir = value;
                continue;
            }
            const n = try std.fmt.parseFloat(f64, value);
            if (!std.math.isFinite(n)) return error.InvalidArgument;
            switch (arg[1]) {
                'm' => if (n < 0.1 or n > 10) {
                    std.debug.print("ridiculous mag argument ignored\n", .{});
                } else {
                    o.mag = n;
                },
                '/' => o.views = if (n >= 1 and n <= 40) @intFromFloat(n) else 1,
                'x' => o.offset.x += @trunc(std.math.clamp(n * 100, -1e8, 1e8)),
                'y' => o.offset.y += @trunc(std.math.clamp(n * 100, -1e8, 1e8)),
                else => return error.Usage,
            }
        }
        return i;
    }
};
pub const Preview = struct {
    a: Alloc,
    out: *Io.Writer,
    options: Options,
    book: ?*Book = null,
    faces: [33]Str = @splat("R"),
    face: usize = 1,
    size: i64 = 10,
    resolution: i64 = 720,
    pos: XY = .{},
    raster: ?Raster = null,
    sheet: ?mem.Image = null,
    sheet_dpi: ?i32 = null,
    count: i32 = 0,
    columns: i32 = 1,
    pub fn init(a: Alloc, opt: Options, out: *Io.Writer) Preview {
        var d: Preview = .{ .a = a, .options = opt, .out = out, .columns = if (opt.views == 4) 2 else @min(opt.views, 3) };
        for ([_]Str{ "R", "I", "B", "BI", "CW", "H", "HI", "HB", "S1", "S" }, 1..) |face, i| d.faces[i] = face;
        return d;
    }
    pub fn deinit(d: *Preview) void {
        if (d.raster) |*r| r.deinit();
        if (d.sheet) |*s| s.deinit();
    }
    pub fn control(d: *Preview, line: Str) !void {
        var fields = line;
        const command = word(&fields);
        if (command.len == 0) return;
        switch (command[0]) {
            'r' => {
                d.resolution = try number(&fields);
                if (d.resolution <= 0) return error.InvalidResolution;
            },
            'f' => {
                const n = try number(&fields);
                if (n >= 0 and n < d.faces.len) d.faces[@intCast(n)] = word(&fields);
            },
            else => {},
        }
    }
    fn flush(d: *Preview) !void {
        if (d.count == 0) return;
        try mem.writememimage(d.sheet.?, d.out);
        @memset(d.sheet.?.data, 255);
        d.count = 0;
    }
    fn commit(d: *Preview) !void {
        if (d.raster) |*r| {
            if (d.options.views == 1) {
                try mem.writememimage(r.image, d.out);
            } else {
                const w = r.image.r.max.x;
                const h = r.image.r.max.y;
                if (d.sheet == null) {
                    const rows = @divTrunc(d.options.views + d.columns - 1, d.columns);
                    if (@as(i64, w) * h * rows * d.columns > 256 * 1024 * 1024) return error.ImageTooLarge;
                    d.sheet_dpi = r.dpi;
                    d.sheet = try mem.Image.init(d.a, draw.Rect(0, 0, w * d.columns, h * rows), draw.GREY8);
                    @memset(d.sheet.?.data, 255);
                }
                const x: usize = @intCast(w * @mod(d.count, d.columns));
                const y: usize = @intCast(h * @divTrunc(d.count, d.columns));
                const sheet = d.sheet.?;
                for (0..@intCast(h)) |row| {
                    const offset = (row + y) * sheet.stride + x;
                    @memcpy(sheet.data[offset..][0..r.image.stride], r.image.data[row * r.image.stride ..][0..r.image.stride]);
                }
                d.count += 1;
                if (d.count == d.options.views) try d.flush();
            }
            r.deinit();
            d.raster = null;
        }
    }
    pub fn startPage(d: *Preview, _: i64) !void {
        try d.commit();
        d.pos.y = 0;
        const divisor = @max(1, @round(real(d.resolution) / (100 * d.options.mag)));
        const dpi: i32 = d.options.ppi orelse d.sheet_dpi orelse @intFromFloat(@max(1, @round(real(d.resolution) / divisor)));
        d.raster = try Raster.init(d.a, @divTrunc(dpi * 17, 2), dpi * 11, dpi);
    }
    pub fn endPage(d: *Preview) !void {
        try d.commit();
        try d.flush();
    }
    pub fn select(d: *Preview, n: i64) !void {
        if (n < 0 or n >= d.faces.len) return error.InvalidFont;
        d.face = @intCast(n);
    }
    pub fn move(d: *Preview, x: i64) !void {
        d.pos.x += real(x);
    }
    pub fn motion(d: *Preview, op: u8, n: i64) !void {
        switch (op) {
            'v' => d.pos.y += real(n),
            'V' => d.pos.y = real(n),
            else => d.pos.x = real(n),
        }
    }
    pub fn numeric(d: *Preview, n: i64) !void {
        if (n < 0 or n > 0x10ffff) return;
        var buf: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(@intCast(n), &buf) catch return;
        try d.glyph(buf[0..len]);
    }
    pub fn glyph(d: *Preview, code: Str) !void {
        const r = if (d.raster) |*r| r else return;
        const point = d.pos.mul(720 / real(d.resolution)).add(d.options.offset.mul(720 / real(r.dpi)));
        if (@abs(point.x) > 1e8 or @abs(point.y) > 1e8) return;
        if (d.book) |book| {
            const pixel = point.mul(real(r.dpi) / 720);
            if (try book.glyph(r.image, draw.Pt(@intFromFloat(pixel.x), @intFromFloat(pixel.y)), d.faces[d.face], code, d.size, d.options.mag)) return;
        }
        try r.glyph(code, d.faces[d.face], d.size, @intFromFloat(@round(point.x)), @intFromFloat(@round(point.y)));
    }
    fn delta(data: *Str) !XY {
        const x = try number(data);
        return .{ .x = real(x), .y = real(try number(data)) };
    }
    pub fn drawing(d: *Preview, line: Str) !void {
        if (line.len == 0 or d.raster == null) return;
        const r = &d.raster.?;
        const scale = real(r.dpi) / real(d.resolution);
        var canvas = plot.Canvas.paths(r.image, d.options.offset, scale);
        const p = d.pos;
        var fields = line[1..];
        switch (line[0]) {
            'l' => {
                d.pos = p.add(try delta(&fields));
                canvas.line(p, d.pos);
            },
            'a' => {
                const center = p.add(try delta(&fields));
                d.pos = center.add(try delta(&fields));
                canvas.arc(p, d.pos, center, true);
            },
            'c', 'e' => {
                const w = real(try number(&fields));
                const h = if (line[0] == 'c') w else real(try number(&fields));
                const steps: usize = @intFromFloat(std.math.clamp(@ceil((@abs(w) + @abs(h)) * scale), 16, 4096));
                canvas.state.pos = p;
                for (1..steps + 1) |i| {
                    const rad = 2 * std.math.pi * real(i) / real(steps);
                    canvas.vec(.{ .x = p.x + w * (1 - @cos(rad)) / 2, .y = p.y + h * @sin(rad) / 2 });
                }
                d.pos.x += w;
            },
            'q', '~' => {
                var a = p;
                var b = p;
                var first = true;
                while (true) {
                    const last = ditroff.trim(fields).len == 0;
                    if (!last) d.pos = d.pos.add(try delta(&fields));
                    if (line[0] == '~' or (!first and !last)) canvas.parabola(a.midpoint(b), b.midpoint(d.pos), b);
                    if (last) break;
                    first = false;
                    a = b;
                    b = d.pos;
                }
            },
            else => {},
        }
    }
};
pub fn render(a: Alloc, data: Str, ppi: i32, out: *Io.Writer) !void {
    var preview = Preview.init(a, .{ .ppi = ppi }, out);
    defer preview.deinit();
    try ditroff.convert(&preview, data);
}

pub fn run(io: Io, gpa: Alloc, args: []const [:0]const u8, out: *Io.Writer) !u8 {
    var options: Options = .{};
    const i = try options.parse(args);
    const bin = try std.process.executableDirPathAlloc(io, gpa);
    defer gpa.free(bin);
    const default = try std.fs.path.join(gpa, &.{ bin, "../font" });
    defer gpa.free(default);
    var book: ?Book = Book.open(io, gpa, options.font_dir orelse default, options.debug) catch |err| if (err == error.FileNotFound and options.font_dir == null) null else return err;
    defer if (book) |*b| b.deinit();
    var preview = Preview.init(gpa, options, out);
    if (book) |*b| preview.book = b;
    defer preview.deinit();
    var buf: [8192]u8 = undefined;
    const file = if (i == args.len or eq(args[i], "-")) Io.File.stdin() else try Io.Dir.cwd().openFile(io, args[i], .{});
    defer if (i != args.len and !eq(args[i], "-")) file.close(io);
    var reader = file.readerStreaming(io, &buf);
    const data = try reader.interface.allocRemaining(gpa, .unlimited);
    defer gpa.free(data);
    try ditroff.convert(&preview, data);
    return 0;
}
test "split pages keep clipped line and text in distinct panels" {
    const t = std.testing;
    var output = Io.Writer.Allocating.init(t.allocator);
    defer output.deinit();
    var d = Preview.init(t.allocator, .{ .views = 2, .mag = 0.3 }, &output.writer);
    defer d.deinit();
    try ditroff.convert(&d, "x res 720 1 1\np1\nH-240\nV240\nDl 960 0 .\np2\nH720\nV720\ns24\nf3\ncA\n");
    var reader = Io.Reader.fixed(output.written());
    var image = try mem.readmemimage(t.allocator, &reader);
    defer image.deinit();
    try t.expectEqual(draw.Rect(0, 0, 510, 330), image.r);
    try t.expectEqual(@as(u32, 0), image.pixel(draw.Pt(0, 10)));
    try t.expectEqual(@as(u32, 255), image.pixel(draw.Pt(255, 10)));
    try t.expect(std.mem.min(u8, image.data[15 * 510 ..]) < 128);
}

test "proof -F loads the requested font MAP in a ditroff stream" {
    const t = std.testing;
    var opt = Options{};
    try t.expectEqual(3, try opt.parse(&.{ "-F", "src/font", "-d", "input" }));
    try t.expect(opt.debug);
    var book = try Book.open(t.io, t.allocator, opt.font_dir.?, false);
    defer book.deinit();
    var bytes = Io.Writer.Allocating.init(t.allocator);
    defer bytes.deinit();
    var d = Preview.init(t.allocator, opt, &bytes.writer);
    defer d.deinit();
    d.book = &book;
    try ditroff.convert(&d, "x res 720 1 1\np1\nH720\nV720\ns16\nf1\nCfi\n");
    try t.expect(book.cache.count() > 0);
}
