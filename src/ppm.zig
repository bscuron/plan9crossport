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
// toppm and togif give stdin its own diagnostic. topng treats it as
// a named file even when called through the multicall binary.
pub fn readConverterInput(io: Io, a: Alloc, name: Str, path: ?Str, format: enum { ppm, gif, png }) !?mem.Image {
    const metadata = @import("metadata.zig");
    const file = if (path) |p| Io.Dir.cwd().openFile(io, p, .{}) catch |err| {
        if (err == error.Canceled) return err;
        std.debug.print("{s}: can't open {s}: {s}\n", .{ name, p, metadata.errorText(metadata.pathError(io, p, err)) });
        return null;
    } else Io.File.stdin();
    defer if (path != null) file.close(io);
    var buf: [8192]u8 = undefined;
    var reader = file.readerStreaming(io, &buf);
    var diag: mem.ReadDiagnostic = .{};
    var im = mem.readWithDiagnostic(a, &reader.interface, &diag) catch |err| {
        if (path == null and format != .png)
            std.debug.print("{s}: reading input: {s}\n", .{ name, diag.message(err) })
        else
            std.debug.print("{s}: can't readimage {s}: {s}\n", .{ name, path orelse "<stdin>", diag.message(err) });
        return null;
    };

    // multichan, onechan and memRGBA use a source copy before packing
    // nonstandard layouts. Its scanline rules differ from decoding pixels
    // individually for missing components, mixed grey and palette fields.
    switch (im.chan) {
        d.GREY1, d.GREY2, d.GREY4, d.GREY8, d.CMAP8, d.RGB15, d.RGB16, d.RGB24, d.BGR24, d.RGBA32, d.ARGB32, d.ABGR32, d.XRGB32, d.XBGR32 => return im,
        else => {},
    }
    defer im.deinit();
    var desc: [8]u8 = undefined;
    const alpha = format == .png and std.mem.findScalar(u8, d.chantostr(&desc, im.chan).?, 'a') != null;
    var rgb = try mem.Image.init(a, im.r, if (alpha) d.ABGR32 else d.RGB24);
    errdefer rgb.deinit();
    try mem.memimagedraw(rgb, im.r, im, im.r.min, null, d.ZP, .S);
    return rgb;
}

pub fn toppm(io: Io, a: Alloc, name: Str, argv: Args, out: *Io.Writer) !u8 {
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
    var im = try readConverterInput(io, a, name, if (args.len == 0) null else args[0], .ppm) orelse return 1;
    defer im.deinit();
    var desc: [256]u8 = undefined;
    if (args.len != 0 and comment == null) comment = try std.fmt.bufPrint(&desc, "Converted by Plan 9 from {s}", .{args[0][0..@min(args[0].len, 230)]});
    try write(im, comment orelse "", out);
    return 0;
}

const Parser = struct {
    bytes: Str,
    fn next(p: *Parser) !u8 {
        if (p.bytes.len == 0) return error.EndOfStream;
        const c = p.bytes[0];
        p.bytes = p.bytes[1..];
        return c;
    }
    // readppm.c's Bgetch replaces a comment and its terminating
    // newline with a single separator. Binary samples use next directly.
    fn text(p: *Parser) !u8 {
        const ch = try p.next();
        if (ch != '#') return ch;
        const end = std.mem.findScalar(u8, p.bytes, '\n') orelse {
            p.bytes = "";
            return error.EndOfStream;
        };
        p.bytes = p.bytes[end + 1 ..];
        return '\n';
    }
    fn bit(p: *Parser) !u32 {
        while (true) {
            const ch = try p.text();
            if (ch == '0' or ch == '1') return ch - '0';
        }
    }
    fn number(p: *Parser) !u32 {
        // Skip non-digits, then consume exactly one separator. Further
        // whitespace after the last number belongs to the raw raster.
        var ch = try p.text();
        while (!std.ascii.isDigit(ch)) ch = try p.text();
        var n: u32 = 0;
        while (std.ascii.isDigit(ch)) {
            if (n > (std.math.maxInt(i32) - @as(u32, ch - '0')) / 10) return error.Overflow;
            n = n * 10 + (ch - '0');
            ch = p.text() catch break;
        }
        return n;
    }
};
pub const Options = struct {
    debug: bool = false,
    ycbcr: bool = false,
    indexed: bool = false,
    chan: u32 = d.CMAP8,
    force_rgb: bool = false,
    diffuse: bool = true,
};
pub fn read(a: Alloc, bytes: Str, opt: Options) !mem.Image {
    var p = Parser{ .bytes = bytes };
    if (bytes.len < 2 or try p.next() != 'P') return error.BadFormat;
    const kind = try p.next();
    if (kind < '1' or kind > '6') return error.BadFormat;
    const bitmap = kind == '1' or kind == '4';
    const grey = kind != '3' and kind != '6';
    const width = p.number() catch return error.BadFormat;
    const height = p.number() catch return error.BadFormat;
    const max = if (bitmap) @as(u32, 1) else p.number() catch return error.BadFormat;
    if (width == 0 or height == 0 or max == 0) return error.BadFormat;
    const min_bytes = if (kind == '4') (@as(u64, width) + 7) / 8 else width;
    if (min_bytes * height > p.bytes.len) return error.EndOfStream;
    var source = Samples{ .p = &p, .kind = kind, .grey = grey, .bitmap = bitmap, .max = max };
    return convert(a, width, height, grey, opt, &source);
}
const Triple = [3]i32;
const Samples = struct {
    p: *Parser,
    kind: u8,
    grey: bool,
    bitmap: bool,
    max: u32,
    bits: u8 = 0,
    pub fn pixel(self: *Samples, x: usize, _: usize) !Triple {
        const p = self.p;
        const kind = self.kind;
        const grey = self.grey;
        const max = self.max;
        const bitmap = self.bitmap;
        var bits = self.bits;
        var rgb: Triple = undefined;
        for (0..if (grey) @as(usize, 1) else 3) |i| {
            const n: u32 = switch (kind) {
                '1' => try p.bit(),
                '4' => blk: {
                    // The pinned reader starts at bit 6 and pads the eighth pixel.
                    if (x % 8 == 0) bits = (try p.next()) << 1;
                    const b = bits >> 7;
                    bits <<= 1;
                    break :blk b;
                },
                '2', '3' => try p.number(),
                else => try p.next(),
            };
            // The C reader scales each sample before storing it in a uchar.
            const scaled = @as(u64, if (bitmap) max - n else n) * 255 / max;
            rgb[i] = @as(u8, @truncate(scaled));
        }
        if (grey) rgb = @splat(rgb[0]);
        self.bits = bits;
        return rgb;
    }
};
// Plan 9 jpg does error diffusion in YCbCr by default. Match rgbycc.c
// by comparing the lower corner of each quantized cell in RGB space.
fn floatColor(index: u8) [3]f64 {
    const rgb = d.cmap2rgb(index);
    return .{ @floatFromInt(rgb >> 16), @floatFromInt((rgb >> 8) & 255), @floatFromInt(rgb & 255) };
}
fn ycc(index: u8) u32 {
    const rgb = floatColor(index);
    const y = 0.587 * rgb[1] + 0.114 * rgb[2] + 0.299 * rgb[0];
    const cb = (rgb[2] - y) / 1.772 + 128;
    const cr = (rgb[0] - y) / 1.402 + 128;
    return (@as(u32, @intFromFloat(y)) << 16) | (@as(u32, @intFromFloat(cb)) << 8) | @as(u32, @intFromFloat(cr));
}
fn nearestYcc(scaled: [3]u8) u8 {
    const y: f32 = @floatFromInt(scaled[0] - 8);
    const cb = @as(f32, @floatFromInt(scaled[1])) - 136;
    const cr = @as(f32, @floatFromInt(scaled[2])) - 136;
    const rgb = [3]f64{ y + 1.402 * cr, y - 0.34414 * cb - 0.71414 * cr, y + 1.772 * cb };
    var best: f64 = std.math.inf(f64);
    var choice: u8 = 0;
    for (0..256) |i| {
        const c = floatColor(@intCast(i));
        if (y == 240 and 0.587 * c[1] + 0.114 * c[2] + 0.299 * c[0] < 240) continue;
        var delta: f64 = 0;
        for (rgb, c) |x, v| delta += (x - v) * (x - v);
        if (delta < best) {
            best = delta;
            choice = @intCast(i);
        }
    }
    return choice;
}
pub fn convert(a: Alloc, width: u32, height: u32, grey: bool, opt: Options, source: anytype) !mem.Image {
    const chan = if (grey and !opt.force_rgb and opt.chan == d.RGB24) d.GREY8 else opt.chan;
    var im = try mem.Image.init(a, d.Rect(0, 0, @intCast(width), @intCast(height)), chan);
    errdefer im.deinit();
    const errors = try a.alloc(Triple, if (chan == d.CMAP8 and opt.diffuse) width + 1 else 0);
    defer a.free(errors);
    @memset(errors, @splat(0));
    var palette: [4096]?u8 = @splat(null);
    for (0..height) |y| {
        var carry: Triple = @splat(0);
        for (0..width) |x| {
            var rgb = try source.pixel(x, y);
            const pixel: u32 = switch (chan) {
                d.GREY8 => @intCast(@divTrunc(rgb[0] * 721 + rgb[1] * 7154 + rgb[2] * 2125, 10000)),
                d.RGB24 => @intCast(rgb[0] * 65536 + rgb[1] * 256 + rgb[2]),
                d.CMAP8 => blk: {
                    var scaled: [3]u8 = undefined;
                    for (0..3) |i| {
                        if (errors.len != 0) rgb[i] += errors[x][i];
                        const clamped = std.math.clamp(rgb[i], 0, 255);
                        if (!grey and !opt.indexed) rgb[i] = clamped;
                        scaled[i] = @intCast((clamped & 240) + 8);
                    }
                    const key = (@as(usize, scaled[0] >> 4) << 8) | (scaled[1] & 240) | (scaled[2] >> 4);
                    const idx = palette[key] orelse if (opt.ycbcr) nearestYcc(scaled) else d.rgb2cmap(scaled[0], scaled[1], scaled[2]);
                    palette[key] = idx;
                    if (errors.len != 0) {
                        const color = if (opt.ycbcr) ycc(idx) else d.cmap2rgb(idx);
                        for (0..3) |i| {
                            const delta = rgb[i] - @as(i32, @intCast((color >> @intCast(16 - 8 * i)) & 255));
                            const t = (3 * delta) >> 4;
                            errors[x][i] = t + carry[i];
                            errors[x + 1][i] += t;
                            carry[i] = delta - 3 * t;
                        }
                    }
                    break :blk idx;
                },
                else => return error.InvalidChannel,
            };
            im.put(d.Pt(@intCast(x), @intCast(y)), pixel);
        }
    }
    return im;
}
fn ppmUsage(format: Format) u8 {
    if (format == .jpg) {
        std.debug.print("usage: jpg -39cdefFkJrtv -W winsize [file.jpg ...]\n", .{});
        return 1;
    }
    if (format == .gif) {
        std.debug.print("usage: gif -39cdektv -W winsize [file.gif ...]\n", .{});
        return 1;
    }
    if (format == .bmp or format == .yuv) {
        std.debug.print("usage: {s} -39cdektv -W winsize [file.{s} ...]\n", .{ @tagName(format), @tagName(format) });
        return 1;
    }
    if (format == .png) {
        std.debug.print("usage: png -39cdekrtv -W winsize [file.png ...]\n", .{});
        return 1;
    }
    std.debug.print("usage: ppm -39cdektv -W winsize [file.ppm ...]\n", .{});
    return 1;
}
pub const Format = enum { ppm, png, bmp, gif, yuv, jpg };
pub fn run(format: Format, io: Io, a: Alloc, env: *const std.process.Environ.Map, name: Str, argv: Args, out: *Io.Writer) !u8 {
    return show(format, io, a, env, name, argv, out) catch |err| {
        if (err == error.PngDiagnostic) return 1;
        if (format == .bmp and err == error.BadBitmapMagic) {
            std.debug.print("{s}: bad magic number, not a BMP file\n", .{name});
            return 1;
        }
        if (err != error.BadWindowSize) return err;
        const newline: Str = switch (format) {
            .png, .jpg, .gif => "\n",
            else => "",
        };
        std.debug.print("{s}: initdraw failed: muxrpc: unexpected eof{s}", .{ @tagName(format), newline });
        return 1;
    };
}

const Input = struct {
    io: Io,
    a: Alloc,
    format: Format,
    command: Str,
    output: bool,
    opt: Options,
    args: Args,
    fields: bool,
    direct: bool,
    index: usize = 0,
    status: u8 = 0,
    previous: Str = (mem.ReadDiagnostic{}).previous,

    fn path(self: Input) Str {
        return if (self.args.len == 0) "<stdin>" else self.args[self.index - 1];
    }

    fn open(self: *Input) !?Io.File {
        const metadata = @import("metadata.zig");
        while (self.index < @max(1, self.args.len)) {
            self.index += 1;
            self.status = 0;
            if (self.args.len == 0) return Io.File.stdin();
            const file = Io.Dir.cwd().openFile(self.io, self.path(), .{}) catch |err| {
                if (err == error.Canceled) return err;
                self.previous = metadata.errorText(metadata.pathError(self.io, self.path(), err));
                std.debug.print("{s}: can't open {s}: {s}\n", .{ @tagName(self.format), self.path(), self.previous });
                self.status = 1;
                continue;
            };
            return file;
        }
        return null;
    }

    fn failed(self: *Input, reason: Str) void {
        std.debug.print("{s}: decode {s} failed: {s}\n", .{ @tagName(self.format), self.path(), reason });
        self.status = 1;
    }

    fn gifFailure(self: *Input, data: Str, err: anyerror) !void {
        var buf: [80]u8 = undefined;
        const reason: Str = switch (err) {
            error.Truncated => if (data.len < 13) "ReadGIF: can't read header: " else return err,
            error.BadSignature => try std.fmt.bufPrint(&buf, "ReadGIF: can't recognize format {s}", .{std.mem.sliceTo(data[0..6], 0)}),
            error.NoImage => "ReadGIF: no picture in file",
            error.ShortData => "ReadGIF: can't read data: ",
            error.ShortControl => "ReadGIF: read error: ",
            error.ShortExtension => "ReadGIF: can't read extension: ",
            error.UnknownExtension => "ReadGIF: unknown extension",
            error.ShortColorMap => "ReadGIF: short read on color map",
            error.ShortDescriptor => "ReadGIF: can't read image descriptor: ",
            else => return err,
        };
        self.failed(reason);
    }

    fn jpegFailure(self: *Input, sequence: *const @import("jpeg.zig").Sequence, err: anyerror) !void {
        var buf: [120]u8 = undefined;
        const m = sequence.markers;
        const reason: Str = switch (err) {
            error.Truncated, error.BadLength => "ReadJPG: read error: ",
            error.InvalidJPEG => "ReadJPG: unrecognized marker in header",
            error.ExpectedMarker => try std.fmt.bufPrint(&buf, "ReadJPG: expecting marker; found 0x{x} at offset {d}\n", .{ m.found, m.offset }),
            error.ZeroMarker => try std.fmt.bufPrint(&buf, "ReadJPG: expecting marker; saw 00 at offset {d}", .{m.offset}),
            error.TableClass => try std.fmt.bufPrint(&buf, "ReadJPG: unknown {s} table class {d}", .{ m.table, m.found >> 4 }),
            error.TableIndex => try std.fmt.bufPrint(&buf, "ReadJPG: unknown {s} table index {d}", .{ m.table, m.found & 15 }),
            error.ZeroSampling => "non-positive sampling factor (Hsamp or Vsamp)",
            error.ProgressiveComponents => "ReadJPG: image must have 1 or 3 components",
            error.BaselineComponents => "ReadJPG: can't handle scan not 3 components",
            // Breadjpg returns a nil image without setting %r for these.
            error.EmptyImage, error.UnsupportedJPEG => "",
            else => return err,
        };
        std.debug.print("jpg: decode {s}{s} failed: {s}\n", .{ self.path(), if (sequence.second) @as(Str, "-2") else "", reason });
        self.status = 1;
    }

    fn decode(self: *Input, file: Io.File, data: Str, sequence: *@import("jpeg.zig").Sequence) !?mem.Image {
        return switch (self.format) {
            .ppm => read(self.a, data, self.opt) catch |err| {
                const reason: Str = switch (err) {
                    error.BadFormat, error.Overflow => "bad file format",
                    error.EndOfStream => "error reading file",
                    else => return err,
                };
                self.failed(reason);
                return null;
            },
            .png => try @import("png.zig").readCommand(self.a, data, self.opt, self.command),
            .jpg => sequence.frame() catch |err| {
                try self.jpegFailure(sequence, err);
                return null;
            },
            .yuv => blk: {
                const im = @import("yuv.zig").read(self.a, data, self.opt) catch |err| {
                    if (err != error.BadFrameSize) return err;
                    self.failed(self.previous);
                    return null;
                };
                // torgbv and totruecolor clear %r on successful conversion.
                self.previous = "unknown file size";
                break :blk im;
            },
            .bmp => blk: {
                const bmp = @import("bmp.zig");
                if (file.stat(self.io)) |stat| {
                    if (stat.kind == .named_pipe or stat.kind == .unix_domain_socket)
                        break :blk try bmp.readPipe(self.a, data, self.opt);
                } else |err| if (err == error.Canceled) return err;
                break :blk try bmp.readCommand(self.a, data, self.opt);
            },
            .gif => @import("gif.zig").read(self.a, data, self.opt, if (self.output) self.path() else null) catch |err| {
                try self.gifFailure(data, err);
                return null;
            },
        };
    }

    fn contents(self: Input, file: Io.File, reader: *Io.Reader) !Str {
        return switch (self.format) {
            .jpg => "",
            .yuv => try @import("yuv.zig").frameBytes(self.io, self.a, file, reader),
            else => try reader.allocRemaining(self.a, .unlimited),
        };
    }

    fn jpeg(self: Input, reader: *Io.Reader) @import("jpeg.zig").Sequence {
        return .{ .a = self.a, .reader = reader, .opt = self.opt, .jpeg = .{ .direct = self.direct, .fields = self.fields, .legacy = true } };
    }

    pub fn nextPage(self: *Input, pages: *Io.Writer) !bool {
        while (try self.open()) |file| {
            defer if (self.args.len != 0) file.close(self.io);
            var buf: [8192]u8 = undefined;
            var reader = file.readerStreaming(self.io, &buf);
            var sequence = self.jpeg(&reader.interface);
            const data = try self.contents(file, &reader.interface);
            defer self.a.free(data);
            var im = try self.decode(file, data, &sequence) orelse continue;
            defer im.deinit();
            try mem.writememimage(im, pages);
            return true;
        }
        return false;
    }
};

fn show(format: Format, io: Io, a: Alloc, env: *const std.process.Environ.Map, name: Str, argv: Args, out: *Io.Writer) !u8 {
    var args = argv;
    var opt = Options{ .indexed = format == .gif };
    var raw = false;
    var compressed = false;
    var direct = false;
    var fields = false;
    var movie = false;
    var decode_only = false;
    var quiet = false;
    const viewer = @import("imageview.zig");
    var size = viewer.Winsize{ .name = name };
    var selected = false;
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        const flags = args[0][1..];
        args = args[1..];
        if (std.mem.eql(u8, flags, "-")) break;
        for (flags, 0..) |c, k| switch (c) {
            'W' => {
                const val: Str = if (k + 1 < flags.len) flags[k + 1 ..] else blk: {
                    if (args.len == 0) return ppmUsage(format);
                    defer args = args[1..];
                    break :blk args[0];
                };
                size.spec = val;
                break;
            },
            '9' => raw = true,
            'c' => compressed = true,
            'e' => opt.diffuse = false,
            'k' => {
                opt.chan = d.GREY8;
                selected = true;
            },
            'v' => {
                opt.chan = d.CMAP8;
                selected = true;
            },
            'd' => quiet = true,
            '3', 't' => {
                compressed = true;
                opt.chan = d.RGB24;
                if (c == '3') opt.force_rgb = true;
            },
            'D' => {
                if (format != .png) return ppmUsage(format);
                opt.debug = true;
            },
            'r', 'y' => {
                if (format == .jpg) direct = c == 'r' else if (format != .png or c != 'r') return ppmUsage(format);
            },
            'f', 'F', 'J' => {
                if (format != .jpg) return ppmUsage(format);
                if (c == 'J') decode_only = true else fields = true;
                if (c == 'F') movie = true;
            },
            else => return ppmUsage(format),
        };
    }
    const display = !raw and !compressed and !quiet and !decode_only;
    if (display and !selected) opt.chan = d.RGB24;
    var input = Input{ .io = io, .a = a, .format = format, .command = name, .output = raw or compressed, .opt = opt, .args = args, .fields = fields, .direct = direct };
    if (display and !movie and format != .gif) {
        if (try viewer.browse(io, a, env, @tagName(format), size, &input)) return 0;
        return input.status;
    }
    var gif_session = viewer.Session{};
    defer gif_session.close();
    while (try input.open()) |file| {
        defer if (args.len != 0) file.close(io);
        var buf: [8192]u8 = undefined;
        var reader = file.readerStreaming(io, &buf);
        var sequence = input.jpeg(&reader.interface);
        if (movie and display) {
            const quit = viewer.follow(io, a, env, "jpg", size, &sequence) catch |err| {
                try input.jpegFailure(&sequence, err);
                continue;
            };
            if (quit) return 0;
            continue;
        }
        if (format == .gif and display) {
            const gif = @import("gif.zig");
            var frames = Io.Writer.Allocating.init(a);
            defer frames.deinit();
            var anim = gif.Animation{ .out = &frames.writer, .viewer_frames = true };
            defer anim.delays.deinit(a);
            {
                const data = try input.contents(file, &reader.interface);
                defer a.free(data);
                gif.animate(a, data, opt, &anim) catch |err| {
                    try input.gifFailure(data, err);
                    continue;
                };
            }
            const playback = try frames.toOwnedSlice();
            defer a.free(playback);
            anim.delays.shrinkAndFree(a, anim.delays.items.len);
            if (try gif_session.playGif(io, a, env, playback, size, anim.delays.items, anim.loops)) return 0;
            continue;
        }
        const data = try input.contents(file, &reader.interface);
        defer a.free(data);
        while (true) {
            var im = try input.decode(file, data, &sequence) orelse break;
            defer im.deinit();
            if (raw and !decode_only) {
                var desc: [8]u8 = undefined;
                const channel = if (format == .gif or format == .jpg) im.chan else opt.chan;
                try out.print("{s:>11} ", .{d.chantostr(&desc, channel).?});
                for ([_]i32{ im.r.min.x, im.r.min.y, im.r.max.x, im.r.max.y }) |coord| {
                    try out.print("{d:>11} ", .{@as(u32, @intCast(coord))});
                }
                try out.writeAll(im.data);
            } else if (compressed and !decode_only) try mem.writememimage(im, out);
            if (!movie) break;
            try out.flush();
        }
        if ((raw or compressed) and input.status == 0) {
            if (args.len > 1) std.debug.print("{s}: exiting after one file\n", .{@tagName(format)});
            break;
        }
    }
    return input.status;
}

test "PPM decimal scanning, byte scaling and binary delimiters" {
    const t = std.testing;
    const opts: Options = .{ .chan = d.GREY8 };
    var pgm = try read(t.allocator, "P2 2x1 (3): 4,-5", opts);
    defer pgm.deinit();
    try t.expectEqualSlices(u8, &.{ 84, 169 }, pgm.data);
    var raw = try read(t.allocator, "P5 3 1 255#grey\n\n# ", opts);
    defer raw.deinit();
    try t.expectEqualSlices(u8, "\n# ", raw.data);
    try t.expectError(error.BadFormat, read(t.allocator, "P2 2147483648 1 9 7", opts));
    try t.expectError(error.EndOfStream, read(t.allocator, "P1 3 1 1#truncated", opts));
}
