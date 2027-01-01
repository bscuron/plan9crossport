// tweak(1): bitmap and subfont editor.
const std = @import("std");
const Io = std.Io;
const Alloc = std.mem.Allocator;
const Str = []const u8;
const d = @import("draw.zig");
const mem = @import("memdraw.zig");
const R = d.Rectangle;
const P = d.Point;
const Font = @import("font.zig").Font;
const utf = @import("utf.zig");

const Char = extern struct {
    x: [2]u8,
    top: u8,
    bottom: u8,
    left: i8,
    width: u8,

    fn start(c: Char) i32 {
        return std.mem.readInt(u16, &c.x, .little);
    }
    fn move(c: *Char, delta: i32) void {
        std.mem.writeInt(u16, &c.x, @intCast(c.start() + delta), .little);
    }
};

const Metrics = struct {
    height: i32,
    ascent: i32,
    info: []Char, // includes the final right edge
    offset: u32 = 0, // for display only

    fn n(m: Metrics) usize {
        return m.info.len - 1;
    }

    fn index(m: Metrics, x: i32) ?usize {
        for (m.info[0..m.n()], 0..) |c, i| {
            if (c.start() <= x and x < m.info[i + 1].start()) return i;
        }
        return null;
    }

    fn range(text: Str) ![2]u32 {
        const rune = utf.decode(text) orelse return error.InvalidCharacter;
        var first: u32 = rune.value;
        var last = first;
        if (rune.width != text.len) {
            var it = std.mem.splitScalar(u8, text, '-');
            if (!std.ascii.isHex(text[0])) return error.InvalidCharacter;
            first = @truncate(parse.unsignedHex(it.first()).value);
            last = if (it.next()) |s| @truncate(parse.unsignedHex(s).value) else first;
            if (last < first) return error.InvalidRange;
        }
        return .{ first, last };
    }
};

// Cursor masks are byte lists. Faces are square rasters with a depth
// inferred from the first row, and the opposite input polarity.
const Format = enum { image, face, cursor };

fn unpackHex(bytes: Str, dest: []u8, face: bool) !usize {
    const invalid = if (face) error.InvalidFace else error.InvalidCursor;
    var src = bytes;
    var n: usize = 0;
    while (src.len > 0) {
        if (std.mem.startsWith(u8, src, "0x")) {
            src = src[2..];
        } else if (std.ascii.isHex(src[0])) {
            if (n >= dest.len or src.len < 2) return invalid;
            const value = std.fmt.parseInt(u8, src[0..2], 16) catch return invalid;
            dest[n] = if (face) ~value else value;
            n += 1;
            src = src[2..];
        } else {
            if (face and std.mem.findScalar(u8, ", \t", src[0]) == null) return invalid;
            src = src[1..];
        }
    }
    return n;
}

fn readHex(a: Alloc, bytes: Str, format: Format) !mem.Image {
    if (format == .cursor) {
        var data: [256]u8 = undefined;
        const n = try unpackHex(std.mem.sliceTo(bytes, 0), &data, false);
        const side: i32 = switch (n) {
            64 => 16,
            256 => 32,
            else => return error.InvalidCursor,
        };
        const im = try mem.Image.init(a, d.Rect(0, 0, side, 2 * side), d.GREY1);
        @memcpy(im.data, data[0..n]);
        return im;
    }
    const side = std.mem.countScalar(u8, bytes, '\n');
    if (side == 0 or side > std.math.maxInt(i32)) return error.InvalidFace;
    var rows = std.mem.splitScalar(u8, bytes, '\n');
    var first = try a.alloc(u8, side);
    defer a.free(first);
    const width = try unpackHex(rows.first(), first, true);
    if (width * 8 % side != 0 or width > bytes.len / 2 / side) return error.InvalidFace;
    const channel = switch (width * 8 / side) {
        1 => d.GREY1,
        2 => d.GREY2,
        4 => d.GREY4,
        8 => d.CMAP8,
        else => return error.InvalidFace,
    };
    var im = try mem.Image.init(a, d.Rect(0, 0, @intCast(side), @intCast(side)), channel);
    errdefer im.deinit();
    @memcpy(im.data[0..width], first[0..width]);
    for (1..side) |i| {
        if (try unpackHex(rows.next().?, im.data[i * width ..][0..width], true) != width) return error.InvalidFace;
    }
    return im;
}

fn writeHex(im: mem.Image, format: Format, out: *Io.Writer) !void {
    const cursor = format == .cursor;
    const word: usize = if (cursor) 1 else if (d.Dx(im.r) < 32 or im.depth == 1) 2 else 4;
    const buf = try im.a.alloc(u8, d.bytesperline(im.r, im.depth) + word);
    defer im.a.free(buf);
    @memset(buf, 0);
    if (cursor) try out.writeByte('{');
    var y = im.r.min.y;
    while (y < im.r.max.y) : (y += 1) {
        _ = try mem.unloadmemimage(im, d.Rect(im.r.min.x, y, im.r.max.x, y + 1), buf);
        var j: usize = 0;
        while (j * 8 < @as(usize, @intCast(d.Dx(im.r))) * im.depth) : (j += word) {
            try out.print("0x{x}, ", .{buf[j..][0..word]});
        }
        if (!cursor) {
            try out.writeByte('\n');
        } else if (y == @divTrunc(d.Dy(im.r), 2) - 1) {
            try out.writeAll("},\n{");
        } else if (y == d.Dy(im.r) - 1) {
            try out.writeAll("}\n");
        } else try out.writeAll("\n\t");
    }
}

// All magnified views refer to their original document. Character views
// use an index, so changing an earlier glyph's physical width moves them too.
const Document = struct {
    image: mem.Image,
    metrics: ?Metrics = null,
    format: Format = .image,
    name: []u8,
    modified: bool = false,

    fn deinit(doc: *Document) void {
        const a = doc.image.a;
        if (doc.metrics) |m| a.free(m.info);
        a.free(doc.name);
        doc.image.deinit();
    }

    fn read(a: Alloc, name: Str, in: *Io.Reader) !Document {
        var diagnostic = mem.ReadDiagnostic{ .display = true, .previous = "" };
        return readWithDiagnostic(a, name, in, &diagnostic);
    }

    fn readWithDiagnostic(a: Alloc, name: Str, in: *Io.Reader, diagnostic: *mem.ReadDiagnostic) !Document {
        const prefix = in.peek(11) catch |err| if (err == error.EndOfStream) return error.ShortPrefix else return err;
        const body = prefix[@intFromBool(prefix[0] == '{')..];
        const format: Format = if (std.mem.startsWith(u8, body, "0x") and body[4] == ',') .cursor else if (std.mem.startsWith(u8, prefix, "0x")) .face else .image;
        if (format != .image) {
            const data = try in.allocRemaining(a, .unlimited);
            defer a.free(data);
            var image = try readHex(a, data, format);
            errdefer image.deinit();
            return .{ .image = image, .format = format, .name = try a.dupe(u8, name) };
        }
        var image = try mem.readWithDiagnostic(a, in, diagnostic);
        errdefer image.deinit();
        const path = try a.dupe(u8, name);
        errdefer a.free(path);
        var doc = Document{ .image = image, .name = path };
        const header = in.take(36) catch |err| if (err == error.EndOfStream) return doc else return err;
        var fields: [3]i32 = undefined;
        for (&fields, 0..) |*v, i| v.* = std.fmt.parseInt(i32, std.mem.trim(u8, header[i * 12 ..][0..12], " "), 10) catch return doc;
        // readsubfonti failure leaves the already loaded bitmap open.
        if (fields[0] < 1 or fields[0] > 65536) return doc;
        const info = try a.alloc(Char, @intCast(fields[0] + 1));
        defer if (doc.metrics == null) a.free(info);
        const bytes = std.mem.sliceAsBytes(info);
        if (try in.readSliceShort(bytes) != bytes.len) return doc;
        var x = image.r.min.x;
        for (info) |c| {
            if (c.start() < x or c.start() > image.r.max.x) return doc;
            x = c.start();
        }
        doc.metrics = .{ .height = fields[1], .ascent = fields[2], .info = info };
        return doc;
    }

    fn scaledCursor(doc: Document) !Document {
        const cursor = @import("cursor.zig");
        const large = cursor.scalecursor(.{ .offset = d.ZP, .clr = doc.image.data[0..32].*, .set = doc.image.data[32..64].* });
        const a = doc.image.a;
        var image = try mem.Image.init(a, d.Rect(0, 0, 32, 64), d.GREY1);
        errdefer image.deinit();
        @memcpy(image.data[0..128], &large.clr);
        @memcpy(image.data[128..], &large.set);
        return .{ .image = image, .format = .cursor, .name = try a.dupe(u8, "") };
    }

    fn write(doc: Document, out: *Io.Writer) !void {
        if (doc.format != .image and doc.image.depth <= 4) return writeHex(doc.image, doc.format, out);
        try mem.writememimage(doc.image, out);
        if (doc.metrics) |m| {
            try out.print("{d:>11} ", .{m.n()});
            for ([_]i32{ m.height, m.ascent }) |value| {
                var buf: [11]u8 = undefined;
                try out.print("{s:>11} ", .{try std.fmt.bufPrint(&buf, "{d}", .{value})});
            }
            try out.writeAll(std.mem.sliceAsBytes(m.info));
        }
    }

    fn save(doc: *Document, io: Io) !void {
        const file = try Io.Dir.cwd().createFile(io, doc.name, .{});
        defer file.close(io);
        var buf: [8192]u8 = undefined;
        var writer = file.writerStreaming(io, &buf);
        try doc.write(&writer.interface);
        try writer.interface.flush();
        doc.modified = false;
    }

    fn rect(doc: Document, i: usize) R {
        const info = doc.metrics.?.info;
        return d.Rect(info[i].start(), doc.image.r.min.y, info[i + 1].start(), doc.image.r.max.y);
    }

    fn bounds(doc: Document, i: usize) void {
        const r = doc.rect(i);
        const c = &doc.metrics.?.info[i];
        var top: ?i32 = null;
        var bottom: i32 = 0;
        var y = r.min.y;
        while (y < r.max.y) : (y += 1) {
            var x = r.min.x;
            while (x < r.max.x) : (x += 1) {
                if (doc.image.pixel(d.Pt(x, y)) == 0) continue;
                if (top == null) top = y - r.min.y;
                bottom = y - r.min.y + 1;
                break;
            }
        }
        c.top = @truncate(@as(u32, @intCast(top orelse 0)));
        c.bottom = @truncate(@as(u32, @intCast(bottom)));
    }

    fn paint(doc: *Document, p: P, value: u8) void {
        if (!d.ptinrect(p, doc.image.r)) return;
        const pixel = if (doc.image.chan == d.GREY8) value else mem.encode(doc.image.chan, (d.cmap2rgb(value) << 8) | 255);
        doc.image.put(p, pixel);
        doc.modified = true;
        if (doc.metrics) |m| if (m.index(p.x)) |i| doc.bounds(i);
    }

    fn count(doc: *Document, n: usize) !void {
        const m = &doc.metrics.?;
        if (n == m.n()) return;
        if (n == 0 or n > 65536) return error.InvalidCount;
        const a = doc.image.a;
        const info = try a.alloc(Char, n + 1);
        errdefer a.free(info);
        const kept = @min(info.len, m.info.len);
        @memcpy(info[0..kept], m.info[0..kept]);
        @memset(info[kept..], .{ .x = m.info[m.n()].x, .top = 0, .bottom = 0, .left = 0, .width = 0 });
        if (n < m.n()) {
            var r = doc.image.r;
            r.max.x = info[n].start();
            try doc.reshape(r, doc.image.chan);
        }
        a.free(m.info);
        m.info = info;
        doc.modified = true;
    }

    fn reshape(doc: *Document, r: R, channel: u32) !void {
        var image = try mem.Image.init(doc.image.a, r, channel);
        errdefer image.deinit();
        try mem.memimagedraw(image, r, doc.image, r.min, null, d.ZP, .S);
        doc.image.deinit();
        doc.image = image;
        doc.modified = true;
    }

    fn imageWidth(doc: *Document, i: usize, w: i32) !void {
        const glyph = doc.rect(i);
        const delta = w - d.Dx(glyph);
        if (delta == 0) return;
        const m = doc.metrics.?;
        if (w < 0 or w > 65535 or m.info[m.n()].start() + delta > 65535) return error.InvalidWidth;
        var r = doc.image.r;
        r.max.x = try std.math.add(i32, r.max.x, delta);
        var image = try mem.Image.init(doc.image.a, r, doc.image.chan);
        errdefer image.deinit();
        var left = r;
        left.max.x = @min(glyph.max.x, glyph.max.x + delta);
        var right = r;
        right.min.x = glyph.max.x + delta;
        if (d.Dx(left) > 0) try mem.memimagedraw(image, left, doc.image, left.min, null, d.ZP, .S);
        if (d.Dx(right) > 0) try mem.memimagedraw(image, right, doc.image, d.Pt(glyph.max.x, r.min.y), null, d.ZP, .S);
        doc.image.deinit();
        doc.image = image;
        for (m.info[i + 1 ..]) |*c| c.move(delta);
        doc.modified = true;
    }
};

test "tweak changes a physical glyph width without changing advances or adjacent glyphs" {
    const t = std.testing;
    var in = Io.Reader.fixed(@embedFile("font/lucm/latin1.9"));
    var doc = try Document.read(t.allocator, "latin1.9", &in);
    defer doc.deinit();
    const before = doc.rect('A');
    const advance = doc.metrics.?.info['A'].width;
    const p = d.Pt(before.max.x, 2);
    doc.paint(p, 255);
    try doc.imageWidth('A', d.Dx(before) + 3);
    try t.expectEqual(advance, doc.metrics.?.info['A'].width);
    try t.expectEqual(p.x + 3, doc.rect('B').min.x);
    try t.expectEqual(0, doc.image.pixel(p));
    try t.expect(doc.image.pixel(d.Pt(p.x + 3, p.y)) != 0);
    try doc.imageWidth('A', d.Dx(before));
    try t.expect(doc.image.pixel(p) != 0);
    try doc.count(67);
    try doc.count(69);
    try t.expectEqual(0, d.Dx(doc.rect(68)));
    try doc.imageWidth(68, 2);
    const corner = doc.rect(68).min;
    doc.paint(d.addpt(corner, d.Pt(0, 3)), 255);
    const c = &doc.metrics.?.info[68];
    try t.expectEqual(3, c.top);
    try t.expectEqual(4, c.bottom);
    doc.paint(d.addpt(corner, d.Pt(0, 3)), 0);
    try t.expectEqual(0, c.bottom);
    doc.metrics.?.offset = 0x40;
    try t.expectEqual([2]u32{ 65, 65 }, try Metrics.range("A"));
    try t.expectEqual([2]u32{ 65, 67 }, try Metrics.range("41-43"));
    var out: Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    try doc.write(&out.writer);
    const header = out.written().len - doc.metrics.?.info.len * 6 - 36;
    try t.expectEqualStrings("         69          15          13 ", out.written()[header..][0..36]);
    const sf = try @import("font.zig").Subfont.load(t.allocator, out.written());
    var image = sf.bits;
    defer image.deinit();
    try t.expectEqualSlices(u8, doc.image.data, image.data);
    try t.expectEqualSlices(u8, std.mem.sliceAsBytes(doc.metrics.?.info), sf.table);
}

fn fill(screen: mem.Image, area: R, color: u32) void {
    var r = area;
    if (!d.rectclip(&r, screen.r)) return;
    var y = r.min.y;
    while (y < r.max.y) : (y += 1) {
        var x = r.min.x;
        while (x < r.max.x) : (x += 1) screen.put(d.Pt(x, y), color);
    }
}

fn line(screen: mem.Image, font: *Font, y: i32, text: Str) !void {
    if (y < 0 or y >= screen.r.max.y) return;
    fill(screen, d.Rect(1, y, screen.r.max.x - 1, y + font.height), d.cmap2rgb(0xdd));
    var x: i32 = 2;
    var rest = text;
    while (utf.decode(rest)) |r| {
        if (x >= screen.r.max.x) break;
        rest = rest[r.width..];
        const g = try font.glyph(r.value) orelse continue;
        g.render(screen, d.Pt(x, y), screen.r, 0xff);
        x += g.advance;
    }
}

// Masks and hotspots from draw/tweak.c. X11 takes the original
// 16-pixel form, while the other backends use scalecursor.
const cursors = @import("cursor.zig");
const Pointer = enum {
    arrow,
    sweep,
    box,
    sight,
    pixel,
    busy,
    skull,

    fn shape(pointer: Pointer, x11: bool) ?cursors.Cursor2 {
        const small: cursors.Cursor = switch (pointer) {
            .arrow => return null,
            .sweep => .{
                .offset = d.Pt(-7, -7),
                .clr = .{
                    0x03, 0xc0, 0x03, 0xc0, 0x03, 0xc0, 0x03, 0xc0,
                    0x03, 0xc0, 0x03, 0xc0, 0xff, 0xff, 0xff, 0xff,
                    0xff, 0xff, 0xff, 0xff, 0x03, 0xc0, 0x03, 0xc0,
                    0x03, 0xc0, 0x03, 0xc0, 0x03, 0xc0, 0x03, 0xc0,
                },
                .set = .{
                    0x00, 0x00, 0x01, 0x80, 0x01, 0x80, 0x01, 0x80,
                    0x01, 0x80, 0x01, 0x80, 0x01, 0x80, 0x7f, 0xfe,
                    0x7f, 0xfe, 0x01, 0x80, 0x01, 0x80, 0x01, 0x80,
                    0x01, 0x80, 0x01, 0x80, 0x01, 0x80, 0x00, 0x00,
                },
            },
            .box => .{
                .offset = d.Pt(-7, -7),
                .clr = .{
                    0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
                    0xff, 0xff, 0xf8, 0x1f, 0xf8, 0x1f, 0xf8, 0x1f,
                    0xf8, 0x1f, 0xf8, 0x1f, 0xf8, 0x1f, 0xff, 0xff,
                    0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
                },
                .set = .{
                    0x00, 0x00, 0x7f, 0xfe, 0x7f, 0xfe, 0x7f, 0xfe,
                    0x70, 0x0e, 0x70, 0x0e, 0x70, 0x0e, 0x70, 0x0e,
                    0x70, 0x0e, 0x70, 0x0e, 0x70, 0x0e, 0x70, 0x0e,
                    0x7f, 0xfe, 0x7f, 0xfe, 0x7f, 0xfe, 0x00, 0x00,
                },
            },
            .sight => .{
                .offset = d.Pt(-7, -7),
                .clr = .{
                    0x1f, 0xf8, 0x3f, 0xfc, 0x7f, 0xfe, 0xfb, 0xdf,
                    0xf3, 0xcf, 0xe3, 0xc7, 0xff, 0xff, 0xff, 0xff,
                    0xff, 0xff, 0xff, 0xff, 0xe3, 0xc7, 0xf3, 0xcf,
                    0x7b, 0xdf, 0x7f, 0xfe, 0x3f, 0xfc, 0x1f, 0xf8,
                },
                .set = .{
                    0x00, 0x00, 0x0f, 0xf0, 0x31, 0x8c, 0x21, 0x84,
                    0x41, 0x82, 0x41, 0x82, 0x41, 0x82, 0x7f, 0xfe,
                    0x7f, 0xfe, 0x41, 0x82, 0x41, 0x82, 0x41, 0x82,
                    0x21, 0x84, 0x31, 0x8c, 0x0f, 0xf0, 0x00, 0x00,
                },
            },
            .pixel => .{
                .offset = d.Pt(-7, -7),
                .clr = .{
                    0x1f, 0xf8, 0x3f, 0xfc, 0x7f, 0xfe, 0xf8, 0x1f,
                    0xf0, 0x0f, 0xe0, 0x07, 0xe0, 0x07, 0xfe, 0x7f,
                    0xfe, 0x7f, 0xe0, 0x07, 0xe0, 0x07, 0xf0, 0x0f,
                    0x78, 0x1f, 0x7f, 0xfe, 0x3f, 0xfc, 0x1f, 0xf8,
                },
                .set = .{
                    0x00, 0x00, 0x0f, 0xf0, 0x31, 0x8c, 0x21, 0x84,
                    0x41, 0x82, 0x41, 0x82, 0x41, 0x82, 0x40, 0x02,
                    0x40, 0x02, 0x41, 0x82, 0x41, 0x82, 0x41, 0x82,
                    0x21, 0x84, 0x31, 0x8c, 0x0f, 0xf0, 0x00, 0x00,
                },
            },
            .busy => .{
                .offset = d.Pt(-7, -7),
                .clr = .{
                    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
                    0x00, 0x00, 0x00, 0x0c, 0x00, 0x8e, 0x1d, 0xc7,
                    0xff, 0xe3, 0xff, 0xf3, 0xff, 0xff, 0x7f, 0xfe,
                    0x3f, 0xf8, 0x17, 0xf0, 0x03, 0xe0, 0x00, 0x00,
                },
                .set = .{
                    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
                    0x00, 0x00, 0x00, 0x08, 0x00, 0x04, 0x00, 0x82,
                    0x04, 0x41, 0xff, 0xe1, 0x5f, 0xf1, 0x3f, 0xfe,
                    0x17, 0xf0, 0x03, 0xe0, 0x00, 0x00, 0x00, 0x00,
                },
            },
            .skull => .{
                .offset = d.Pt(-7, -7),
                .clr = .{
                    0x00, 0x00, 0x00, 0x00, 0xc0, 0x03, 0xe7, 0xe7,
                    0xff, 0xff, 0xff, 0xff, 0x3f, 0xfc, 0x1f, 0xf8,
                    0x0f, 0xf0, 0x3f, 0xfc, 0xff, 0xff, 0xff, 0xff,
                    0xef, 0xf7, 0xc7, 0xe3, 0x00, 0x00, 0x00, 0x00,
                },
                .set = .{
                    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xc0, 0x03,
                    0xe7, 0xe7, 0x3f, 0xfc, 0x0f, 0xf0, 0x0d, 0xb0,
                    0x07, 0xe0, 0x06, 0x60, 0x37, 0xec, 0xe4, 0x27,
                    0xc3, 0xc3, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
                },
            },
        };
        if (!x11) return cursors.scalecursor(small);
        return cursors.decodeX11(&cursors.encode(small, null)) catch unreachable;
    }
};

fn outline(screen: mem.Image, clip: R, r: R, w: i32, color: u32) void {
    const outer = d.insetrect(r, -w);
    for ([_]R{
        d.Rect(outer.min.x, outer.min.y, outer.max.x, r.min.y),
        d.Rect(outer.min.x, r.max.y, outer.max.x, outer.max.y),
        d.Rect(outer.min.x, r.min.y, r.min.x, r.max.y),
        d.Rect(r.max.x, r.min.y, outer.max.x, r.max.y),
    }) |edge| {
        var part = edge;
        if (d.rectclip(&part, clip)) fill(screen, part, color);
    }
}

const View = struct {
    doc: *Document,
    index: ?usize = null,
    region: ?R = null,
    mag: i32 = 1,
    top: i32 = 0,
    labels: i32 = 0,
    end: i32 = 0,
    columns: i32 = 1,

    fn root(v: View) bool {
        return v.index == null and v.region == null;
    }

    fn rect(v: View) R {
        if (v.index) |i| return v.doc.rect(i);
        return v.region orelse v.doc.image.r;
    }

    fn fits(v: View, next: Document) bool {
        if (!d.rectinrect(v.rect(), next.image.r) or v.doc.image.depth != next.image.depth) return false;
        if ((v.doc.format == .image) != (next.format == .image)) return false;
        if (v.index) |i| {
            const m = next.metrics orelse return false;
            return i < m.n() and d.eqrect(v.rect(), next.rect(i));
        }
        return next.metrics == null;
    }

    fn box(v: View) R {
        return d.Rect(2, v.top + 1, 2 + @min(v.columns, d.Dx(v.rect())) * v.mag, v.labels - 2);
    }

    // Sweep edges can be exactly at the exclusive right or bottom
    // boundary. Unlike point(), these transforms also work outside a view.
    fn real(v: View, p: P) P {
        const origin = v.box().min;
        var q = d.subpt(p, origin);
        if (v.columns < d.Dx(v.rect())) {
            const h = d.Dy(v.rect()) *| v.mag +| 1;
            const row = @divTrunc(q.y, h);
            q.y -= row * h;
            q.x += row * v.columns * v.mag;
        }
        const offset = d.divpt(q, v.mag);
        return d.Pt(v.rect().min.x +| offset.x, v.rect().min.y +| offset.y);
    }

    fn screenPoint(v: View, p: P) P {
        var q = d.subpt(p, v.rect().min);
        if (v.columns < d.Dx(v.rect())) {
            const row = @divTrunc(q.x, v.columns);
            q.x -= row * v.columns;
            q.y = q.y *| v.mag +| row *| (d.Dy(v.rect()) *| v.mag +| 1);
        } else q.y *|= v.mag;
        return d.Pt(2 +| q.x *| v.mag, v.top +| 1 +| q.y);
    }

    fn snap(v: View, p: P) P {
        return v.screenPoint(v.real(p));
    }

    fn point(v: View, p: P) ?P {
        if (p.y <= v.top or p.y >= v.labels - 1 or p.x < 2) return null;
        const r = v.rect();
        const row = d.Dy(r) *| v.mag +| 1;
        const y = p.y - v.top - 1;
        const x = @divTrunc(p.x - 2, v.mag);
        if (x >= v.columns or @mod(y, row) == row - 1) return null;
        const dx = @divTrunc(y, row) * v.columns + x;
        if (dx >= d.Dx(r)) return null;
        return d.Pt(r.min.x + dx, r.min.y + @divTrunc(@mod(y, row), v.mag));
    }

    fn label(v: View, buf: []u8, second: bool) !Str {
        const r = v.rect();
        if (!second) {
            var suffix: [24]u8 = undefined;
            const zoom = if (v.root()) "" else try std.fmt.bufPrint(&suffix, "mag: {d} ", .{v.mag});
            const suffix_text = if (v.root() and v.doc.format == .cursor) try std.fmt.bufPrint(&suffix, " cursor:{d}", .{d.Dx(r)}) else "";
            return std.fmt.bufPrint(buf, "depth:{d} r:{d} {d}  {d} {d} {s} file: {s}{s}", .{ v.doc.image.depth, r.min.x, r.min.y, r.max.x, r.max.y, zoom, v.doc.name, suffix_text });
        }
        const m = v.doc.metrics.?;
        if (v.index) |i| {
            const c = m.info[i];
            const rune = m.offset +% @as(u32, @intCast(i));
            var bytes: [4]u8 = undefined;
            const n = utf.runetochar(&bytes, rune);
            return std.fmt.bufPrint(buf, "c(hex): {x} c(char): {s} x: {d} top: {d} bottom: {d} left: {d} width: {d} iwidth: {d}", .{ rune, bytes[0..n], c.start(), c.top, c.bottom, c.left, c.width, d.Dx(r) });
        }
        return std.fmt.bufPrint(buf, "offset(hex): {x} n:{d}  height:{d}  ascent:{d}", .{ m.offset, m.n(), m.height, m.ascent });
    }

    fn draw(v: *View, screen: mem.Image, font: *Font, top: i32) !void {
        v.top = top;
        v.columns = @max(1, @divTrunc(d.Dx(screen.r) - 4, v.mag));
        const r = v.rect();
        const h = d.Dy(r) *| v.mag;
        const rows = 1 +| @divTrunc(d.Dx(r), v.columns);
        v.labels = top +| 2 +| rows *| (h +| 1);
        v.end = v.labels +| 1 +| font.height * if (v.doc.metrics == null) @as(i32, 1) else 2;
        var row: i32 = 0;
        var y = top;
        while (row < rows and y < screen.r.max.y) : (row += 1) {
            const start = r.min.x + row * v.columns;
            const cols = @min(r.max.x - start, v.columns);
            const end = 2 + cols * v.mag;
            fill(screen, d.Rect(1, y, 3 + @min(d.Dx(r), v.columns) * v.mag, y + 1), 0);
            y += 1;
            if (row == 0) fill(screen, d.Rect(1, y, 2, y +| h +| 1), 0);
            if (row == rows - 1) {
                fill(screen, d.Rect(end, y, end + 1, y +| h +| 1), 0);
                fill(screen, d.Rect(1, y +| h, end, y +| h +| 1), 0);
            }
            var sy = y;
            var py = r.min.y;
            while (py < r.max.y and sy < screen.r.max.y) : (py += 1) {
                var x: i32 = 0;
                while (x < cols) : (x += 1) {
                    const p = d.Pt(start + x, py);
                    const im = v.doc.image;
                    const rgb = if (v.mag == 1 or im.chan == d.GREY8) im.rgba(p) >> 8 else d.cmap2rgb(@intCast(im.pixel(p) * (255 / @as(u32, (@as(u32, 1) << @intCast(im.depth)) - 1))));
                    const sx = 2 + x * v.mag;
                    fill(screen, d.Rect(sx, sy, sx + v.mag, sy + v.mag), rgb);
                }
                sy += v.mag;
            }
            y +|= h;
        }
        var buf: [Io.Dir.max_path_bytes + 256]u8 = undefined;
        try line(screen, font, v.labels, try v.label(&buf, false));
        if (v.doc.metrics != null) try line(screen, font, v.labels +| font.height, try v.label(&buf, true));
    }
};

const Menu = @import("memmenu.zig");
const items = [_]Str{ "open", "read", "write", "copy", "char", "pixels", "close", "exit" };
const Action = enum { open, read, write, copy, char, pixels, close, exit };
const parse = @import("strtol.zig");

// tweak checks the first byte, then uses atoi (suffixes are ignored).
fn decimal(comptime T: type, text: Str) !T {
    if (!std.ascii.isDigit(text[0])) return error.InvalidValue;
    return std.math.cast(T, parse.signedDecimal(text).value) orelse error.InvalidValue;
}

const Field = enum { @"c(hex)", @"c(char)", x, top, bottom, cursor, mag, but1, but2, @"invert-on-copy", file, depth, r, @"offset(hex)", n, height, ascent, left, width, iwidth, open, char };

fn hitField(font: *Font, text: Str, x: i32) !?Field {
    var tag: ?Field = null;
    var i: usize = 0;
    while (i < text.len) {
        const j = std.mem.findScalarPos(u8, text, i, ' ') orelse text.len;
        if (tag == .file and !std.mem.startsWith(u8, text[i..j], "cursor:")) {
            if (2 + try font.stringWidth(text[0..j]) >= x) return .file;
            i = j + 1;
            continue;
        }
        if (std.mem.findScalar(u8, text[i..j], ':')) |end| tag = std.meta.stringToEnum(Field, text[i..][0..end]);
        if (2 + try font.stringWidth(text[0..@min(text.len, j + 1)]) >= x) return tag;
        i = j + 1;
    }
    return null;
}

const Prompt = struct { field: Field, index: ?usize };
const Editor = struct {
    io: Io,
    a: Alloc,
    views: std.ArrayList(View) = .empty,
    mag: i32 = 4,
    buttons: [2]u8 = .{ 0, 255 },
    invert: bool = false,
    menu: ?Menu = null,
    last_hit: i32 = 0,
    action: ?Action = null,
    prompt: ?Prompt = null,
    input: [1024]u8 = undefined,
    len: usize = 0,
    message: [1024]u8 = undefined,
    message_len: usize = 0,
    message_visible: bool = false,
    previous: u32 = 0,
    pos: P = d.ZP,
    magnify: ?usize = null,
    painting: ?usize = null,
    paint_value: u8 = 0,
    sweep: ?struct { index: usize, start: P, copy: bool } = null,
    source: ?struct { index: usize, doc: *Document, r: R } = null,

    fn deinit(e: *Editor) void {
        for (e.views.items) |v| if (v.root()) {
            v.doc.deinit();
            e.a.destroy(v.doc);
        };
        e.views.deinit(e.a);
    }
    fn say(e: *Editor, comptime format: Str, args: anytype) void {
        e.message_visible = true;
        e.message_len = if (std.fmt.bufPrint(&e.message, format, args)) |msg| msg.len else |_| 0;
    }
    fn load(e: *Editor, path: Str) ?Document {
        const file = Io.Dir.cwd().openFile(e.io, path, .{}) catch |err| {
            e.say("can't open {s}: {s}", .{ path, @import("metadata.zig").errorText(err) });
            return null;
        };
        defer file.close(e.io);
        var buf: [8192]u8 = undefined;
        var reader = file.readerStreaming(e.io, &buf);
        var diagnostic = mem.ReadDiagnostic{ .display = true, .previous = "" };
        return Document.readWithDiagnostic(e.a, path, &reader.interface, &diagnostic) catch |err| {
            switch (err) {
                error.ReadFailed => e.say("can't read {s}: {s}", .{ path, @import("metadata.zig").errorText(reader.err orelse error.InputOutput) }),
                error.ShortPrefix => e.say("can't read {s}: ", .{path}),
                error.InvalidFace => e.say("ill-formed face file {s}", .{path}),
                error.InvalidCursor => e.say("ill-formed cursor file {s}", .{path}),
                else => e.say("can't read bitmap file {s}: {s}", .{ path, diagnostic.message(err) }),
            }
            return null;
        };
    }
    fn open(e: *Editor, path: Str, initial: bool) !void {
        const doc = try e.a.create(Document);
        errdefer e.a.destroy(doc);
        doc.* = e.load(path) orelse {
            e.a.destroy(doc);
            return;
        };
        errdefer doc.deinit();
        try e.views.ensureUnusedCapacity(e.a, 2);
        if (initial and doc.format == .cursor and d.Dx(doc.image.r) == 16) {
            const extra = try e.a.create(Document);
            errdefer e.a.destroy(extra);
            extra.* = try doc.scaledCursor();
            e.views.appendAssumeCapacity(.{ .doc = doc });
            e.views.appendAssumeCapacity(.{ .doc = extra });
        } else e.views.appendAssumeCapacity(.{ .doc = doc });
    }
    fn closeChildren(e: *Editor, doc: *Document, replacement: ?Document) void {
        var i = e.views.items.len;
        while (i > 0) {
            i -= 1;
            const v = e.views.items[i];
            if (v.doc == doc and !v.root() and (replacement == null or !v.fits(replacement.?))) _ = e.views.orderedRemove(i);
        }
    }
    fn controls(e: *Editor, buf: []u8) !Str {
        return std.fmt.bufPrint(buf, "mag: {d}  but1: {d}  but2: {d}  invert-on-copy: {s}", .{ e.mag, e.buttons[0], e.buttons[1], if (e.invert) "y" else "n" });
    }
    fn draw(e: *Editor, screen: mem.Image, font: *Font) !void {
        screen.fill(0xffffffff);
        var buf: [1280]u8 = undefined;
        try line(screen, font, 1, try e.controls(&buf));
        var y = font.height + 2;
        for (e.views.items) |*view| {
            try view.draw(screen, font, y);
            y = view.end;
        }
        const bottom = screen.r.max.y - font.height - 1;
        fill(screen, d.Rect(1, bottom - 1, screen.r.max.x, bottom), 0);
        const msg = if (e.prompt) |p| try std.fmt.bufPrint(&buf, "{s}: {s}", .{ switch (p.field) {
            .open => "file",
            .char => "char (hex or character or hex-hex)",
            else => @tagName(p.field),
        }, e.input[0..e.len] }) else e.message[0..e.message_len];
        fill(screen, d.Rect(1, bottom, screen.r.max.x, screen.r.max.y), 0xffffff);
        if (e.message_visible or e.prompt != null) try line(screen, font, bottom, msg);
        e.preview(screen, font);
        if (e.menu) |m| try m.draw(screen, font, &items);
    }

    fn ask(e: *Editor, field: Field, index: ?usize) void {
        e.message_visible = true;
        e.prompt = .{ .field = field, .index = index };
        e.len = 0;
        e.message_len = 0;
    }
    fn key(e: *Editor, k: u32) !void {
        const prompt = e.prompt orelse return;
        switch (k) {
            '\n', '\r' => {
                e.prompt = null;
                if (e.len != 0) e.edit(prompt, e.input[0..e.len]) catch |err| {
                    if (err == error.OutOfMemory) return err;
                    const msg: Str = switch (prompt.field) {
                        .mag => "illegal magnification",
                        .file => "illegal file name",
                        .depth => "illegal ldepth",
                        .r => if (err == error.SubfontRectangle) "can't change rectangle of subfont\n" else "illegal rectangle",
                        .ascent => "illegal ascent",
                        .height => "illegal height",
                        .@"offset(hex)" => "illegal offset",
                        .n => "illegal n",
                        .iwidth => "illegal iwidth",
                        .char => if (err == error.InvalidRange) "invalid range" else "illegal hex character",
                        else => "illegal value",
                    };
                    e.say("{s}", .{msg});
                };
            },
            0x15 => e.len = 0,
            8 => e.len -|= 1,
            else => {
                if (e.len + 4 <= e.input.len) e.len += utf.runetochar(e.input[e.len..][0..4], k);
            },
        }
    }
    fn edit(e: *Editor, p: Prompt, text: Str) !void {
        const f = p.field;
        const v = if (p.index) |i| &e.views.items[i] else null;
        switch (f) {
            .open => return e.open(text, false),
            .mag => {
                const n = try decimal(u8, text);
                if (n == 0 or n > 20) return error.InvalidMagnification;
                if (v) |view| view.mag = n else e.mag = n;
                return;
            },
            .but1, .but2 => {
                e.buttons[@intFromBool(f == .but2)] = try decimal(u8, text);
                return;
            },
            .@"invert-on-copy" => {
                e.invert = switch (text[0]) {
                    'y', '1' => true,
                    'n', '0' => false,
                    else => return error.InvalidValue,
                };
                return;
            },
            else => {},
        }
        const view = v.?;
        const doc = view.doc;
        switch (f) {
            .@"c(hex)", .@"c(char)", .x, .top, .bottom, .cursor => return e.say("cannot edit {s} in file {s}", .{ @tagName(f), doc.name }),
            .file => {
                for (text) |b| if (b <= ' ') return error.InvalidName;
                if (std.mem.eql(u8, text, doc.name)) return;
                const path = try e.a.dupe(u8, text);
                e.a.free(doc.name);
                doc.name = path;
                doc.modified = true;
                return;
            },
            .depth => {
                const depth = try decimal(u8, text);
                if (depth > 8) return error.InvalidDepth;
                if (depth == doc.image.depth) return;
                return doc.reshape(doc.image.r, switch (depth) {
                    1 => d.GREY1,
                    2 => d.GREY2,
                    4 => d.GREY4,
                    8 => d.CMAP8,
                    // C's xlog2 logs non-powers of two but returns zero,
                    // so allocimage rejects the channel after marking the edit.
                    else => {
                        std.debug.print("log2 {d} = 0\n", .{depth});
                        doc.modified = true;
                        return e.say("image alloc failed: allocimage: bad channel descriptor", .{});
                    },
                });
            },
            .r => {
                if (doc.metrics != null) return error.SubfontRectangle;
                var rest = text;
                var b: [4]i32 = undefined;
                for (&b) |*x| {
                    const parsed = parse.number(rest, false);
                    x.* = @bitCast(@as(u32, @truncate(parsed.value)));
                    rest = parsed.rest;
                }
                if (b[2] <= b[0] or b[3] <= b[1]) return error.InvalidRectangle;
                const r = d.Rect(b[0], b[1], b[2], b[3]);
                try doc.reshape(r, doc.image.chan);
                e.closeChildren(doc, doc.*);
                return;
            },
            else => {},
        }
        const m = if (doc.metrics) |*m| m else return error.NotSubfont;
        if (f == .char) {
            if (doc.image.depth > 8) return e.say("image has depth {d}; can't handle >8", .{doc.image.depth});
            const range = try Metrics.range(text);
            var code = range[0];
            while (true) : (code += 1) {
                if (code < m.offset or code - m.offset >= m.n()) return e.say("0x{x} not in font {s}", .{ code, doc.name });
                try e.views.append(e.a, .{ .doc = doc, .mag = e.mag, .index = code - m.offset });
                if (code == range[1]) break;
            }
            return;
        }
        if (f == .@"offset(hex)") {
            const parsed = parse.unsignedHex(text);
            if (!std.ascii.isHex(text[0]) or parsed.rest.len != 0) return error.InvalidValue;
            m.offset = @truncate(parsed.value);
            return;
        }
        const number = try decimal(u31, text);
        switch (f) {
            .n => {
                if (number == m.n()) return;
                try doc.count(number);
                e.closeChildren(doc, null);
            },
            .height => {
                if (number == m.height) return;
                m.height = number;
            },
            .ascent => {
                if (number > m.height) return error.InvalidAscent;
                if (number == m.ascent) return;
                m.ascent = number;
            },
            .left, .width, .iwidth => {
                const i = view.index orelse return error.InvalidValue;
                const c = &m.info[i];
                if (f == .iwidth) return doc.imageWidth(i, number);
                if (f == .width) {
                    if (c.width == number) return;
                    c.width = @truncate(number);
                } else {
                    if (c.left == number) return;
                    c.left = @bitCast(@as(u8, @truncate(number)));
                }
            },
            else => return error.InvalidValue,
        }
        doc.modified = true;
    }

    fn choose(e: *Editor, action: Action, i: usize) !void {
        const view = e.views.items[i];
        const doc = view.doc;
        switch (action) {
            .read => {
                const next = e.load(doc.name) orelse return;
                e.closeChildren(doc, next);
                doc.deinit();
                doc.* = next;
            },
            .write => {
                doc.save(e.io) catch |err| return e.say("can't write {s}: {s}", .{ doc.name, @import("metadata.zig").errorText(err) });
                e.say("wrote {s}", .{doc.name});
            },
            .char => {
                if (doc.metrics == null) return e.say("not a subfont", .{});
                e.ask(.char, i);
            },
            .close => {
                if (view.root()) {
                    if (doc.modified) {
                        e.say("{s} modified", .{doc.name});
                        doc.modified = false;
                        return;
                    }
                    e.closeChildren(doc, null);
                    doc.deinit();
                    e.a.destroy(doc);
                }
                _ = e.views.orderedRemove(i);
            },
            else => {},
        }
    }

    fn confirm(e: *Editor) bool {
        var ok = true;
        for (e.views.items) |v| if (v.doc.modified) {
            e.say("{s} modified", .{v.doc.name});
            v.doc.modified = false;
            ok = false;
        };
        return ok;
    }

    fn pointer(e: *Editor) Pointer {
        if (e.prompt != null) return .busy;
        if (e.sweep != null or e.source != null) return .box;
        if (e.magnify != null and e.previous == 0) return .sweep;
        if (e.action) |a| return switch (a) {
            .pixels => .pixel,
            .copy => .sweep,
            .exit => .skull,
            else => .sight,
        };
        return .arrow;
    }

    fn destination(e: *Editor) ?struct { view: View, area: R } {
        const src = e.source orelse return null;
        for (e.views.items) |v| {
            if (e.pos.y < v.top or e.pos.y >= v.end) continue;
            const end = v.snap(e.pos);
            const start = d.Pt(end.x -| d.Dx(src.r) *| v.mag, end.y -| d.Dy(src.r) *| v.mag);
            const area = d.Rpt(start, end);
            if (d.rectXrect(area, v.box())) return .{ .view = v, .area = area };
        }
        return null;
    }

    fn preview(e: *Editor, screen: mem.Image, font: *Font) void {
        const clip = d.Rect(1, font.height + 2, screen.r.max.x - 1, screen.r.max.y - font.height - 2);
        if (e.sweep) |sw| {
            const v = e.views.items[sw.index];
            outline(screen, clip, d.canonrect(d.Rpt(sw.start, v.snap(e.pos))), 4, 0xff0000);
        }
        if (e.source) |src| {
            const v = e.views.items[src.index];
            outline(screen, clip, d.Rpt(v.screenPoint(src.r.min), v.screenPoint(src.r.max)), 1, d.cmap2rgb(54));
            if (e.destination()) |dst| outline(screen, clip, dst.area, 4, 0xff0000);
        }
    }

    fn paste(e: *Editor, v: View, p: P) !void {
        const src = e.source.?;
        const doc = v.doc;
        // The target cursor marks the rectangle's lower-right corner.
        // Clip before translating between potentially distant origins.
        var area = d.Rpt(d.Pt(p.x -| d.Dx(src.r), p.y -| d.Dy(src.r)), p);
        if (!d.rectclip(&area, v.rect())) return;
        const sp = d.subpt(src.r.max, d.subpt(p, area.min));
        try mem.memimagedraw(doc.image, area, src.doc.image, sp, null, d.ZP, .S);
        if (e.invert) {
            var y = area.min.y;
            while (y < area.max.y) : (y += 1) {
                var x = area.min.x;
                while (x < area.max.x) : (x += 1) {
                    const q = d.Pt(x, y);
                    doc.image.put(q, ~doc.image.pixel(q));
                }
            }
        }
        if (doc.metrics) |m| {
            for (0..m.n()) |i| if (d.rectXrect(doc.rect(i), area)) doc.bounds(i);
        }
        doc.modified = true;
    }

    fn mouse(e: *Editor, s: mem.Image, font: *Font, p: P, buttons: u32) !bool {
        e.pos = p;
        const down = e.previous == 0 and buttons != 0;
        e.previous = buttons;
        if (e.prompt != null) return false;
        if (e.menu) |*menu| {
            if (buttons & 4 != 0) {
                _ = menu.motion(p);
                return false;
            }
            const selection = menu.layout.select(p);
            const offset = menu.layout.offset;
            e.menu = null;
            if (buttons != 0 or selection == null) return false;
            e.last_hit = offset + selection.?;
            const action: Action = @fromBackingInt(@intCast(e.last_hit));
            if (action == .open) e.ask(.open, null) else if (action != .exit or e.confirm()) {
                e.action = action;
            }
            return false;
        }
        if (e.magnify) |i| {
            if (!down) return false;
            e.magnify = null;
            if (buttons == 1) e.sweep = .{ .index = i, .start = e.views.items[i].snap(p), .copy = false };
            return false;
        }
        if (e.sweep) |sw| {
            if (buttons == (if (sw.copy) @as(u32, 4) else 1)) return false;
            e.sweep = null;
            if (buttons != 0) return false;
            const v = e.views.items[sw.index];
            var sweep = d.canonrect(d.Rpt(sw.start, v.snap(p)));
            if (sw.copy and d.Dx(sweep) < 4 and d.Dy(sweep) < 4) sweep = v.box();
            if (!d.rectclip(&sweep, v.box())) return false;
            const first = v.real(sweep.min);
            if (first.x != v.real(d.Pt(sweep.min.x, sweep.max.y)).x) {
                e.say("sweep spans a fold", .{});
                return false;
            }
            var r = d.Rpt(first, v.real(sweep.max));
            if (!d.rectclip(&r, v.rect())) return false;
            if (sw.copy) {
                e.source = .{ .index = sw.index, .doc = v.doc, .r = r };
            } else {
                if (d.Dx(v.rect()) <= 8) {
                    r.min.x = v.rect().min.x;
                    r.max.x = v.rect().max.x;
                } else if (d.Dx(r) < 4) {
                    e.say("rectangle too small", .{});
                    return false;
                }
                if (d.Dy(v.rect()) <= 8) {
                    r.min.y = v.rect().min.y;
                    r.max.y = v.rect().max.y;
                } else if (d.Dy(r) < 4) {
                    e.say("rectangle too small", .{});
                    return false;
                }
                try e.views.append(e.a, .{ .doc = v.doc, .region = r, .mag = e.mag });
            }
            return false;
        }
        if (e.painting) |i| {
            if (buttons == 0) e.painting = null else {
                const v = e.views.items[i];
                if (v.point(p)) |q| v.doc.paint(q, e.paint_value);
            }
            return false;
        }
        if (e.action) |action| {
            if (buttons == 0 or (!down and action != .pixels)) return false;
            if (buttons != 4 or action != .pixels) e.action = null;
            if (buttons != 4) return false;
            if (action == .exit) return true;
            for (e.views.items, 0..) |v, i| {
                if (p.y < v.top or p.y >= v.end) continue;
                if (action == .pixels or action == .copy) {
                    const q = v.point(p) orelse return false;
                    if (action == .pixels) {
                        const value = v.doc.image.pixel(q);
                        e.say("[{d},{d}] = {d}=0x{x}", .{ q.x, q.y, value, value });
                    } else e.sweep = .{ .index = i, .start = v.snap(p), .copy = true };
                } else try e.choose(action, i);
                break;
            }
            return false;
        }
        if (!down) return false;
        if (e.source != null) {
            defer e.source = null;
            if (buttons == 4) if (e.destination()) |dst| {
                if (dst.view.real(dst.area.min).x != dst.view.real(d.Pt(dst.area.min.x, dst.area.max.y)).x) {
                    e.say("sweep spans a fold", .{});
                    return false;
                }
                try e.paste(dst.view, dst.view.real(dst.area.max));
            };
            return false;
        }
        if (buttons == 4) {
            e.menu = try Menu.open(s, font, &items, p, e.last_hit);
            return false;
        }
        if (buttons != 1 and buttons != 2) return false;
        var buf: [Io.Dir.max_path_bytes + 256]u8 = undefined;
        if (p.y < font.height + 1 and buttons == 1) {
            if (try hitField(font, try e.controls(&buf), p.x)) |field| e.ask(field, null);
            return false;
        }
        for (e.views.items, 0..) |v, i| {
            if (p.y < v.top or p.y >= v.end) continue;
            if (p.y >= v.labels and p.y < v.end - 1 and buttons == 1) {
                if (try hitField(font, try v.label(&buf, p.y >= v.labels + font.height), p.x)) |field| e.ask(field, i);
                break;
            }
            const q = v.point(p) orelse break;
            if (!v.root()) {
                e.painting = i;
                e.paint_value = e.buttons[buttons - 1];
                v.doc.paint(q, e.paint_value);
            } else if (buttons == 1) {
                if (v.doc.image.depth > 8) {
                    e.say("image has depth {d}; can't handle >8", .{v.doc.image.depth});
                    break;
                }
                if (v.doc.metrics) |m| {
                    const index = m.index(q.x) orelse break;
                    try e.views.append(e.a, .{ .doc = v.doc, .index = index, .mag = e.mag });
                } else if (d.Dx(v.rect()) <= 16 and d.Dy(v.rect()) <= 16) {
                    try e.views.append(e.a, .{ .doc = v.doc, .region = v.rect(), .mag = e.mag });
                } else e.magnify = i;
            }
            break;
        }
        return false;
    }
};

fn usage() u8 {
    std.debug.print("usage: tweak [-W winsize] file...\n", .{});
    return 1;
}

pub fn run(io: Io, a: Alloc, env: *const std.process.Environ.Map, _: Str, argv: []const [:0]const u8) !u8 {
    const window = @import("window.zig");
    const Size = @import("imageview.zig").Size;
    var args = argv;
    var size: ?Size = null;
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        const arg = args[0];
        args = args[1..];
        if (std.mem.eql(u8, arg, "--")) break;
        if (arg[1] != 'W') return usage();
        var val: Str = arg[2..];
        if (val.len == 0) {
            if (args.len == 0) return usage();
            val = args[0];
            args = args[1..];
        }
        size = Size.parse(val) catch return usage();
    }
    const dims = size orelse try window.initialSize(io, a, env);
    var win: window.Window = undefined;
    try win.openResizable(io, a, env, "tweak", dims.w, dims.h);
    defer win.close();
    try win.enableDevdrawKeys();
    const x11 = switch (@import("builtin").os.tag) {
        .windows => false,
        .macos => win == .x11,
        else => true,
    };
    var pointer: Pointer = .arrow;
    var screen = try mem.Image.init(a, d.Rect(0, 0, dims.w, dims.h), d.XRGB32);
    defer screen.deinit();
    var font = try Font.open(io, a, "*default*");
    defer font.deinit();
    var e = Editor{ .io = io, .a = a };
    defer e.deinit();
    for (args) |path| try e.open(path, true);
    var dirty = true;
    while (true) {
        if (dirty) {
            const next_pointer = e.pointer();
            if (next_pointer != pointer) {
                try win.setCursor(next_pointer.shape(x11));
                pointer = next_pointer;
            }
            try e.draw(screen, &font);
            try win.present(screen);
            dirty = false;
        }
        switch (try win.event()) {
            .close => if (e.confirm()) return 0 else {
                dirty = true;
            },
            .expose => try win.present(screen),
            .ignored => if (win.takeResize()) |s| {
                const next = try mem.Image.init(a, d.Rect(0, 0, s.w, s.h), d.XRGB32);
                screen.deinit();
                screen = next;
                e.menu = null;
                dirty = true;
            },
            .key => |k| {
                e.key(k) catch |err| e.say("{s}", .{@errorName(err)});
                dirty = true;
            },
            .mouse => |m| {
                dirty = m.buttons != 0 or e.previous != 0 or e.source != null;
                const was_open = e.menu != null;
                const exit = e.mouse(screen, &font, d.Pt(m.x, m.y), m.buttons) catch |err| {
                    e.say("{s}", .{@errorName(err)});
                    continue;
                };
                if (exit) return 0;
                if (!was_open) if (e.menu) |menu| {
                    const item = menu.layout.item(menu.selected.?);
                    win.warp(d.divpt(d.addpt(item.min, item.max), 2));
                };
            },
        }
    }
}

test "tweak opens and paints a character through the folded screen layout" {
    const t = std.testing;
    var font = try Font.open(t.io, t.allocator, "*default*");
    defer font.deinit();
    var screen = try mem.Image.init(t.allocator, d.Rect(0, 0, 460, 500), d.XRGB32);
    defer screen.deinit();
    var e = Editor{ .io = t.io, .a = t.allocator };
    defer e.deinit();
    try e.open("src/font/lucm/latin1.9", true);
    try e.draw(screen, &font);
    const parent = e.views.items[0];
    const x = parent.doc.rect('A').min.x;
    const pt = d.Pt(2 + @mod(x, parent.columns), parent.top + 1 + @divTrunc(x, parent.columns) * (1 + d.Dy(parent.rect())));
    _ = try e.mouse(screen, &font, pt, 1);
    _ = try e.mouse(screen, &font, pt, 0);
    try t.expectEqual(2, e.views.items.len);
    try e.draw(screen, &font);
    const view = e.views.items[1];
    try t.expectEqual('A', view.index.?);
    _ = try e.mouse(screen, &font, d.Pt(2, view.top + 1), 2);
    _ = try e.mouse(screen, &font, d.Pt(2, view.top + 1), 0);
    try t.expect(parent.doc.image.pixel(view.rect().min) != 0);
    e.ask(.width, 1);
    try e.key('7');
    try e.key('\n');
    try t.expectEqual(7, parent.doc.metrics.?.info['A'].width);
    try t.expect(!e.confirm());
    try t.expect(e.confirm());
}

test "tweak reads faces with reversed polarity and writes the displayed pixels" {
    const t = std.testing;
    for ([_]struct { Str, usize, u8, Str }{
        .{ "0x0180,\n", 16, 1, "0xfe7f, \n" },
        .{ "0xaabbccdd,\n", 16, 2, "0x5544, 0x3322, \n" },
        .{ "0x11223344,0x778899aa,\n", 32, 2, "0xeeddccbb, 0x88776655, \n" },
        .{ "0x01234567,\n", 8, 4, "0xfedc, 0xba98, \n" },
        .{ "0x01234567,\n", 4, 8, "compressed\n" },
    }) |case| {
        var bytes: Io.Writer.Allocating = .init(t.allocator);
        defer bytes.deinit();
        for (0..case[1]) |_| try bytes.writer.writeAll(case[0]);
        var in = Io.Reader.fixed(bytes.written());
        var doc = try Document.read(t.allocator, "face", &in);
        defer doc.deinit();
        try t.expectEqual(Format.face, doc.format);
        try t.expectEqual(case[2], doc.image.depth);
        var out: Io.Writer.Allocating = .init(t.allocator);
        defer out.deinit();
        try doc.write(&out.writer);
        try t.expect(std.mem.startsWith(u8, out.written(), case[3]));
        if (case[2] < 8) try t.expectEqual(case[1] * case[3].len, out.written().len);
    }
    var buffer: [128]u8 = undefined;
    var short = Io.Writer.fixed(&buffer);
    for (0..15) |_| try short.writeAll("0x00ff,\n");
    try short.writeAll("0x01,\n");
    var bad = Io.Reader.fixed(short.buffered());
    try t.expectError(error.InvalidFace, Document.read(t.allocator, "face", &bad));
}

test "tweak cursor masks stay independent through doubling and text output" {
    const t = std.testing;
    var buffer: [512]u8 = undefined;
    var data = Io.Writer.fixed(&buffer);
    try data.writeByte('{');
    for (0..16) |_| try data.writeAll("0x81,0x03,\n");
    try data.writeAll("},\n{");
    for (0..16) |_| try data.writeAll("0x00,0xff,\n");
    try data.writeAll("}\n");
    var input = Io.Reader.fixed(data.buffered());
    var small = try Document.read(t.allocator, "cursor", &input);
    defer small.deinit();
    try t.expectEqual(Format.cursor, small.format);
    try t.expectEqual(d.Rect(0, 0, 16, 32), small.image.r);
    var large = try small.scaledCursor();
    defer large.deinit();
    try t.expectEqualStrings("", large.name);
    try t.expectEqualSlices(u8, &.{ 0xc0, 3, 0, 15 }, large.image.data[0..4]);
    try t.expectEqualSlices(u8, &.{ 0, 0, 255, 255 }, large.image.data[128..132]);
    var out: Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    try large.write(&out.writer);
    try t.expect(std.mem.startsWith(u8, out.written(), "{0xc0, 0x03, 0x00, 0x0f, \n\t"));
    try t.expect(std.mem.find(u8, out.written(), "},\n{0x00, 0x00, 0xff, 0xff, ") != null);
    try t.expect(std.mem.endsWith(u8, out.written(), "}\n"));
    input = Io.Reader.fixed(out.written());
    var loaded = try Document.read(t.allocator, "large", &input);
    defer loaded.deinit();
    try t.expectEqualSlices(u8, large.image.data, loaded.image.data);
    input = Io.Reader.fixed("0x01,0x02,0x03,");
    try t.expectError(error.InvalidCursor, Document.read(t.allocator, "short", &input));
}

test "tweak copy edges snap to magnified pixels and reject crossing a fold" {
    const t = std.testing;
    var input = Io.Reader.fixed(@embedFile("face/48x48x2/u/unknown.1"));
    var doc = try Document.read(t.allocator, "face", &input);
    defer doc.deinit();
    var font = try Font.open(t.io, t.allocator, "*default*");
    defer font.deinit();
    var screen = try mem.Image.init(t.allocator, d.Rect(0, 0, 44, 400), d.XRGB32);
    defer screen.deinit();
    var e = Editor{ .io = t.io, .a = t.allocator };
    defer e.deinit();
    try e.views.append(t.allocator, .{ .doc = &doc, .region = d.Rect(3, 4, 23, 12), .mag = 4 });
    try e.draw(screen, &font);
    const v = e.views.items[0];
    try t.expectEqual(10, v.columns);
    const second = d.Pt(2, v.top + 34);
    try t.expectEqual(d.Pt(13, 4), v.real(second));
    try t.expectEqual(second, v.snap(d.addpt(second, d.Pt(3, 3))));
    e.action = .copy;
    _ = try e.mouse(screen, &font, d.Pt(5, v.top + 3), 4);
    try t.expectEqual(Pointer.box, e.pointer());
    _ = try e.mouse(screen, &font, d.Pt(20, second.y + 4), 0);
    try t.expect(e.source == null);
    try t.expectEqualStrings("sweep spans a fold", e.message[0..e.message_len]);
    e.action = .copy;
    _ = try e.mouse(screen, &font, d.Pt(8, second.y + 2), 4);
    _ = try e.mouse(screen, &font, d.Pt(27, second.y + 19), 0);
    try t.expectEqual(d.Rect(14, 4, 19, 8), e.source.?.r);
    _ = try e.mouse(screen, &font, d.Pt(24, second.y + 18), 1);
    try t.expect(e.source == null);
    try t.expect(!doc.modified);
}

test "tweak scrolls a short menu and keeps the last action after cancellation" {
    const t = std.testing;
    var font = try Font.open(t.io, t.allocator, "*default*");
    defer font.deinit();
    var screen = try mem.Image.init(t.allocator, d.Rect(0, 0, 200, 80), d.XRGB32);
    defer screen.deinit();
    var e = Editor{ .io = t.io, .a = t.allocator };
    defer e.deinit();
    _ = try e.mouse(screen, &font, d.Pt(110, 30), 4);
    const track = e.menu.?.layout.track;
    try t.expectEqual(4, e.menu.?.layout.shown);
    _ = try e.mouse(screen, &font, d.subpt(track.max, d.Pt(1, 1)), 4);
    try t.expectEqual(4, e.menu.?.layout.offset);
    const row = e.menu.?.layout.item(1);
    const at = d.divpt(d.addpt(row.min, row.max), 2);
    _ = try e.mouse(screen, &font, at, 4);
    _ = try e.mouse(screen, &font, at, 0);
    try t.expectEqual(Action.pixels, e.action.?);
    try t.expectEqual(Pointer.pixel, e.pointer());
    _ = try e.mouse(screen, &font, at, 1);
    _ = try e.mouse(screen, &font, at, 0);
    _ = try e.mouse(screen, &font, d.Pt(199, 79), 4);
    try t.expectEqual(5, e.menu.?.layout.offset + e.menu.?.selected.?);
    _ = try e.mouse(screen, &font, d.ZP, 4);
    _ = try e.mouse(screen, &font, d.ZP, 0);
    try t.expect(e.action == null);
    try t.expectEqual(5, e.last_hit);
}

test "tweak prompts validate edits and keep compatible glyphs open across reads" {
    const t = std.testing;
    var e = Editor{ .io = t.io, .a = t.allocator };
    defer e.deinit();
    const path = "src/font/lucm/latin1.9";
    try e.open(path, true);
    const doc = e.views.items[0].doc;
    for ([_]struct { Field, Str, Str }{
        .{ .mag, "+1", "illegal magnification" },
        .{ .but2, "256", "illegal value" },
        .{ .depth, "9", "illegal ldepth" },
        .{ .file, "a b", "illegal file name" },
        .{ .r, "0 0 9 9", "can't change rectangle of subfont\n" },
        .{ .@"offset(hex)", "0x2g", "illegal offset" },
        .{ .height, "-1", "illegal height" },
        .{ .ascent, "16", "illegal ascent" },
        .{ .n, "0", "illegal n" },
        .{ .char, "zz", "illegal hex character" },
        .{ .char, "41-40", "invalid range" },
    }) |case| {
        e.ask(case[0], 0);
        for (case[1]) |b| try e.key(b);
        try e.key('\n');
        try t.expectEqualStrings(case[2], e.message[0..e.message_len]);
        try t.expect(!doc.modified);
    }
    try e.edit(.{ .field = .@"offset(hex)", .index = 0 }, "0x40");
    try e.edit(.{ .field = .char, .index = 0 }, "13f-140");
    try t.expectEqual(2, e.views.items.len);
    try t.expectEqual(255, e.views.items[1].index.?);
    try t.expectEqualStrings("0x140 not in font " ++ path, e.message[0..e.message_len]);
    try e.choose(.read, 1);
    try t.expectEqual(2, e.views.items.len);
    try e.edit(.{ .field = .char, .index = 0 }, "41px");
    try t.expectEqual(65, e.views.items[2].index.?);
    try e.edit(.{ .field = .iwidth, .index = 1 }, "6px");
    try e.choose(.read, 0);
    try t.expectEqual(2, e.views.items.len);
    try t.expectEqual(65, e.views.items[1].index.?);
}

test "tweak reads native bitmaps with libdraw batch limits and incomplete subfont fallback" {
    const t = std.testing;
    var data: [60 + 65500]u8 = @splat(0);
    var diagnostic = mem.ReadDiagnostic{ .display = true, .previous = "" };
    for ([_]struct { usize, usize, usize, Str }{
        .{ 1000, 70, 65002, "readimage: read count 2 not 5000: " },
        .{ 65436, 2, 65436, "readimage: read count 0 not 65436: " },
        .{ 65437, 2, 65436, "readimage: read count 65436 not 65437: " },
        .{ 65468, 1, 65468, "loadimage: image too wide for buffer" },
        .{ 65469, 1, 0, "readimage: image too wide for buffer" },
    }) |case| {
        _ = try std.fmt.bufPrint(data[0..60], "         k8           0           0 {d:>11} {d:>11} ", .{ case[0], case[1] });
        var input = Io.Reader.fixed(data[0 .. 60 + case[2]]);
        if (Document.readWithDiagnostic(t.allocator, "test", &input, &diagnostic)) |doc| {
            var unexpected = doc;
            defer unexpected.deinit();
            return error.ExpectedReadFailure;
        } else |err| try t.expectEqualStrings(case[3], diagnostic.message(err));
    }
    var input = Io.Reader.fixed("         k8           0           0           4           1 abcd          1           1           1 x");
    var doc = try Document.read(t.allocator, "test", &input);
    defer doc.deinit();
    try t.expect(doc.metrics == null);
    try t.expectEqualStrings("abcd", doc.image.data);
}
