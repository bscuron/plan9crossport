// Native interpreter for PDF page-description streams. Font widths are in
// thousandths of an em, text matrices use points, and Raster uses tenths of pt.
const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const Alloc = std.mem.Allocator;
const pdf = @import("document.zig");
const Lexer = pdf.Lexer;
const get = pdf.get;
const eq = pdf.eq;
const num = pdf.num;
const Span = @import("../scanclip.zig").Span;
const Raster = @import("../raster.zig").Raster;
const mem = @import("../memdraw.zig");
const draw = @import("../draw.zig");
const plot = @import("../plot/canvas.zig");
const XY = plot.XY;
fn real(n: anytype) f64 {
    return @floatFromInt(n);
}
fn numbers(comptime n: usize, s: Str) ![n]f64 {
    var l = Lexer.array(s);
    var values: [n]f64 = undefined;
    for (&values) |*v| v.* = try num(l.next() orelse return error.MissingNumber);
    return values;
}
const Matrix = struct {
    a: f64 = 1,
    b: f64 = 0,
    c: f64 = 0,
    d: f64 = 1,
    e: f64 = 0,
    f: f64 = 0,
    pub fn point(m: Matrix, x: f64, y: f64) XY {
        return .{ .x = m.a * x + m.c * y + m.e, .y = m.b * x + m.d * y + m.f };
    }
    pub fn translate(m: *Matrix, x: f64, y: f64) void {
        const p = m.point(x, y);
        m.e = p.x;
        m.f = p.y;
    }
    fn concat(m: Matrix, n: Matrix) Matrix {
        const p = m.point(n.e, n.f);
        return .{ .a = m.a * n.a + m.c * n.b, .b = m.b * n.a + m.d * n.b, .c = m.a * n.c + m.c * n.d, .d = m.b * n.c + m.d * n.d, .e = p.x, .f = p.y };
    }
    fn fromArray(s: Str) !Matrix {
        if (s.len == 0) return .{};
        const v = try numbers(6, s);
        return .{ .a = v[0], .b = v[1], .c = v[2], .d = v[3], .e = v[4], .f = v[5] };
    }
    fn parse(args: []const Str) !Matrix {
        if (args.len < 6) return error.MissingMatrix;
        return .{ .a = try num(args[0]), .b = try num(args[1]), .c = try num(args[2]), .d = try num(args[3]), .e = try num(args[4]), .f = try num(args[5]) };
    }
};
const Font = @import("font.zig");
const Code = @import("cmap.zig").Code;
const Outline = struct {
    matrix: Matrix,
    a: Alloc,
    path: @import("paths.zig").Path = .{},
    fn deinit(o: *Outline) void {
        o.path.pts.deinit(o.a);
        o.path.ends.deinit(o.a);
    }
    pub fn move(o: *Outline, x: f64, y: f64) !void {
        if (o.path.pts.items.len != 0) try o.path.ends.append(o.a, o.path.pts.items.len);
        try o.line(x, y);
    }
    pub fn line(o: *Outline, x: f64, y: f64) !void {
        try o.path.pts.append(o.a, o.matrix.point(x, y));
    }
};
const State = struct {
    ctm: Matrix,
    font: *const Font,
    size: f64 = 12,
    spacing: f64 = 0,
    word_spacing: f64 = 0,
    leading: f64 = 0,
    stretch: f64 = 1,
    rise: f64 = 0,
    mode: u3 = 0,
    fill: u32 = 0,
    fill_pattern: ?Str = null,
    stroke: u32 = 0,
    stroke_pattern: ?Str = null,
    fill_space: ?@import("colorspace.zig") = .{},
    stroke_space: ?@import("colorspace.zig") = .{},
    pen: @import("stroke.zig").Style = .{},
    clip: @import("../scanclip.zig").Mask = null,
};
const Page = struct {
    doc: *const pdf.Document,
    a: Alloc,
    resources: Str,
    raster: *Raster,
    state: State,
    initial: Matrix = .{},
    stencil: bool = false,
    depth: u8 = 0,
    remaining: *usize,
    clip_budget: *usize,
    path: @import("paths.zig").Path = .{},
    stack: std.ArrayList(State) = .empty,
    fonts: std.StringHashMapUnmanaged(*Font) = .empty,
    text_clip: ?std.ArrayList(Span) = null,
    fallback: @import("text.zig").Fallback = @splat(null),
    tm: Matrix = .{},
    line: Matrix = .{},
    fn select(p: *Page, key: Str, size: f64) !void {
        const entry = try p.fonts.getOrPut(p.a, key);
        if (!entry.found_existing) {
            const f = try p.a.create(Font);
            f.* = try Font.load(p.a, p.doc, p.resources, key);
            entry.value_ptr.* = f;
        }
        p.state.font = entry.value_ptr.*;
        p.state.size = size;
    }
    fn nextLine(p: *Page, x: f64, y: f64) void {
        p.line.translate(x, y);
        p.tm = p.line;
    }
    pub fn cover(p: *Page, x: i32, y: i32, density: u32) !void {
        if (p.state.mode != 7) try p.raster.cover(x, y, density);
        if (p.state.mode < 4) return;
        const spans = &p.text_clip.?;
        if (spans.items.len != 0) {
            const last = &spans.items[spans.items.len - 1];
            if (last.y == y and last.right == x) {
                last.right += 1;
                return;
            }
        }
        try p.saveSpan(.{ .y = y, .left = x, .right = x + 1 });
    }
    pub fn saveSpan(p: *Page, span: Span) !void {
        if (p.clip_budget.* == 0) return error.ClipTooComplex;
        p.clip_budget.* -= 1;
        try p.text_clip.?.append(p.a, span);
    }
    fn spanOrder(_: void, a: Span, b: Span) bool {
        return a.y < b.y or (a.y == b.y and a.left < b.left);
    }
    fn endText(p: *Page) void {
        const runs = (p.text_clip orelse return).items;
        p.text_clip = null;
        // Each glyph is already intersected with the parent clip. ET makes
        // the union of the glyph shapes the new clipping path, even if empty.
        p.state.clip = p.mergeSpans(runs);
    }
    pub fn mergeSpans(_: *Page, runs: []Span) []const Span {
        std.mem.sort(Span, runs, {}, spanOrder);
        var n: usize = 0;
        for (runs) |span| {
            if (n > 0 and runs[n - 1].y == span.y and span.left <= runs[n - 1].right) {
                runs[n - 1].right = @max(runs[n - 1].right, span.right);
            } else {
                runs[n] = span;
                n += 1;
            }
        }
        return runs[0..n];
    }
    fn showCode(p: *Page, c: u16, raw: Code) !void {
        const s = p.state;
        var m = s.ctm.concat(p.tm);
        // Vertical origins are measured from the horizontal glyph origin.
        const vertical = if (s.font.vertical) s.font.verticalMetric(c) else null;
        if (vertical) |v| m.translate(-v.x * s.size * s.stretch, -v.y * s.size);
        const pt = m.point(0, s.rise);
        const size = @abs(s.size) * @sqrt(m.c * m.c + m.d * m.d);
        if (s.font.type3) |font| {
            const v = font.matrix;
            const source = font.glyphs[c];
            if (source.len != 0 and s.mode != 3) {
                if (p.depth >= 16 or p.remaining.* == 0) return error.InvalidCharProcs;
                p.remaining.* -= 1;
                const glyph = m.concat(.{ .a = s.size * s.stretch, .d = s.size, .f = s.rise });
                const matrix = glyph.concat(.{ .a = v[0], .b = v[1], .c = v[2], .d = v[3], .e = v[4], .f = v[5] });
                var arena = std.heap.ArenaAllocator.init(p.raster.image.a);
                defer arena.deinit();
                var child = Page{ .doc = p.doc, .a = arena.allocator(), .resources = if (font.resources.len != 0) font.resources else p.resources, .raster = p.raster, .state = s, .initial = matrix, .depth = p.depth + 1, .remaining = p.remaining, .clip_budget = p.clip_budget };
                child.state.ctm = matrix;
                child.state.mode = 0;
                try child.stream(source);
            }
            const width = s.font.widths[c] * s.size;
            p.tm.translate(s.stretch * (v[0] * width + s.spacing + (if (c == 32) s.word_spacing else 0)), v[1] * width);
            return;
        }
        if (s.mode >= 4 and p.text_clip == null) p.text_clip = .empty;
        if (s.mode != 3 and @abs(pt.x) < 1e7 and @abs(pt.y) < 1e7 and size > 0 and size < 10000) {
            const code = s.font.fallback(raw);
            p.raster.ink = if (s.mode == 1 or s.mode == 5) s.stroke else s.fill;
            const glyph = m.concat(.{ .a = s.size * s.stretch, .d = s.size, .f = s.rise });
            const text = @import("text.zig");
            const gid = s.font.glyphId(c);
            if (gid) |id| {
                var sink = Outline{ .matrix = glyph, .a = p.raster.image.a };
                defer sink.deinit();
                try s.font.embedded.?.trace(sink.a, id, size * real(p.raster.dpi) / 72, &sink);
                try sink.path.glyph(p, sink.a);
            } else try text.bitmap(p, code, glyph);
        }
        if (vertical) |v| return p.tm.translate(0, v.advance * s.size + s.spacing + (if (raw.value == 32 and raw.len == 1) s.word_spacing else 0));
        const step = s.size * s.font.advance(c) + s.spacing + (if (raw.value == ' ' and raw.len == 1) s.word_spacing else 0);
        p.tm.translate(s.stretch * step, 0);
    }
    fn show(p: *Page, token: Str) !void {
        var bytes = try pdf.ByteString.init(token);
        while (try bytes.next()) |c| {
            var raw = Code{ .value = c };
            const font = p.state.font;
            const cid = if (font.cmap) |map| try map.read(&bytes, &raw) else blk: {
                if (font.composite) raw.append(try bytes.next() orelse return error.TruncatedCID);
                break :blk @as(u16, @intCast(raw.value));
            };
            try p.showCode(cid, raw);
        }
    }
    fn op(p: *Page, key: Str, args: []const Str) !void {
        const s = &p.state;
        if (eq(key, "d1")) {
            // An uncolored Type 3 glyph is a stencil in the caller's
            // nonstroking color, even when it draws with strokes.
            if (args.len != 6) return error.InvalidCharProcs;
            p.stencil = true;
            s.stroke = s.fill;
            s.stroke_pattern = s.fill_pattern;
        } else if (eq(key, "q")) {
            if (p.stack.items.len > 1024) return error.GraphicsStackOverflow;
            try p.stack.append(p.a, s.*);
        } else if (eq(key, "Q")) {
            s.* = p.stack.pop() orelse return error.InvalidGraphicsStack;
        } else if (eq(key, "cm")) {
            s.ctm = s.ctm.concat(try Matrix.parse(args));
        } else if (eq(key, "sh")) {
            if (args.len != 1) return error.InvalidShading;
            try @import("shading.zig").paint(p, args[0]);
        } else if (eq(key, "Do")) {
            if (args.len == 0 or p.depth >= 16 or p.remaining.* == 0) return error.InvalidXObject;
            p.remaining.* -= 1;
            const table = p.doc.resolve(get(p.resources, "/XObject"));
            const name = get(table, args[0]);
            const obj = p.doc.objects.get(pdf.ref(name) orelse return error.InvalidXObject) orelse return error.InvalidXObject;
            const kind = get(obj.value, "/Subtype");
            if (eq(kind, "/Image")) return @import("image.zig").paint(p, obj);
            if (!eq(kind, "/Form")) return error.UnsupportedXObject;
            const resources = p.doc.resolve(get(obj.value, "/Resources"));
            var child = Page{ .doc = p.doc, .a = p.a, .raster = p.raster, .resources = if (resources.len != 0) resources else p.resources, .state = s.*, .depth = p.depth + 1, .remaining = p.remaining, .clip_budget = p.clip_budget };
            child.stencil = p.stencil;
            child.state.ctm = s.ctm.concat(try Matrix.fromArray(p.doc.resolve(get(obj.value, "/Matrix"))));
            child.initial = child.state.ctm;
            const box = p.doc.resolve(get(obj.value, "/BBox"));
            if (box.len != 0) try child.clipBox(try numbers(4, box));
            return child.stream(name);
        } else if (eq(key, "BT")) {
            p.tm = .{};
            p.line = .{};
            p.text_clip = null;
        } else if (eq(key, "ET")) {
            p.endText();
        } else if (eq(key, "Tm")) {
            p.tm = try Matrix.parse(args);
            p.line = p.tm;
        } else if (eq(key, "T*")) {
            p.nextLine(0, -s.leading);
        } else if (eq(key, "Td") or eq(key, "TD")) {
            if (args.len < 2) return error.MissingPosition;
            const dy = try num(args[1]);
            if (eq(key, "TD")) s.leading = -dy;
            p.nextLine(try num(args[0]), dy);
        } else if (eq(key, "Tf")) {
            if (args.len < 2) return error.MissingFont;
            try p.select(args[0], try num(args[1]));
        } else if (eq(key, "Tj") or eq(key, "'") or eq(key, "\"")) {
            if (args.len == 0) return error.MissingString;
            if (eq(key, "\"") and args.len >= 3) {
                s.word_spacing = try num(args[0]);
                s.spacing = try num(args[1]);
            }
            if (!eq(key, "Tj")) p.nextLine(0, -s.leading);
            try p.show(args[args.len - 1]);
        } else if (eq(key, "TJ")) {
            if (args.len == 0) return error.MissingString;
            var l = Lexer.array(args[0]);
            while (l.next()) |v| {
                if (v[0] == '(' or v[0] == '<') try p.show(v) else {
                    const shift = -(try num(v)) * s.size / 1000;
                    if (s.font.vertical) p.tm.translate(0, shift) else p.tm.translate(shift * s.stretch, 0);
                }
            }
        } else if (key.len == 2 and key[0] == 'T' and args.len != 0) {
            switch (key[1]) {
                'c' => s.spacing = try num(args[0]),
                'w' => s.word_spacing = try num(args[0]),
                'L' => s.leading = try num(args[0]),
                'z' => s.stretch = (try num(args[0])) / 100,
                's' => s.rise = try num(args[0]),
                'r' => {
                    const mode = try num(args[0]);
                    if (mode < 0 or mode > 7 or @trunc(mode) != mode) return error.InvalidTextMode;
                    s.mode = @intFromFloat(mode);
                },
                else => {},
            }
        } else try p.path.op(p, key, args);
    }
    pub fn clipBox(p: *Page, v: [4]f64) anyerror!void {
        const m = p.state.ctm;
        try p.path.pts.appendSlice(p.a, &.{ m.point(v[0], v[1]), m.point(v[2], v[1]), m.point(v[2], v[3]), m.point(v[0], v[3]) });
        try p.path.op(p, "W", &.{});
        try p.path.op(p, "n", &.{});
    }
    pub fn pattern(p: *Page, reference: Str, mask: []const Span, ink: u32) anyerror!void {
        if (mask.len == 0) return;
        if (p.depth >= 16 or p.remaining.* == 0) return error.InvalidPattern;
        p.remaining.* -= 1;
        const dict = p.doc.resolve(reference);
        const kind = p.doc.resolve(get(dict, "/PatternType"));
        // Pattern space is relative to the initial page or Form matrix,
        // even if cm changed the path's coordinate system.
        const matrix = p.initial.concat(try Matrix.fromArray(p.doc.resolve(get(dict, "/Matrix"))));
        var child = Page{ .a = p.a, .doc = p.doc, .raster = p.raster, .remaining = p.remaining, .clip_budget = p.clip_budget, .resources = p.resources, .initial = matrix, .state = p.state, .depth = p.depth + 1 };
        child.state.ctm = matrix;
        child.state.clip = mask;
        child.state.fill_pattern = null;
        child.state.stroke_pattern = null;
        child.state.fill = ink;
        if (eq(kind, "2")) return @import("shading.zig").paintReference(&child, get(dict, "/Shading"));
        if (eq(kind, "1")) return @import("tiles.zig").paint(&child, reference, mask);
        return error.UnsupportedPattern;
    }
    fn stream(p: *Page, source: Str) anyerror!void {
        const id = pdf.ref(source) orelse return error.MissingContents;
        const obj = p.doc.objects.get(id) orelse return error.MissingStream;
        return p.execute(try obj.contents(p.a));
    }
    pub fn execute(p: *Page, data: Str) anyerror!void {
        var l = Lexer{ .data = data };
        var args: [128]Str = undefined;
        var n: usize = 0;
        while (l.value()) |token| {
            const c = token[0];
            if (std.ascii.isDigit(c) or std.mem.findScalar(u8, "/([<.+-", c) != null) {
                if (n == args.len) return error.TooManyOperands;
                args[n] = token;
                n += 1;
            } else {
                if (eq(token, "BI")) try @import("image.zig").inlineImage(p, &l) else try p.op(token, args[0..n]);
                n = 0;
            }
        }
    }
};
fn drawPage(gpa: Alloc, doc: *const pdf.Document, page: pdf.Page, dpi: i32, exact: bool, out: *Io.Writer) !void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const raw_box = if (exact and page.crop.len != 0) page.crop else page.box;
    const box = if (raw_box.len == 0) [_]f64{ 0, 0, 612, 792 } else try numbers(4, raw_box);
    const factor = real(dpi) / 72;
    const width = @ceil((box[2] - box[0]) * factor);
    const height = @ceil((box[3] - box[1]) * factor);
    if (width < 1 or height < 1 or width > 32000 or height > 32000 or width * height > 128 * 1024 * 1024) return error.InvalidPageSize;
    var raster = try Raster.init(gpa, @intFromFloat(width), @intFromFloat(height), dpi);
    defer raster.deinit();
    const font = Font{};
    var remaining: usize = 16384;
    var clip_budget: usize = 4 * 1024 * 1024;
    var p = Page{ .remaining = &remaining, .clip_budget = &clip_budget, .doc = doc, .a = a, .resources = page.resources, .raster = &raster, .state = .{ .ctm = .{ .d = -1, .e = -box[0], .f = box[3] }, .font = &font } };
    p.initial = p.state.ctm;
    const contents = get(page.dict, "/Contents");
    const resolved = doc.resolve(contents);
    if (pdf.starts(resolved, "[")) {
        var l = Lexer.array(resolved);
        while (l.value()) |part| try p.stream(part);
    } else if (contents.len != 0) try p.stream(contents);
    const rotation = @mod(page.rotate, 360);
    if (rotation == 0) return mem.writememimage(raster.image, out);
    const w = raster.image.r.max.x;
    const h = raster.image.r.max.y;
    const bounds = if (rotation == 180) raster.image.r else draw.Rect(0, 0, h, w);
    var image = try mem.Image.init(gpa, bounds, draw.GREY8);
    defer image.deinit();
    for (0..@intCast(h)) |y| for (0..@intCast(w)) |x| {
        const i: i32 = @intCast(x);
        const j: i32 = @intCast(y);
        const pt = switch (rotation) {
            90 => draw.Pt(h - 1 - j, i),
            180 => draw.Pt(w - 1 - i, h - 1 - j),
            270 => draw.Pt(j, w - 1 - i),
            else => return error.InvalidRotation,
        };
        image.put(pt, raster.image.pixel(draw.Pt(i, j)));
    };
    try mem.writememimage(image, out);
}
pub fn render(a: Alloc, input: Str, dpi: i32, exact: bool, reverse: bool, out: *Io.Writer) !void {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const doc = try pdf.Document.parse(arena.allocator(), input);
    const pages = doc.pages.items;
    for (0..pages.len) |i| try drawPage(a, &doc, pages[if (reverse) pages.len - 1 - i else i], dpi, exact, out);
}

test "PDF inherited coordinates, font scaling and text strings" {
    const t = std.testing;
    const input = "%PDF-1.4\n1 0 obj<</Type/Catalog/Pages 2 0 R>>endobj\n2 0 obj<</Type/Pages/Kids[3 0 R]/MediaBox[0 0 120 64]>>endobj\n3 0 obj<</Type/Page/Contents 4 0 R>>endobj\n4 0 obj<<>>stream\nBT /F 12 Tf 10 20 Td [(A) -250 <4243>] TJ ET\nendstream\nendobj\n";
    var out = Io.Writer.Allocating.init(t.allocator);
    defer out.deinit();
    try render(t.allocator, input, 72, false, false, &out.writer);
    var r = Io.Reader.fixed(out.written());
    var im = try mem.readmemimage(t.allocator, &r);
    defer im.deinit();
    try t.expectEqual(draw.Rect(0, 0, 120, 64), im.r);
    try t.expectEqual(@as(u8, 255), std.mem.min(u8, im.data[0 .. 120 * 30]));
    try t.expect(std.mem.min(u8, im.data[30 * 120 .. 45 * 120]) < 128);
}
test "PDF transforms, fills, strokes and quarter turns" {
    const t = std.testing;
    const input = "%PDF-1.4\n1 0 obj<</Type/Catalog/Pages 2 0 R>>endobj\n2 0 obj<</Type/Pages/Kids[3 0 R]/MediaBox[0 0 120 64]>>endobj\n3 0 obj<</Type/Page/Rotate 90/Contents 4 0 R>>endobj\n4 0 obj<<>>stream\nq 1 0 0 1 10 5 cm 0.5 g 0 0 20 15 re f Q 0 0 m 119 63 l S\nendstream\nendobj\n";
    var out = Io.Writer.Allocating.init(t.allocator);
    defer out.deinit();
    try render(t.allocator, input, 72, false, false, &out.writer);
    var r = Io.Reader.fixed(out.written());
    var im = try mem.readmemimage(t.allocator, &r);
    defer im.deinit();
    try t.expectEqual(draw.Rect(0, 0, 64, 120), im.r);
    try t.expectEqual(@as(u32, 128), im.pixel(draw.Pt(17, 14)));
    try t.expectEqual(@as(u32, 0), im.pixel(draw.Pt(62, 119)));
}
test "form resources and image samples use the current matrix" {
    const t = std.testing;
    const input = "%PDF-1.4\n1 0 obj<</Type/Catalog/Pages 2 0 R>>endobj\n2 0 obj<</Type/Pages/Kids[3 0 R]/MediaBox[0 0 20 20]>>endobj\n3 0 obj<</Type/Page/Resources<</XObject<</Form 5 0 R>>>>/Contents 4 0 R>>endobj\n4 0 obj<<>>stream\n/Form Do\nendstream\nendobj\n5 0 obj<</Subtype/Form/Matrix[10 0 0 10 5 5]/Resources<</XObject<</Im0 6 0 R>>>>>>stream\n/Im0 Do\nendstream\nendobj\n6 0 obj<</Subtype/Image/Width 2/Height 2/BitsPerComponent 1/ColorSpace/DeviceGray/Length 2>>stream\n\x80\x40\nendstream\nendobj\n";
    var out = Io.Writer.Allocating.init(t.allocator);
    defer out.deinit();
    try render(t.allocator, input, 72, false, false, &out.writer);
    var r = Io.Reader.fixed(out.written());
    var im = try mem.readmemimage(t.allocator, &r);
    defer im.deinit();
    try t.expectEqual(@as(u32, 255), im.pixel(draw.Pt(7, 7)));
    try t.expectEqual(@as(u32, 0), im.pixel(draw.Pt(7, 12)));
    try t.expectEqual(@as(u32, 0), im.pixel(draw.Pt(12, 7)));
    try t.expectEqual(@as(u32, 255), im.pixel(draw.Pt(12, 12)));
}

test "even-odd clip intersects nonzero paths and q Q restores the previous region" {
    const t = std.testing;
    const input = "%PDF-1.4\n1 0 obj<</Type/Catalog/Pages 2 0 R>>endobj\n2 0 obj<</Type/Pages/Kids[3 0 R]/MediaBox[0 0 40 40]>>endobj\n3 0 obj<</Type/Page/Contents 4 0 R>>endobj\n4 0 obj<<>>stream\n" ++
        "q 0 0 30 40 re W n 5 5 30 30 re 10 10 10 10 re W* n 0 0 40 40 re f 0 0 m 40 40 l S Q .5 g 35 0 5 40 re 36 5 3 10 re f\nendstream\nendobj\n";
    var out = Io.Writer.Allocating.init(t.allocator);
    defer out.deinit();
    try render(t.allocator, input, 72, false, false, &out.writer);
    var r = Io.Reader.fixed(out.written());
    var im = try mem.readmemimage(t.allocator, &r);
    defer im.deinit();
    try t.expectEqual(0, im.pixel(draw.Pt(7, 10)));
    try t.expectEqual(255, im.pixel(draw.Pt(15, 25)));
    try t.expectEqual(255, im.pixel(draw.Pt(32, 8)));
    try t.expectEqual(128, im.pixel(draw.Pt(37, 30)));
}

test "font ink and form image bounds observe the active clip" {
    const t = std.testing;
    const input = "%PDF-1.4\n1 0 obj<</Type/Catalog/Pages 2 0 R>>endobj\n2 0 obj<</Type/Pages/Kids[3 0 R]/MediaBox[0 0 60 40]>>endobj\n3 0 obj<</Type/Page/Resources<</XObject<</Form 5 0 R>>>>/Contents 4 0 R>>endobj\n4 0 obj<<>>stream\n" ++
        "/Form Do q 30 0 20 40 re W n 0.5 g BT /F 18 Tf 12 10 Td (AAAA) Tj ET Q\nendstream\nendobj\n" ++
        "5 0 obj<</Subtype/Form/BBox[0 0 0.5 1]/Matrix[20 0 0 40 0 0]/Resources<</XObject<</Im 6 0 R>>>>>>stream\n/Im Do\nendstream\nendobj\n" ++
        "6 0 obj<</Subtype/Image/Width 1/Height 1/BitsPerComponent 8/ColorSpace/DeviceGray/Length 1>>stream\n\x00\nendstream\nendobj\n";
    var out = Io.Writer.Allocating.init(t.allocator);
    defer out.deinit();
    try render(t.allocator, input, 72, false, false, &out.writer);
    var reader = Io.Reader.fixed(out.written());
    var im = try mem.readmemimage(t.allocator, &reader);
    defer im.deinit();
    var ink: usize = 0;
    for (im.data, 0..) |v, i| switch (i % 60) {
        0...9 => try t.expectEqual(0, v),
        30...49 => {
            try t.expect(v >= 128);
            if (v != 255) ink += 1;
        },
        else => try t.expectEqual(255, v),
    };
    try t.expect(ink > 0);
}

test "inline PNG-style Flate, hex RGB, raw EI bytes and following operators" {
    const t = std.testing;
    const input = "%PDF-1.4\n1 0 obj<</Type/Catalog/Pages 2 0 R>>endobj\n2 0 obj<</Type/Pages/Kids[3 0 R]/MediaBox[0 0 40 10]>>endobj\n3 0 obj<</Type/Page/Contents 4 0 R>>endobj\n4 0 obj<<>>stream\n" ++
        "q 10 0 0 10 0 0 cm BI /W 4 /H 1 /BPC 8 /CS /G ID  EI  EI Q\n" ++
        "q 10 0 0 10 10 0 cm BI /W 1 /H 1 /BPC 8 /CS /RGB /F /AHx ID ff0000> EI Q\n" ++
        "q 10 0 0 10 20 0 cm BI /W 1 /H 1 /BPC 8 /CS /G /F /Fl ID \x78\x9c\x63\x00\x00\x00\x01\x00\x01 EI Q\n" ++
        "0.5 g 30 0 10 10 re f\nendstream\nendobj\n";
    var out = Io.Writer.Allocating.init(t.allocator);
    defer out.deinit();
    try render(t.allocator, input, 72, false, false, &out.writer);
    var reader = Io.Reader.fixed(out.written());
    var im = try mem.readmemimage(t.allocator, &reader);
    defer im.deinit();
    try t.expectEqual(69, im.pixel(draw.Pt(3, 5)));
    try t.expectEqual(76, im.pixel(draw.Pt(13, 5)));
    try t.expectEqual(0, im.pixel(draw.Pt(23, 5)));
    try t.expectEqual(128, im.pixel(draw.Pt(33, 5)));
}

test "PDF text clips combine glyphs at ET, intersect the parent clip and restore on Q" {
    const t = std.testing;
    const input = "%PDF-1.4\n1 0 obj<</Type/Catalog/Pages 2 0 R>>endobj\n2 0 obj<</Type/Pages/Kids[3 0 R]/MediaBox[0 0 100 40]>>endobj\n3 0 obj<</Type/Page/Contents 4 0 R>>endobj\n4 0 obj<<>>stream\n" ++
        "q 0 0 60 40 re W n BT /F 24 Tf 7 Tr 5 10 Td (A) Tj 0 0 Td (A) Tj 30 0 Td (B) Tj 35 0 Td (C) Tj ET " ++
        "0.5 g 0 0 100 40 re f Q q BT /F 15 Tf 7 Tr ( ) Tj ET 0 0 100 40 re f Q 90 0 10 40 re f\nendstream\nendobj\n";
    var out = Io.Writer.Allocating.init(t.allocator);
    defer out.deinit();
    try render(t.allocator, input, 72, false, false, &out.writer);
    var reader = Io.Reader.fixed(out.written());
    var im = try mem.readmemimage(t.allocator, &reader);
    defer im.deinit();
    var ink: [2]usize = .{ 0, 0 };
    for (im.data, 0..) |value, i| {
        const x = i % 100;
        if (x >= 90) {
            try t.expectEqual(0, value);
        } else if (value != 255) {
            try t.expect(x < 60);
            try t.expectEqual(128, value);
            ink[x / 30] += 1;
        }
    }
    for (ink) |count| try t.expect(count > 5 and count < 300);
}

test "axial PDF gradient observes its matrix, clip, bounds and extension" {
    const t = std.testing;
    const input = "%PDF-1.4\n1 0 obj<</Type/Catalog/Pages 2 0 R>>endobj\n2 0 obj<</Type/Pages/Kids[3 0 R]/MediaBox[0 0 16 8]>>endobj\n" ++
        "3 0 obj<</Type/Page/Resources<</Shading<</Ramp 5 0 R>>>>/Contents 4 0 R>>endobj\n4 0 obj<<>>stream\n" ++
        "1 0 15 6 re W n 2 0 0 1 .5 0 cm /Ramp sh\nendstream\nendobj\n" ++
        "5 0 obj<</ShadingType 2/ColorSpace/DeviceGray/Coords[2 0 6 0]/Extend[true false]/BBox[0 2 8 8]/Function 6 0 R>>endobj\n" ++
        "6 0 obj<</FunctionType 2/Domain[0 1]/C0[0]/C1[.8]/N 2>>endobj\n";
    var out = Io.Writer.Allocating.init(t.allocator);
    defer out.deinit();
    try render(t.allocator, input, 72, false, false, &out.writer);
    var r = Io.Reader.fixed(out.written());
    var im = try mem.readmemimage(t.allocator, &r);
    defer im.deinit();
    for ([_][3]i32{
        .{ 0, 3, 255 },  .{ 1, 3, 0 },   .{ 4, 3, 0 },   .{ 8, 3, 51 }, .{ 12, 3, 204 },
        .{ 13, 3, 255 }, .{ 8, 1, 255 }, .{ 8, 6, 255 },
    }) |pt| try t.expectEqual(@as(u32, @intCast(pt[2])), im.pixel(draw.Pt(pt[0], pt[1])));
}

test "radial PDF shading uses stitched functions and inverted encodings" {
    const t = std.testing;
    const input = "%PDF-1.4\n1 0 obj<</Type/Catalog/Pages 2 0 R>>endobj\n2 0 obj<</Type/Pages/Kids[3 0 R]/MediaBox[0 0 13 9]>>endobj\n" ++
        "3 0 obj<</Type/Page/Resources<</Shading<</Ring 5 0 R>>>>/Contents 4 0 R>>endobj\n4 0 obj<<>>stream\n/Ring sh\nendstream\nendobj\n" ++
        "5 0 obj<</ShadingType 3/ColorSpace/DeviceGray/Coords[6.5 4.5 0 6.5 4.5 4]/Function 6 0 R>>endobj\n" ++
        "6 0 obj<</FunctionType 3/Domain[0 1]/Functions[7 0 R 7 0 R]/Bounds[.5]/Encode[0 1 1 0]>>endobj\n" ++
        "7 0 obj<</FunctionType 2/Domain[0 1]/N 1>>endobj\n";
    var out = Io.Writer.Allocating.init(t.allocator);
    defer out.deinit();
    try render(t.allocator, input, 72, false, false, &out.writer);
    var r = Io.Reader.fixed(out.written());
    var im = try mem.readmemimage(t.allocator, &r);
    defer im.deinit();
    for ([_]u32{ 0, 128, 255, 128, 0, 255, 255 }, 0..) |expected, i| {
        const d: i32 = @intCast(i);
        try t.expectEqual(expected, im.pixel(draw.Pt(6 + d, 4)));
        try t.expectEqual(expected, im.pixel(draw.Pt(6 - d, 4)));
    }
}

test "axial PDF shading with separate RGB components and named color space" {
    const t = std.testing;
    const input = "%PDF-1.4\n1 0 obj<</Type/Catalog/Pages 2 0 R>>endobj\n2 0 obj<</Type/Pages/Kids[3 0 R]/MediaBox[0 0 3 1]>>endobj\n" ++
        "3 0 obj<</Type/Page/Resources<</ColorSpace<</S/DeviceRGB>>/Shading<</A 5 0 R>>>>/Contents 4 0 R>>endobj\n4 0 obj<<>>stream\n/A sh\nendstream\nendobj\n" ++
        "5 0 obj<</ShadingType 2/ColorSpace/S/Coords[.5 0 2.5 0]/Function[6 0 R 7 0 R 7 0 R]>>endobj\n" ++
        "6 0 obj<</FunctionType 2/Domain[0 1]/C0[1]/C1[0]/N 1>>endobj\n" ++
        "7 0 obj<</FunctionType 2/Domain[0 1]/N 1>>endobj\n";
    var out = Io.Writer.Allocating.init(t.allocator);
    defer out.deinit();
    try render(t.allocator, input, 72, false, false, &out.writer);
    var r = Io.Reader.fixed(out.written());
    var im = try mem.readmemimage(t.allocator, &r);
    defer im.deinit();
    for ([_]u32{ 76, 128, 179 }, 0..) |value, x| try t.expectEqual(value, im.pixel(draw.Pt(@intCast(x), 0)));
}

fn expectImageRow(contents: Str, objects: Str, expected: []const u8) !void {
    const t = std.testing;
    const input = try std.fmt.allocPrint(t.allocator, "%PDF-1.4\n1 0 obj<</Type/Catalog/Pages 2 0 R>>endobj\n2 0 obj<</Type/Pages/Kids[3 0 R]/MediaBox[0 0 {d} 1]>>endobj\n" ++
        "3 0 obj<</Type/Page/Resources<</XObject<</Im 5 0 R>>/ColorSpace<</Pal 6 0 R>>>>/Contents 4 0 R>>endobj\n4 0 obj<<>>stream\n{d} 0 0 1 0 0 cm {s}\nendstream\nendobj\n{s}", .{ expected.len, expected.len, contents, objects });
    defer t.allocator.free(input);
    var out = Io.Writer.Allocating.init(t.allocator);
    defer out.deinit();
    try render(t.allocator, input, 72, false, false, &out.writer);
    var r = Io.Reader.fixed(out.written());
    var im = try mem.readmemimage(t.allocator, &r);
    defer im.deinit();
    for (expected, 0..) |value, x| try t.expectEqual(@as(u32, value), im.pixel(draw.Pt(@intCast(x), 0)));
}

test "PDF inline palettes decode literal and hex strings with reversed indexes" {
    try expectImageRow("BI /W 4 /H 1 /BPC 2 /CS [/I /RGB 3 <000000 ff0000 00ff00 0000ff>] /D [3 0] ID \x1b EI", "", &.{ 29, 150, 76, 0 });
    try expectImageRow("BI /W 4 /H 1 /BPC 2 /CS [/I /G 3 (\\000\\n\\)\\377)] ID \x1b EI", "", &.{ 0, 10, 41, 255 });
}

test "PDF indexed palette streams apply color keys before decoding" {
    try expectImageRow("/Im Do", "5 0 obj<</Subtype/Image/Width 4/Height 1/BitsPerComponent 2/ColorSpace/Pal/Mask[0 1]/Decode[3 0]/Length 1>>stream\n\x1b\nendstream\nendobj\n" ++
        "6 0 obj[/Indexed/DeviceGray 3 7 0 R]endobj\n" ++
        "7 0 obj<</Filter/ASCIIHexDecode/Length 9>>stream\n104080E0>\nendstream\nendobj\n", &.{ 255, 255, 64, 16 });
}

test "PDF high depth samples and per-channel decode arrays" {
    try expectImageRow("BI /W 3 /H 1 /BPC 16 /CS /G ID \x00\x00\x80\x00\xff\xff EI", "", &.{ 0, 128, 255 });
    try expectImageRow("BI /W 2 /H 1 /BPC 8 /CS /RGB /D [1 0 0 1 0 1] ID \x00\x00\x00\xff\xff\x00 EI", "", &.{ 76, 150 });
}

test "PDF soft mask overrides color keys and composites over painted content" {
    try expectImageRow(".8 g 0 0 1 1 re f /Im Do", "5 0 obj<</Subtype/Image/Width 1/Height 1/BitsPerComponent 8/ColorSpace/DeviceGray/Mask[0 0]/SMask 6 0 R/Length 1>>stream\n\x00\nendstream\nendobj\n" ++
        "6 0 obj<</Subtype/Image/Width 3/Height 1/BitsPerComponent 8/ColorSpace/DeviceGray/Length 3>>stream\n\x00\x80\xff\nendstream\nendobj\n", &.{ 204, 204, 102, 102, 0, 0 });
}

test "PDF explicit stencil mask with inverted decode and different dimensions" {
    try expectImageRow("/Im Do", "5 0 obj<</Subtype/Image/Width 4/Height 1/BitsPerComponent 8/ColorSpace/DeviceGray/Mask 6 0 R/Length 4>>stream\n\x40\x80\xc0\x00\nendstream\nendobj\n" ++
        "6 0 obj<</Subtype/Image/Width 2/Height 1/ImageMask true/Decode[1 0]/Length 1>>stream\n\x80\nendstream\nendobj\n", &.{ 64, 128, 255, 255 });
}

test "PDF matte correction removes the original background before blending" {
    try expectImageRow("0 g 0 0 1 1 re f /Im Do", "5 0 obj<</Subtype/Image/Width 1/Height 1/BitsPerComponent 8/ColorSpace/DeviceGray/SMask 6 0 R/Length 1>>stream\n\x9f\nendstream\nendobj\n" ++
        "6 0 obj<</Subtype/Image/Width 1/Height 1/BitsPerComponent 8/ColorSpace/DeviceGray/Matte[1]/Length 1>>stream\n\x80\nendstream\nendobj\n", &.{32});
}

// Expected points are in PDF coordinates, with the origin at bottom left.
fn expectPathPixels(body: Str, points: []const [3]i32) !void {
    const t = std.testing;
    const input = try std.fmt.allocPrint(t.allocator, "%PDF-1.4\n1 0 obj<</Type/Catalog/Pages 2 0 R>>endobj\n2 0 obj<</Type/Pages/Kids[3 0 R]/MediaBox[0 0 48 32]>>endobj\n3 0 obj<</Type/Page/Contents 4 0 R>>endobj\n4 0 obj<<>>stream\n{s}\nendstream\nendobj\n", .{body});
    defer t.allocator.free(input);
    var out = Io.Writer.Allocating.init(t.allocator);
    defer out.deinit();
    try render(t.allocator, input, 72, false, false, &out.writer);
    var r = Io.Reader.fixed(out.written());
    var im = try mem.readmemimage(t.allocator, &r);
    defer im.deinit();
    for (points) |pt| try t.expectEqual(@as(u32, @intCast(pt[2])), im.pixel(draw.Pt(pt[0], 31 - pt[1])));
}

test "PDF pen width, caps, scaling, graphics state and clipping" {
    try expectPathPixels("8 w 5 6 m 15 6 l S q 1 J 5 16 m 15 16 l S Q q 2 J 5 26 m 15 26 l S Q 23 0 20 32 re W n 2 0 0 1 0 0 cm 4 w .5 G 12 6 m 12 20 l S 16 10 m 23 10 l S", &.{
        .{ 4, 6, 255 },   .{ 5, 2, 0 },     .{ 14, 9, 0 },    .{ 15, 6, 255 },  .{ 5, 10, 255 },
        .{ 1, 15, 0 },    .{ 1, 12, 255 },  .{ 18, 16, 0 },   .{ 18, 19, 255 }, .{ 1, 22, 0 },
        .{ 18, 29, 0 },   .{ 19, 26, 255 }, .{ 22, 6, 255 },  .{ 23, 6, 128 },  .{ 27, 19, 128 },
        .{ 28, 19, 255 }, .{ 24, 20, 255 }, .{ 31, 10, 255 }, .{ 32, 8, 128 },  .{ 32, 7, 255 },
        .{ 42, 11, 128 }, .{ 43, 11, 255 },
    });
}

test "PDF joins observe miter limits, bevel and round geometry" {
    try expectPathPixels("8 w 1 8 m 7 8 l 7 20 l S q 1 M 13 8 m 19 8 l 19 20 l S Q 1 j 25 8 m 31 8 l 31 20 l S 2 j 37 8 m 43 8 l 43 20 l S", &.{
        .{ 10, 4, 0 },   .{ 11, 4, 255 }, .{ 22, 4, 255 }, .{ 21, 5, 255 }, .{ 20, 6, 0 },
        .{ 34, 4, 255 }, .{ 33, 5, 0 },   .{ 46, 4, 255 }, .{ 45, 5, 255 }, .{ 44, 6, 0 },
    });
}

test "PDF dashes carry across segments, restart for subpaths and honor odd arrays" {
    try expectPathPixels("2 w [3 2] 1 d 2 5 m 9 5 l 9 15 l 2 18 m 16 18 l S [3] 0 d 2 23 m 16 23 l S 1 J [0 5] 0 d 2 28 m 16 28 l S", &.{
        .{ 2, 4, 0 },  .{ 3, 5, 0 },     .{ 4, 5, 255 }, .{ 5, 5, 255 },  .{ 6, 5, 0 },    .{ 8, 5, 0 },  .{ 8, 6, 255 },  .{ 8, 7, 0 },
        .{ 2, 18, 0 }, .{ 4, 18, 255 },  .{ 6, 18, 0 },  .{ 8, 18, 0 },   .{ 9, 18, 255 }, .{ 4, 23, 0 }, .{ 5, 23, 255 }, .{ 7, 23, 255 },
        .{ 8, 23, 0 }, .{ 11, 23, 255 }, .{ 2, 28, 0 },  .{ 3, 28, 255 }, .{ 6, 28, 0 },   .{ 7, 28, 0 }, .{ 8, 28, 255 },
    });
    try std.testing.expectError(error.InvalidDash, expectPathPixels("[0 0] 1 d", &.{}));
}

test "PDF text matrices rotate and reflect the glyph masks and their advances" {
    const t = std.testing;
    const input = "%PDF-1.4\n1 0 obj<</Type/Catalog/Pages 2 0 R>>endobj\n2 0 obj<</Type/Pages/Kids[3 0 R]/MediaBox[0 0 144 48]>>endobj\n3 0 obj<</Type/Page/Contents 4 0 R>>endobj\n4 0 obj<<>>stream\n" ++
        "BT /F 23 Tf 2 Ts 1 0 0 1 7 13 Tm (FR) Tj 0 1 -1 0 83 7 Tm (FR) Tj -100 Tz 1 0 0 1 137 13 Tm (FR) Tj ET\nendstream\nendobj\n";
    var out = Io.Writer.Allocating.init(t.allocator);
    defer out.deinit();
    try render(t.allocator, input, 72, false, false, &out.writer);
    var r = Io.Reader.fixed(out.written());
    var im = try mem.readmemimage(t.allocator, &r);
    defer im.deinit();
    var ink: usize = 0;
    for (0..48) |j| {
        const y: i32 = @intCast(j);
        for (0..48) |i| {
            const x: i32 = @intCast(i);
            const value = im.pixel(draw.Pt(x, y));
            if (value < 255) ink += 1;
            try t.expectEqual(value, im.pixel(draw.Pt(48 + y, 47 - x)));
            try t.expectEqual(value, im.pixel(draw.Pt(143 - x, y)));
        }
    }
    try t.expect(ink > 100);
}

// Minimal synthetic SFNT. Glyph A is a 500 by 750 rectangle with a 750
// unit advance. It makes stroke and clipping boundaries exact on every OS.
fn testFont() [320]u8 {
    var f: [320]u8 = @splat(0);
    const tables = [_]struct { *const [4]u8, u32, u32 }{
        .{ "head", 124, 54 }, .{ "hhea", 180, 36 }, .{ "maxp", 216, 6 },  .{ "hmtx", 224, 8 },
        .{ "loca", 232, 6 },  .{ "glyf", 240, 34 }, .{ "cmap", 276, 40 },
    };
    std.mem.writeInt(u32, f[0..4], 0x10000, .big);
    std.mem.writeInt(u16, f[4..6], tables.len, .big);
    for (tables, 0..) |t, i| {
        const dir = f[12 + i * 16 ..];
        @memcpy(dir[0..4], t[0]);
        std.mem.writeInt(u32, dir[8..12], t[1], .big);
        std.mem.writeInt(u32, dir[12..16], t[2], .big);
    }
    std.mem.writeInt(u16, f[142..144], 1000, .big);
    std.mem.writeInt(u16, f[184..186], 750, .big);
    std.mem.writeInt(i16, f[186..188], -250, .big);
    std.mem.writeInt(u16, f[214..216], 2, .big);
    std.mem.writeInt(u16, f[220..222], 2, .big);
    std.mem.writeInt(u16, f[228..230], 750, .big);
    std.mem.writeInt(u16, f[236..238], 17, .big);
    for ([_]i16{ 1, 0, 0, 500, 750, 3, 0, 0x101, 0x101, 0, 500, 0, -500, 0, 0, 750, 0 }, 0..) |word, i|
        std.mem.writeInt(i16, f[240 + i * 2 ..][0..2], word, .big);
    for ([_]u32{ 1, 0x3000a, 12, 0xc0000, 28, 0, 1, 'A', 'A', 1 }, 0..) |word, i|
        std.mem.writeInt(u32, f[276 + i * 4 ..][0..4], word, .big);
    return f;
}

test "PDF embedded TrueType glyph outlines support fill, stroke, advance and clip" {
    const t = std.testing;
    const font = testFont();
    const input = try std.fmt.allocPrint(t.allocator, "%PDF-1.4\n1 0 obj<</Type/Catalog/Pages 2 0 R>>endobj\n2 0 obj<</Type/Pages/Kids[3 0 R]/MediaBox[0 0 64 24]>>endobj\n" ++
        "3 0 obj<</Type/Page/Resources<</Font<</F 5 0 R>>>>/Contents 4 0 R>>endobj\n4 0 obj<<>>stream\n" ++
        "BT /F 16 Tf 2 4 Td (AA) Tj 1 Tr 2 w (A) Tj 7 Tr (A) Tj ET .5 g 0 0 64 24 re f\nendstream\nendobj\n" ++
        "5 0 obj<</Type/Font/Subtype/TrueType/FontDescriptor<</FontFile2 6 0 R>>>>endobj\n6 0 obj<</Length {d}>>stream\n{s}\nendstream\nendobj\n", .{ font.len, &font });
    defer t.allocator.free(input);
    var out = Io.Writer.Allocating.init(t.allocator);
    defer out.deinit();
    try render(t.allocator, input, 72, false, false, &out.writer);
    var r = Io.Reader.fixed(out.written());
    var im = try mem.readmemimage(t.allocator, &r);
    defer im.deinit();
    for (0..24) |y| for (0..64) |x| {
        const body = y >= 8 and y < 20;
        const fill = body and ((x >= 2 and x < 10) or (x >= 14 and x < 22));
        const stroke = (x >= 25 and x < 35 and y >= 7 and y < 21) and !(x >= 27 and x < 33 and y >= 9 and y < 19);
        const clipped = body and x >= 38 and x < 46;
        const expected: u32 = if (fill or stroke) 0 else if (clipped) 128 else 255;
        try t.expectEqual(expected, im.pixel(draw.Pt(@intCast(x), @intCast(y))));
    };
}

test "PDF Identity-H uses CID widths and glyph IDs from an embedded subset without cmap" {
    const t = std.testing;
    var font = testFont();
    std.mem.writeInt(u16, font[4..6], 6, .big);
    const input = try std.fmt.allocPrint(t.allocator, "%PDF-1.4\n1 0 obj<</Type/Catalog/Pages 2 0 R>>endobj\n2 0 obj<</Type/Pages/Kids[3 0 R]/MediaBox[0 0 80 24]>>endobj\n" ++
        "3 0 obj<</Type/Page/Resources<</Font<</F 5 0 R>>>>/Contents 4 0 R>>endobj\n4 0 obj<<>>stream\n" ++
        "BT /F 16 Tf 2 4 Td [<00010002> 0 <0003000400050001>] TJ ET\nendstream\nendobj\n" ++
        "5 0 obj<</Type/Font/Subtype/Type0/Encoding/Identity-H/DescendantFonts[7 0 R]>>endobj\n6 0 obj<</Length {d}>>stream\n{s}\nendstream\nendobj\n" ++
        "7 0 obj<</Type/Font/Subtype/CIDFontType2/DW 875/W[1 [750 1000] 3 4 625]/CIDToGIDMap 8 0 R/FontDescriptor<</FontFile2 6 0 R>>>>endobj\n" ++
        "8 0 obj<</Length 25/Filter/ASCIIHexDecode>>stream\n000000010001000100010001>\nendstream\nendobj\n", .{ font.len, &font });
    defer t.allocator.free(input);
    var out = Io.Writer.Allocating.init(t.allocator);
    defer out.deinit();
    try render(t.allocator, input, 72, false, false, &out.writer);
    var r = Io.Reader.fixed(out.written());
    var im = try mem.readmemimage(t.allocator, &r);
    defer im.deinit();
    for (0..80) |x| {
        var expected: u32 = 255;
        for ([_]usize{ 2, 14, 30, 40, 50, 64 }) |start| if (x >= start and x < start + 8) {
            expected = 0;
        };
        try t.expectEqual(expected, im.pixel(draw.Pt(@intCast(x), 10)));
    }
}

test "PDF Unicode fallback agrees across Differences, ToUnicode, MacRoman and WinAnsi" {
    const t = std.testing;
    const input = "%PDF-1.4\n1 0 obj<</Type/Catalog/Pages 2 0 R>>endobj\n2 0 obj<</Type/Pages/Kids[3 0 R]/MediaBox[0 0 160 40]>>endobj\n" ++
        "3 0 obj<</Type/Page/Resources<</Font<</D 5 0 R/U 6 0 R/M 7 0 R/W 8 0 R>>>>/Contents 4 0 R>>endobj\n4 0 obj<<>>stream\n" ++
        "BT /D 24 Tf 3 8 Td (A) Tj /U 24 Tf 32 0 Td <1000> Tj /M 24 Tf 32 0 Td <8e> Tj /W 24 Tf 32 0 Td <e9> Tj 32 0 Td (?) Tj ET\nendstream\nendobj\n" ++
        "5 0 obj<</Type/Font/Encoding<</Differences[65 /eacute]>>>>endobj\n" ++
        "6 0 obj<</Type/Font/Subtype/Type0/Encoding/Identity-H/DescendantFonts[<<>>]/ToUnicode 9 0 R>>endobj\n" ++
        "7 0 obj<</Type/Font/Encoding/MacRomanEncoding>>endobj\n8 0 obj<</Type/Font/Encoding/WinAnsiEncoding>>endobj\n" ++
        "9 0 obj<<>>stream\n1 beginbfchar <1000> <00E9> endbfchar\nendstream\nendobj\n";
    var out = Io.Writer.Allocating.init(t.allocator);
    defer out.deinit();
    try render(t.allocator, input, 72, false, false, &out.writer);
    var r = Io.Reader.fixed(out.written());
    var im = try mem.readmemimage(t.allocator, &r);
    defer im.deinit();
    var different: usize = 0;
    var ink: usize = 0;
    for (0..40) |y| {
        const row = im.data[y * im.stride ..];
        for (1..4) |i| try t.expectEqualSlices(u8, row[0..32], row[32 * i ..][0..32]);
        for (row[0..32], row[128..160]) |v, q| {
            if (v != q) different += 1;
            if (v < 255) ink += 1;
        }
    }
    try t.expect(different > 30 and ink > 30);
}

test "sampled PDF gradient decodes packed 12-bit values, remaps domain and interpolates" {
    const t = std.testing;
    const input = "%PDF-1.4\n1 0 obj<</Type/Catalog/Pages 2 0 R>>endobj\n2 0 obj<</Type/Pages/Kids[3 0 R]/MediaBox[0 0 5 1]>>endobj\n" ++
        "3 0 obj<</Type/Page/Resources<</Shading<</A 5 0 R>>>>/Contents 4 0 R>>endobj\n4 0 obj<<>>stream\n/A sh\nendstream\nendobj\n" ++
        "5 0 obj<</ShadingType 2/ColorSpace/DeviceGray/Coords[.5 0 4.5 0]/Domain[-2 2]/Function 6 0 R>>endobj\n" ++
        "6 0 obj<</FunctionType 0/Domain[-2 2]/Range[0 1]/Size[3]/BitsPerSample 12/Encode[2 0]/Decode[1 0]/Filter/ASCIIHexDecode>>stream\n000FFF5550>\nendstream\nendobj\n";
    var out = Io.Writer.Allocating.init(t.allocator);
    defer out.deinit();
    try render(t.allocator, input, 72, false, false, &out.writer);
    var r = Io.Reader.fixed(out.written());
    var im = try mem.readmemimage(t.allocator, &r);
    defer im.deinit();
    for ([_]u32{ 170, 85, 0, 128, 255 }, 0..) |value, x| try t.expectEqual(value, im.pixel(draw.Pt(@intCast(x), 0)));
}

test "PDF named ICC colors and calibrated palettes survive graphics state saves" {
    try expectImageRow("/Pal cs 1 0 0 scn 0 0 .25 1 re f q 0 g .25 0 .25 1 re f Q 0 1 0 sc .5 0 .25 1 re f 0 0 1 scn .75 0 .25 1 re f", "6 0 obj[/ICCBased 7 0 R]endobj\n7 0 obj<</N 3/Alternate/DeviceRGB/Length 0>>stream\n\nendstream\nendobj\n", &.{ 76, 0, 150, 29 });
    try expectImageRow("/Pal cs 0 0 .5 1 re f 1 scn .5 0 .5 1 re f", "6 0 obj[/Indexed[/CalRGB<</WhitePoint[1 1 1]>>]1<ff0000 00ff00>]endobj\n", &.{ 76, 150 });
    try expectImageRow("/Im Do", "5 0 obj<</Subtype/Image/Width 2/Height 1/BitsPerComponent 8/ColorSpace/Pal/Length 6>>stream\n\xff\x00\x00\x00\x00\xff\nendstream\nendobj\n" ++
        "6 0 obj[/ICCBased 7 0 R]endobj\n7 0 obj<</N 3/Length 0>>stream\n\nendstream\nendobj\n", &.{ 76, 29 });
}

test "spot inks use full tint by default and convert through their alternate space" {
    try expectImageRow("/Pal cs 0 0 .25 1 re f .5 scn .25 0 .25 1 re f 0 sc .5 0 .5 1 re f", "6 0 obj[/Separation/Red/DeviceRGB 7 0 R]endobj\n7 0 obj<</FunctionType 2/Domain[0 1]/C0[1 1 1]/C1[1 0 0]/N 1>>endobj\n", &.{ 76, 166, 255, 255 });
    try expectImageRow("/Im Do", "5 0 obj<</Subtype/Image/Width 3/Height 1/BitsPerComponent 8/ColorSpace/Pal/Length 3>>stream\n\x00\x80\xff\nendstream\nendobj\n" ++
        "6 0 obj[/DeviceN[/Black]/DeviceGray 7 0 R]endobj\n" ++
        "7 0 obj<</FunctionType 0/Domain[0 1]/Range[0 1]/Size[2]/BitsPerSample 1/Length 1>>stream\n\x80\nendstream\nendobj\n", &.{ 255, 127, 0 });
}

test "PDF type 4 tint functions branch and clamp using their declared range" {
    try expectImageRow("/Im Do", "5 0 obj<</Subtype/Image/Width 3/Height 1/BitsPerComponent 8/ColorSpace/Pal/Length 3>>stream\n\x00\x80\xff\nendstream\nendobj\n" ++
        "6 0 obj[/Separation/Ink/DeviceGray 7 0 R]endobj\n" ++
        "7 0 obj<</FunctionType 4/Domain[0 1]/Range[.1 .9]>>stream\n{dup .5 gt {dup mul} {1 exch sub} ifelse}\nendstream\nendobj\n", &.{ 230, 64, 230 });
}

test "PDF DeviceN sampled tint varies the first input fastest and interpolates both axes" {
    try expectImageRow("/Pal cs 0 0 scn 0 0 .2 1 re f 1 0 scn .2 0 .2 1 re f 0 1 scn .4 0 .2 1 re f 1 1 scn .6 0 .2 1 re f .5 .5 scn .8 0 .2 1 re f", "6 0 obj[/DeviceN[/A/B]/DeviceGray 7 0 R]endobj\n" ++
        "7 0 obj<</FunctionType 0/Domain[0 1 0 1]/Range[0 1]/Size[2 2]/BitsPerSample 8/Length 4>>stream\n\x00\x40\x80\xff\nendstream\nendobj\n", &.{ 0, 64, 128, 255, 112 });
    try expectImageRow("/Im Do", "5 0 obj<</Subtype/Image/Width 2/Height 1/BitsPerComponent 8/ColorSpace/Pal/Length 4>>stream\n\x80\x80\xff\x00\nendstream\nendobj\n" ++
        "6 0 obj[/DeviceN[/A/B]/DeviceGray 7 0 R]endobj\n" ++
        "7 0 obj<</FunctionType 4/Domain[0 1 0 1]/Range[0 1]>>stream\n{mul}\nendstream\nendobj\n", &.{ 64, 0 });
}

test "PDF two-dimensional shading applies the inverse matrix and rejects points outside the domain" {
    const t = std.testing;
    const input = "%PDF-1.4\n1 0 obj<</Type/Catalog/Pages 2 0 R>>endobj\n2 0 obj<</Type/Pages/Kids[3 0 R]/MediaBox[0 0 4 4]>>endobj\n" ++
        "3 0 obj<</Type/Page/Resources<</Shading<</A 5 0 R>>>>/Contents 4 0 R>>endobj\n4 0 obj<<>>stream\n/A sh\nendstream\nendobj\n" ++
        "5 0 obj<</ShadingType 1/ColorSpace/DeviceGray/Matrix[2 0 0 2 .5 .5]/Function 6 0 R>>endobj\n" ++
        "6 0 obj<</FunctionType 4/Domain[0 1 0 1]/Range[0 1]>>stream\n{2 mul add 3 div}\nendstream\nendobj\n";
    var out = Io.Writer.Allocating.init(t.allocator);
    defer out.deinit();
    try render(t.allocator, input, 72, false, false, &out.writer);
    var r = Io.Reader.fixed(out.written());
    var im = try mem.readmemimage(t.allocator, &r);
    defer im.deinit();
    for ([_][3]i32{ .{ 0, 3, 0 }, .{ 1, 3, 43 }, .{ 2, 3, 85 }, .{ 1, 2, 128 }, .{ 0, 1, 170 }, .{ 3, 3, 255 }, .{ 0, 0, 255 } }) |pt|
        try t.expectEqual(@as(u32, @intCast(pt[2])), im.pixel(draw.Pt(pt[0], pt[1])));
}

test "PDF free-form triangles reuse edges and packed lattices apply functions" {
    const t = std.testing;
    const head = "%PDF-1.4\n1 0 obj<</Type/Catalog/Pages 2 0 R>>endobj\n2 0 obj<</Type/Pages/Kids[3 0 R]/MediaBox[0 0 4 4]>>endobj\n" ++
        "3 0 obj<</Type/Page/Resources<</Shading<</A 5 0 R>>>>/Contents 4 0 R>>endobj\n4 0 obj<<>>stream\n0 0 4 3 re W n /A sh\nendstream\nendobj\n" ++
        "5 0 obj<</ColorSpace/DeviceGray/Decode[0 4 0 4 0 1]";
    for ([_]Str{
        head ++ "/ShadingType 4/BitsPerCoordinate 8/BitsPerFlag 8/BitsPerComponent 8/Length 16>>stream\n" ++
            "\x00\x00\x00\x00\x00\xff\x00\xff\x00\x00\xff\x00\x01\xff\xff\xff\nendstream\nendobj\n",
        head ++ "/ShadingType 5/BitsPerCoordinate 4/BitsPerComponent 1/VerticesPerRow 2/Function 6 0 R/Length 8>>stream\n" ++
            "\x00\x00\xf0\x80\x0f\x00\xff\x80\nendstream\nendobj\n" ++
            "6 0 obj<</FunctionType 2/Domain[0 1]/C0[1]/C1[0]/N 1>>endobj\n",
    }, 0..) |input, i| {
        var out = Io.Writer.Allocating.init(t.allocator);
        defer out.deinit();
        try render(t.allocator, input, 72, false, false, &out.writer);
        var r = Io.Reader.fixed(out.written());
        var im = try mem.readmemimage(t.allocator, &r);
        defer im.deinit();
        for ([_]u32{ 32, 96, 159, 223 }, 0..) |ink, x| {
            const k: i32 = @intCast(x);
            try t.expectEqual(255, im.pixel(draw.Pt(k, 0)));
            for (1..4) |y| try t.expectEqual(if (i == 0) ink else 255 - ink, im.pixel(draw.Pt(k, @intCast(y))));
        }
    }
}

test "PDF Coons and tensor patches share an edge and reverse a ramp" {
    const t = std.testing;
    const head = "%PDF-1.4\n1 0 obj<</Type/Catalog/Pages 2 0 R>>endobj\n2 0 obj<</Type/Pages/Kids[3 0 R]/MediaBox[0 0 6 3]>>endobj\n" ++
        "3 0 obj<</Type/Page/Resources<</Shading<</A 5 0 R>>>>/Contents 4 0 R>>endobj\n4 0 obj<<>>stream\n/A sh\nendstream\nendobj\n" ++
        "5 0 obj<</ColorSpace/DeviceGray/Decode[0 7.5 0 3 0 1]/BitsPerCoordinate 4/BitsPerFlag 2/BitsPerComponent 1/ShadingType ";
    // Pack two adjacent 3x3 squares. Each flag is followed immediately by
    // 4-bit XY pairs and 1-bit gray values. Flag 1 reuses the right edge.
    const first = "\x00\x08\x10\x18\x19\x5a\x9b\xd3\xcb\xc3\xc2\x81";
    const second = "\x63\xeb\xf3\xf2\xb1\x70\x28\x20";
    for ([_]Str{
        head ++ "6/Length 22>>stream\n" ++ first ++ "\x58" ++ second ++ "\x00\nendstream\nendobj\n",
        head ++ "7/Length 30>>stream\n" ++ first ++ "\x49\x51\x52\x8a\x98" ++ second ++ "\x21\x62\xaa\xa9\x40\nendstream\nendobj\n",
    }) |input| {
        var out = Io.Writer.Allocating.init(t.allocator);
        defer out.deinit();
        try render(t.allocator, input, 72, false, false, &out.writer);
        var r = Io.Reader.fixed(out.written());
        var im = try mem.readmemimage(t.allocator, &r);
        defer im.deinit();
        for ([_]i32{ 43, 128, 213, 213, 128, 43 }, 0..) |ink, x| {
            for (0..3) |y| {
                const actual: i32 = @intCast(im.pixel(draw.Pt(@intCast(x), @intCast(y))));
                try t.expect(@abs(actual - ink) <= 1);
            }
        }
    }
}

test "PDF shading pattern fills honor the initial matrix, path holes and saved state" {
    const t = std.testing;
    const input = "%PDF-1.4\n1 0 obj<</Type/Catalog/Pages 2 0 R>>endobj\n2 0 obj<</Type/Pages/Kids[3 0 R]/MediaBox[0 0 6 2]>>endobj\n" ++
        "3 0 obj<</Type/Page/Resources<</Pattern<</P 5 0 R>>>>/Contents 4 0 R>>endobj\n" ++
        "4 0 obj<<>>stream\n/Pattern cs /P scn q 0 g 0 0 1 1 re f Q 2 0 0 1 0 0 cm .5 0 2 2 re 1 0 .5 1 re f*\nendstream\nendobj\n" ++
        "5 0 obj<</PatternType 2/Matrix[2 0 0 1 1 0]/Shading<</ShadingType 2/ColorSpace/DeviceGray/Coords[0 0 2 0]/Function<</FunctionType 2/Domain[0 1]/N 1>>>>>>endobj\n";
    var out = Io.Writer.Allocating.init(t.allocator);
    defer out.deinit();
    try render(t.allocator, input, 72, false, false, &out.writer);
    var r = Io.Reader.fixed(out.written());
    var im = try mem.readmemimage(t.allocator, &r);
    defer im.deinit();
    for ([_]u32{ 255, 32, 96, 159, 223, 255 }, 0..) |ink, x| try t.expectEqual(ink, im.pixel(draw.Pt(@intCast(x), 0)));
    for ([_]u32{ 0, 32, 255, 159, 223, 255 }, 0..) |ink, x| try t.expectEqual(ink, im.pixel(draw.Pt(@intCast(x), 1)));
}

test "PDF rotated tiling cells clip to BBox and repeat colored and stencil patterns" {
    const t = std.testing;
    const head = "%PDF-1.4\n1 0 obj<</Type/Catalog/Pages 2 0 R>>endobj\n2 0 obj<</Type/Pages/Kids[3 0 R]/MediaBox[0 0 4 4]>>endobj\n" ++
        "3 0 obj<</Type/Page/Resources<</Pattern<</P 5 0 R>>/ColorSpace<</S[/Pattern/DeviceRGB]>>>>/Contents 4 0 R>>endobj\n4 0 obj<<>>stream\n";
    const tail = " 0 0 4 4 re f\nendstream\nendobj\n5 0 obj<</PatternType 1/TilingType 1/BBox[0 0 1 1]/XStep -2/YStep 2/Matrix[0 1 -1 0 1 1]/Resources<<>>/PaintType ";
    const cell = "-1 -1 4 4 re f\nendstream\nendobj\n";
    for ([_]Str{
        head ++ "/Pattern cs /P scn" ++ tail ++ "1>>stream\n.25 g " ++ cell,
        head ++ "/S cs 1 0 0 /P scn" ++ tail ++ "2>>stream\n" ++ cell,
    }, [_]u32{ 64, 76 }) |input, ink| {
        var out = Io.Writer.Allocating.init(t.allocator);
        defer out.deinit();
        try render(t.allocator, input, 72, false, false, &out.writer);
        var r = Io.Reader.fixed(out.written());
        var im = try mem.readmemimage(t.allocator, &r);
        defer im.deinit();
        for (0..4) |x| {
            for (0..4) |y| {
                try t.expectEqual(if (x % 2 == 0 and y % 2 == 0) ink else 255, im.pixel(draw.Pt(@intCast(x), @intCast(y))));
            }
        }
    }
}

test "PDF dashed stencil strokes clip tiles and preserve fill color" {
    const t = std.testing;
    const input = "%PDF-1.4\n1 0 obj<</Type/Catalog/Pages 2 0 R>>endobj\n2 0 obj<</Type/Pages/Kids[3 0 R]/MediaBox[0 0 6 4]>>endobj\n" ++
        "3 0 obj<</Type/Page/Resources<</Pattern<</P 5 0 R>>/ColorSpace<</S[/Pattern/DeviceGray]>>>>/Contents 4 0 R>>endobj\n" ++
        "4 0 obj<<>>stream\n0 g /S CS .5 /P SCN 2 w [2 2] 0 d 0 2 m 6 2 l S 0 0 6 1 re f\nendstream\nendobj\n" ++
        "5 0 obj<</PatternType 1/PaintType 2/TilingType 1/BBox[0 0 2 2]/XStep 2/YStep 2/Resources<<>>>>stream\n0 0 1 2 re f\nendstream\nendobj\n";
    var out = Io.Writer.Allocating.init(t.allocator);
    defer out.deinit();
    try render(t.allocator, input, 72, false, false, &out.writer);
    var r = Io.Reader.fixed(out.written());
    var im = try mem.readmemimage(t.allocator, &r);
    defer im.deinit();
    for ([_]u32{ 128, 255, 255, 255, 128, 255 }, 0..) |ink, x| {
        const i: i32 = @intCast(x);
        try t.expectEqual(255, im.pixel(draw.Pt(i, 0)));
        try t.expectEqual(ink, im.pixel(draw.Pt(i, 1)));
        try t.expectEqual(ink, im.pixel(draw.Pt(i, 2)));
        try t.expectEqual(0, im.pixel(draw.Pt(i, 3)));
    }
}

test "PDF fallback glyphs trace stroke-only and fill-plus-stroke contours" {
    const t = std.testing;
    const input = "%PDF-1.4\n1 0 obj<</Type/Catalog/Pages 2 0 R>>endobj\n2 0 obj<</Type/Pages/Kids[3 0 R]/MediaBox[0 0 180 90]>>endobj\n" ++
        "3 0 obj<</Type/Page/Contents 4 0 R>>endobj\n4 0 obj<<>>stream\n1 w 0 G .5 g BT /F 100 Tf 10 10 Td 1 Tr (O) Tj 90 0 Td 2 Tr (O) Tj ET\nendstream\nendobj\n";
    var out = Io.Writer.Allocating.init(t.allocator);
    defer out.deinit();
    try render(t.allocator, input, 72, false, false, &out.writer);
    var r = Io.Reader.fixed(out.written());
    var im = try mem.readmemimage(t.allocator, &r);
    defer im.deinit();
    var stroke: usize = 0;
    var fill: usize = 0;
    for (0..90) |y| {
        for (0..90) |x| {
            const pt = draw.Pt(@intCast(x), @intCast(y));
            const a = im.pixel(pt);
            const b = im.pixel(draw.Pt(pt.x + 90, pt.y));
            if (a == 0) stroke += 1;
            if (b == 128) fill += 1;
            try t.expectEqual(if (b == 128) @as(u32, 255) else b, a);
        }
    }
    try t.expect(stroke > 100 and fill > 100);
}

test "PDF Type 3 glyphs select named procedures and use custom matrix advances" {
    const t = std.testing;
    const input = "%PDF-1.4\n1 0 obj<</Type/Catalog/Pages 2 0 R>>endobj\n2 0 obj<</Type/Pages/Kids[3 0 R]/MediaBox[0 0 8 2]>>endobj\n" ++
        "3 0 obj<</Type/Page/Resources<</Font<</F 5 0 R>>>>/Contents 4 0 R>>endobj\n" ++
        "4 0 obj<<>>stream\n.5 g BT /F 2 Tf (ABBA) Tj ET\nendstream\nendobj\n" ++
        "5 0 obj<</Type/Font/Subtype/Type3/FontMatrix[.05 0 0 .05 0 0]/FontBBox[0 0 20 20]/Encoding<</Differences[65/mark]>>" ++
        "/CharProcs<</mark 6 0 R/B 7 0 R>>/FirstChar 65/LastChar 66/Widths[20 20]>>endobj\n" ++
        "6 0 obj<<>>stream\n20 0 0 0 20 20 d1 0 0 10 20 re f\nendstream\nendobj\n" ++
        "7 0 obj<<>>stream\n20 0 d0 0 g 10 0 10 20 re f\nendstream\nendobj\n";
    var out = Io.Writer.Allocating.init(t.allocator);
    defer out.deinit();
    try render(t.allocator, input, 72, false, false, &out.writer);
    var r = Io.Reader.fixed(out.written());
    var im = try mem.readmemimage(t.allocator, &r);
    defer im.deinit();
    for ([_]u32{ 128, 255, 255, 0, 255, 0, 128, 255 }, 0..) |ink, x| {
        try t.expectEqual(ink, im.pixel(draw.Pt(@intCast(x), 0)));
        try t.expectEqual(ink, im.pixel(draw.Pt(@intCast(x), 1)));
    }
}

test "PDF recursive Type 3 glyph does not exhaust the interpreter stack" {
    const t = std.testing;
    const input = "%PDF-1.4\n1 0 obj<</Type/Catalog/Pages 2 0 R>>endobj\n2 0 obj<</Type/Pages/Kids[3 0 R]/MediaBox[0 0 2 2]>>endobj\n" ++
        "3 0 obj<</Type/Page/Resources<</Font<</F 5 0 R>>>>/Contents 4 0 R>>endobj\n" ++
        "4 0 obj<<>>stream\nBT /F 2 Tf (A) Tj ET\nendstream\nendobj\n" ++
        "5 0 obj<</Type/Font/Subtype/Type3/FontMatrix[.5 0 0 .5 0 0]/CharProcs<</A 4 0 R>>/FirstChar 65/LastChar 65/Widths[1]>>endobj\n";
    var out = Io.Writer.Allocating.init(t.allocator);
    defer out.deinit();
    try t.expectError(error.InvalidCharProcs, render(t.allocator, input, 72, false, false, &out.writer));
}

test "PDF Identity-V uses individual, range and default vertical origins and TJ displacements" {
    const t = std.testing;
    const head = "%PDF-1.4\n1 0 obj<</Type/Catalog/Pages 2 0 R>>endobj\n2 0 obj<</Type/Pages/Kids[3 0 R]/MediaBox[0 0 50 60]>>endobj\n" ++
        "3 0 obj<</Type/Page/Resources<</Font<</F 5 0 R>>>>/Contents 4 0 R>>endobj\n4 0 obj<<>>stream\nBT /F 10 Tf ";
    const tail = " ET\nendstream\nendobj\n5 0 obj<</Type/Font/Subtype/Type0/Encoding/Identity-";
    const desc = "/DescendantFonts[6 0 R]>>endobj\n6 0 obj<</Subtype/CIDFontType2/DW 1000/DW2[900 -1100]/W2[65[-1000 400 800]66 66 -1200 300 700]>>endobj\n";
    const vertical = head ++ "25 55 Td [<0041> 100 <00420043>] TJ" ++ tail ++ "V" ++ desc;
    const horizontal = head ++ "21 47 Td <0041> Tj 1 -10 Td <0042> Tj -2 -14 Td <0043> Tj" ++ tail ++ "H" ++ desc;
    var a = Io.Writer.Allocating.init(t.allocator);
    defer a.deinit();
    var b = Io.Writer.Allocating.init(t.allocator);
    defer b.deinit();
    try render(t.allocator, vertical, 72, false, false, &a.writer);
    try render(t.allocator, horizontal, 72, false, false, &b.writer);
    try t.expectEqualSlices(u8, b.written(), a.written());
}

test "PDF embedded CMaps separate CID metrics and variable-length ToUnicode codes" {
    const t = std.testing;
    const head = "%PDF-1.4\n1 0 obj<</Type/Catalog/Pages 2 0 R>>endobj\n2 0 obj<</Type/Pages/Kids[3 0 R]/MediaBox[0 0 100 30]>>endobj\n" ++
        "3 0 obj<</Type/Page/Resources<</Font<</F 5 0 R>>>>/Contents 4 0 R>>endobj\n4 0 obj<<>>stream\nBT /F 20 Tf 2 5 Td ";
    const mid = " Tj ET\nendstream\nendobj\n5 0 obj<</Type/Font/Subtype/Type0/DescendantFonts[6 0 R]/Encoding";
    const mapped = head ++ "<01028101AABBFFFF000001>" ++ mid ++ " 7 0 R/ToUnicode 8 0 R>>endobj\n" ++
        "6 0 obj<</Subtype/CIDFontType2/W[1[500 600 700 800 900]]>>endobj\n" ++
        "7 0 obj<<>>stream\n4 begincodespacerange <00><7f> <8100><81ff> <aa0000><aaffff> <ff000000><ffffffff> endcodespacerange\n" ++
        "1 begincidrange <01><02> 1 endcidrange 3 begincidchar <ff000001> 5 <8101> 3 <aabbff> 4 endcidchar\nendstream\nendobj\n" ++
        "8 0 obj<<>>stream\n1 beginbfrange <01><02><0041> endbfrange 3 beginbfchar <8101><0043> <aabbff><0044> <ff000001><0045> endbfchar\nendstream\nendobj\n";
    const identity = head ++ "<00410042004300440045>" ++ mid ++ "/Identity-H>>endobj\n6 0 obj<</Subtype/CIDFontType2/W[65[500 600 700 800 900]]>>endobj\n";
    var a = Io.Writer.Allocating.init(t.allocator);
    defer a.deinit();
    var b = Io.Writer.Allocating.init(t.allocator);
    defer b.deinit();
    try render(t.allocator, mapped, 72, false, false, &a.writer);
    try render(t.allocator, identity, 72, false, false, &b.writer);
    try t.expectEqualSlices(u8, b.written(), a.written());
}
