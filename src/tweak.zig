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

    fn range(m: Metrics, text: Str) ![2]usize {
        const rune = utf.decode(text) orelse return error.InvalidCharacter;
        var first: u32 = rune.value;
        var last = first;
        if (rune.width != text.len) {
            var it = std.mem.splitScalar(u8, text, '-');
            first = std.fmt.parseInt(u32, it.first(), 16) catch return error.InvalidCharacter;
            last = if (it.next()) |s| std.fmt.parseInt(u32, s, 16) catch return error.InvalidCharacter else first;
            if (last < first) return error.InvalidRange;
        }
        if (first < m.offset or last - m.offset >= m.n()) return error.NotInFont;
        return .{ first - m.offset, last - m.offset + 1 };
    }
};

// All magnified views refer to their original document. Character views
// use an index, so changing an earlier glyph's physical width moves them too.
const Document = struct {
    image: mem.Image,
    metrics: ?Metrics = null,
    name: []u8,
    modified: bool = false,

    fn deinit(doc: *Document) void {
        const a = doc.image.a;
        if (doc.metrics) |m| a.free(m.info);
        a.free(doc.name);
        doc.image.deinit();
    }

    fn open(io: Io, a: Alloc, name: Str) !Document {
        const file = try Io.Dir.cwd().openFile(io, name, .{});
        defer file.close(io);
        var buf: [8192]u8 = undefined;
        var reader = file.readerStreaming(io, &buf);
        return read(a, name, &reader.interface);
    }

    fn read(a: Alloc, name: Str, in: *Io.Reader) !Document {
        var image = try mem.readmemimage(a, in);
        errdefer image.deinit();
        const path = try a.dupe(u8, name);
        errdefer a.free(path);
        var doc = Document{ .image = image, .name = path };
        const header = in.take(36) catch |err| if (err == error.EndOfStream) return doc else return err;
        var fields: [3]i32 = undefined;
        for (&fields, 0..) |*v, i| v.* = std.fmt.parseInt(i32, std.mem.trim(u8, header[i * 12 ..][0..12], " "), 10) catch return doc;
        if (fields[0] < 1 or fields[0] > 65536) return error.BadSubfont;
        const info = try a.alloc(Char, @intCast(fields[0] + 1));
        errdefer a.free(info);
        try in.readSliceAll(std.mem.sliceAsBytes(info));
        var x = image.r.min.x;
        for (info) |c| {
            if (c.start() < x or c.start() > image.r.max.x) return error.BadSubfont;
            x = c.start();
        }
        doc.metrics = .{ .height = fields[1], .ascent = fields[2], .info = info };
        return doc;
    }

    fn write(doc: Document, out: *Io.Writer) !void {
        try mem.writememimage(doc.image, out);
        if (doc.metrics) |m| {
            try out.print("{d:>11} {d:>11} {d:>11} ", .{ m.n(), m.height, m.ascent });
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
    try t.expectEqual([2]usize{ 1, 2 }, try doc.metrics.?.range("A"));
    try t.expectEqual([2]usize{ 1, 4 }, try doc.metrics.?.range("41-43"));
    var out: Io.Writer.Allocating = .init(t.allocator);
    defer out.deinit();
    try doc.write(&out.writer);
    const sf = try @import("font.zig").Subfont.load(t.allocator, out.written());
    var image = sf.bits;
    defer image.deinit();
    try t.expectEqualSlices(u8, doc.image.data, image.data);
    try t.expectEqualSlices(u8, std.mem.sliceAsBytes(doc.metrics.?.info), sf.table);
}
