// PDF simple and horizontal or vertical Identity composite font selection. Widths
// are stored in em units. CID ranges stay compact even for a full plane.
const Font = @This();
const CMap = @import("cmap.zig");
const std = @import("std");
const Alloc = std.mem.Allocator;
const Str = []const u8;
const pdf = @import("document.zig");
const Lexer = pdf.Lexer;
const get = pdf.get;
const eq = pdf.eq;
const num = pdf.num;
const dpost = @import("../postscript/dpost.zig");
fn real(n: anytype) f64 {
    return @floatFromInt(n);
}

pub const Metric = struct { advance: f64, x: f64 = 0, y: f64 = 0 };
const Range = struct { first: u16, last: u16, value: Metric };
const Type3 = struct {
    matrix: [6]f64,
    resources: Str,
    glyphs: [256]Str = @splat(""),
};
const Ttf = @import("../ttf.zig");

encoding: @import("encoding.zig") = .{},
composite: bool = false,
cmap: ?CMap = null,
type3: ?*const Type3 = null,
cid_map: ?Str = null,
default_width: f64 = 1,
ranges: []const Range = &.{},
vertical: bool = false,
vertical_ranges: []const Range = &.{},
default_vertical: Metric = .{ .advance = -1, .y = 0.88 },
embedded: ?*const Ttf = null,
face: Str = "R",
widths: [256]f64 = @splat(0.5),
pub fn load(a: Alloc, doc: *const pdf.Document, resources: Str, key: Str) !Font {
    const fonts = doc.resolve(get(resources, "/Font"));
    const parent = doc.resolve(get(fonts, key));
    const encoding = doc.resolve(get(parent, "/Encoding"));
    var cmap: ?CMap = null;
    if (eq(get(parent, "/Subtype"), "/Type0")) {
        if (pdf.ref(get(parent, "/Encoding"))) |id| {
            const obj = doc.objects.get(id) orelse return error.BadCMap;
            if (obj.stream != null) cmap = try CMap.parse(a, try obj.contents(a));
        }
    }
    const composite = eq(get(parent, "/Subtype"), "/Type0") and (cmap != null or eq(encoding, "/Identity-H") or eq(encoding, "/Identity-V"));
    var children = Lexer.array(doc.resolve(get(parent, "/DescendantFonts")));
    const font = if (composite) doc.resolve(children.value() orelse return error.InvalidCIDFont) else parent;
    const raw = get(font, "/BaseFont");
    const base = if (std.mem.findScalar(u8, raw, '+')) |i| raw[i + 1 ..] else std.mem.trimStart(u8, raw, "/");
    var f: Font = .{ .composite = composite, .cmap = cmap };
    if (eq(get(font, "/Subtype"), "/Type3")) {
        const t = try a.create(Type3);
        t.* = .{ .matrix = undefined, .resources = doc.resolve(get(font, "/Resources")) };
        try @import("function.zig").numbers(doc.resolve(get(font, "/FontMatrix")), &t.matrix);
        const procs = doc.resolve(get(font, "/CharProcs"));
        if (!pdf.starts(procs, "<<")) return error.InvalidCharProcs;
        // Differences provide arbitrary glyph names. For unchanged codes,
        // match standard names in CharProcs to the base encoding.
        var names: [256]Str = @splat("");
        try f.encoding.simpleNames(a, doc, doc.resolve(get(font, "/Encoding")), &names);
        var table: std.StringHashMapUnmanaged(Str) = .empty;
        var base_names: std.AutoHashMapUnmanaged(u21, Str) = .empty;
        var items = Lexer{ .data = procs[2..] };
        while (items.next()) |key_name| {
            if (eq(key_name, ">>")) break;
            if (key_name[0] != '/' or table.count() >= 4096) return error.InvalidCharProcs;
            const proc = items.value() orelse return error.InvalidCharProcs;
            try table.put(a, key_name, proc);
            if (@import("encoding.zig").name(key_name)) |scalar| try base_names.put(a, scalar, proc);
        }
        for (&t.glyphs, names, 0..) |*glyph, name, i| {
            const entry = if (name.len != 0) table.get(name) else base_names.get(f.encoding.rune(@intCast(i)));
            glyph.* = entry orelse table.get("/.notdef") orelse "";
        }
        var widths = Lexer.array(doc.resolve(get(font, "/Widths")));
        const first = try std.fmt.parseInt(u8, doc.resolve(get(font, "/FirstChar")), 10);
        f.widths = @splat(0);
        for (f.widths[first..]) |*width| width.* = try num(widths.next() orelse break);
        f.type3 = t;
        return f;
    }
    if (!composite) try f.encoding.simple(a, doc, doc.resolve(get(font, "/Encoding")));
    if (pdf.ref(get(parent, "/ToUnicode"))) |id| {
        if (doc.objects.get(id)) |obj| {
            const stream = try obj.contents(a);
            f.encoding.unicode(a, stream) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => {}, // Ignore unsupported entries in optional character maps.
            };
        }
    }
    const bold = std.mem.find(u8, base, "Bold") != null or std.mem.find(u8, base, "Demi") != null;
    const italic = std.mem.find(u8, base, "Italic") != null or std.mem.find(u8, base, "Oblique") != null;
    f.face = if (bold) if (italic) "BI" else "B" else if (italic) "I" else "R";
    var metrics: dpost.Metrics = .{};
    metrics.load(if (raw.len == 0) "Times-Roman" else base);
    for (metrics.widths, 0..) |width, i| f.widths[i] = real(width) / 100;
    const desc = doc.resolve(get(font, "/FontDescriptor"));
    const file = pdf.ref(get(desc, "/FontFile2")) orelse pdf.ref(get(desc, "/FontFile3"));
    if (file) |id| {
        if (doc.objects.get(id)) |obj| {
            if (get(obj.value, "/Subtype").len == 0 or eq(get(obj.value, "/Subtype"), "/OpenType")) {
                const bytes = try obj.contents(a);
                const parsed = try a.create(Ttf);
                if (if (composite) Ttf.parseIndexed(a, bytes) else Ttf.parse(a, bytes, 0)) |ttf| {
                    parsed.* = ttf;
                    f.embedded = parsed;
                    for (&f.widths, 0..) |*width, i| {
                        if (ttf.mapping.get(f.encoding.rune(@intCast(i)))) |glyph| width.* = try ttf.glyphAdvance(glyph);
                    }
                } else |err| switch (err) {
                    error.OutOfMemory => return err,
                    else => {}, // Fall back to Times for unsupported subsets.
                }
            }
        }
    }
    if (composite) {
        const gid = get(font, "/CIDToGIDMap");
        if (pdf.ref(gid)) |id| {
            const obj = doc.objects.get(id) orelse return error.InvalidCIDFont;
            if (obj.stream != null) f.cid_map = try obj.contents(a);
        }
        const dw = doc.resolve(get(font, "/DW"));
        if (dw.len > 0) f.default_width = try num(dw) / 1000;
        f.ranges = try cidWidths(a, doc, doc.resolve(get(font, "/W")), false);
        if (eq(encoding, "/Identity-V") or (cmap != null and cmap.?.vertical)) {
            f.vertical = true;
            const dw2 = doc.resolve(get(font, "/DW2"));
            if (dw2.len != 0) {
                var defaults: [2]f64 = undefined;
                try @import("function.zig").numbers(dw2, &defaults);
                f.default_vertical = .{ .advance = defaults[1] / 1000, .y = defaults[0] / 1000 };
            }
            f.vertical_ranges = try cidWidths(a, doc, doc.resolve(get(font, "/W2")), true);
        }
        return f;
    }
    const first = std.fmt.parseInt(usize, get(font, "/FirstChar"), 10) catch 0;
    var widths = Lexer.array(doc.resolve(get(font, "/Widths")));
    if (first < 256) for (f.widths[first..]) |*width| {
        width.* = (try num(widths.next() orelse break)) / 1000;
    };
    return f;
}

fn metric(width: Str, list: *Lexer, vertical: bool) !Metric {
    var result = Metric{ .advance = try num(width) / 1000 };
    if (vertical) {
        result.x = try num(list.next() orelse return error.InvalidCIDWidth) / 1000;
        result.y = try num(list.next() orelse return error.InvalidCIDWidth) / 1000;
    }
    return result;
}
fn add(ranges: *std.ArrayList(Range), a: Alloc, first: u16, last: u16, value: Metric) !void {
    if (first > last or (ranges.items.len > 0 and ranges.getLast().last >= first)) return error.InvalidCIDWidth;
    try ranges.append(a, .{ .first = first, .last = last, .value = value });
}
fn cidWidths(a: Alloc, doc: *const pdf.Document, values: Str, vertical: bool) ![]const Range {
    var ranges: std.ArrayList(Range) = .empty;
    var it = Lexer.array(values);
    while (it.next()) |token| {
        const first = try std.fmt.parseInt(u16, token, 10);
        const next = doc.resolve(it.value() orelse return error.InvalidCIDWidth);
        if (pdf.starts(next, "[")) {
            var list = Lexer.array(next);
            var code: u32 = first;
            while (list.next()) |v| : (code += 1) {
                if (code > 65535) return error.InvalidCIDWidth;
                try add(&ranges, a, @intCast(code), @intCast(code), try metric(v, &list, vertical));
            }
        } else {
            const last = try std.fmt.parseInt(u16, next, 10);
            try add(&ranges, a, first, last, try metric(it.next() orelse return error.InvalidCIDWidth, &it, vertical));
        }
    }
    return ranges.items;
}
fn lookup(ranges: []const Range, c: u16) ?Metric {
    var lo: usize = 0;
    var hi = ranges.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const r = ranges[mid];
        if (c < r.first) hi = mid else if (c > r.last) lo = mid + 1 else return r.value;
    }
    return null;
}
pub fn advance(f: *const Font, c: u16) f64 {
    if (!f.composite) return f.widths[c];
    return if (lookup(f.ranges, c)) |horizontal| horizontal.advance else f.default_width;
}
pub fn verticalMetric(f: *const Font, c: u16) Metric {
    if (lookup(f.vertical_ranges, c)) |v| return v;
    var result = f.default_vertical;
    result.x = f.advance(c) / 2;
    return result;
}
pub fn glyphId(f: *const Font, c: u16) ?u16 {
    const font = f.embedded orelse return null;
    if (!f.composite) return font.mapping.get(f.encoding.rune(c)) orelse font.mapping.get(c);
    const id = if (f.cid_map) |map| idx: {
        const offset = @as(usize, c) * 2;
        if (offset + 2 > map.len) return null;
        break :idx std.mem.readInt(u16, map[offset..][0..2], .big);
    } else c;
    return if (id < font.n) id else null;
}
pub fn fallback(f: *const Font, c: CMap.Code) u21 {
    return switch (f.encoding.decode(c)) {
        0xa0 => ' ',
        0xad, 0x2212 => '-',
        else => |r| r,
    };
}
