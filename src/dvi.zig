// Read standard DVI version 2 directly. TeX specials are length-delimited
// data and never executed. Use the installed troff metrics for fallback text.
const std = @import("std");
const Raster = @import("raster.zig").Raster;
const Metrics = @import("postscript/dpost.zig").Metrics;
const mem = @import("memdraw.zig");
const d = @import("draw.zig");
const Io = std.Io;
const Str = []const u8;
const Alloc = std.mem.Allocator;
const Position = struct { h: i64 = 0, v: i64 = 0, w: i64 = 0, x: i64 = 0, y: i64 = 0, z: i64 = 0 };
fn field(r: *Io.Reader, n: u8, signed: bool) !i64 {
    const data = try r.take(n);
    var v: i64 = if (signed and data[0] >= 128) -1 else 0;
    for (data) |c| v = v * 256 + c;
    return v;
}
fn family(name: Str) Str {
    for ([_]struct { Str, Str }{
        .{ "cmbxti", "Times-BoldItalic" }, .{ "cmb", "Times-Bold" }, .{ "cmti", "Times-Italic" }, .{ "cmmi", "Times-Italic" }, .{ "cmsl", "Times-Italic" }, .{ "cmtt", "Courier" }, .{ "cmss", "Helvetica" },
    }) |pair| if (std.mem.startsWith(u8, name, pair[0])) return pair[1];
    return "Times-Roman";
}
const Font = struct {
    size: i64,
    metrics: Metrics = .{},
    fn read(r: *Io.Reader) !Font {
        try r.discardAll(4);
        const size = try field(r, 4, true);
        if (size <= 0) return error.InvalidFontSize;
        try r.discardAll(4);
        const area = try r.takeByte();
        const count = try r.takeByte();
        try r.discardAll(area);
        var f = Font{ .size = size };
        f.metrics.load(family(try r.take(count)));
        return f;
    }
    fn glyph(f: *const Font, r: *Raster, scale: f64, p: Position, n: i64) !i64 {
        const code: u8 = if (n >= 0 and n < 256) @intCast(n) else '?';
        const face = ([_]Str{ "R", "R", "I", "B", "BI", "CW", "H" })[f.metrics.face];
        const value: Str = switch (code) {
            11 => "ff",
            12 => "fi",
            13 => "fl",
            14 => "ffi",
            15 => "ffl",
            123 => "-",
            124 => "-",
            else => if (code < 32 or code > 126) "?" else &.{code},
        };
        const size = @as(f64, @floatFromInt(f.size)) * scale * 72;
        const x = units(p.h, scale, 720);
        const y = units(p.v, scale, 720);
        if (size > 0 and size <= 10000) {
            for (value, 0..) |ch, i| {
                const shift: i64 = @intFromFloat(@as(f64, @floatFromInt(i)) * size * 3);
                try r.glyph(&.{ch}, face, @intFromFloat(@round(size)), x + shift, y);
            }
        }
        return @divTrunc(f.metrics.widths[code] * f.size, 100);
    }
};
fn units(v: i64, scale: f64, dpi: i32) i32 {
    const x = (1 + @as(f64, @floatFromInt(v)) * scale) * @as(f64, @floatFromInt(dpi));
    return @intFromFloat(std.math.clamp(@round(x), -1e8, 1e8));
}
fn rule(r: *Raster, scale: f64, p: Position, w: i64, h: i64) void {
    if (w <= 0 or h <= 0) return;
    const x = units(p.h, scale, r.dpi);
    const y = units(p.v, scale, r.dpi);
    const right = @max(x + 1, units(p.h + w, scale, r.dpi));
    const top = @min(y - 1, units(p.v - h, scale, r.dpi));
    var rect = d.Rect(x, top, right, y);
    if (!d.rectclip(&rect, r.image.r)) return;
    var j = rect.min.y;
    while (j < rect.max.y) : (j += 1) {
        const row = r.image.data[@as(usize, @intCast(j)) * r.image.stride ..];
        @memset(row[@intCast(rect.min.x)..@intCast(rect.max.x)], 0);
    }
}
pub fn render(a: Alloc, data: Str, dpi: i32, out: *Io.Writer) !void {
    var src = Io.Reader.fixed(data);
    if (try src.takeByte() != 247 or try src.takeByte() != 2) return error.InvalidDvi;
    const num = try field(&src, 4, true);
    const den = try field(&src, 4, true);
    const mag = try field(&src, 4, true);
    if (num <= 0 or den <= 0 or mag <= 0) return error.InvalidDviUnits;
    const scale = @as(f64, @floatFromInt(num)) * @as(f64, @floatFromInt(mag)) / (@as(f64, @floatFromInt(den)) * 254000000);
    try src.discardAll(try src.takeByte());
    var fonts: std.AutoHashMapUnmanaged(i64, Font) = .empty;
    defer fonts.deinit(a);
    var font_id: i64 = -1;
    var pos = Position{};
    var stack: std.ArrayList(Position) = .empty;
    defer stack.deinit(a);
    var page: ?Raster = null;
    defer if (page) |*r| r.deinit();
    while (true) {
        const op = try src.takeByte();
        switch (op) {
            138 => continue,
            139 => {
                if (page != null) return error.NestedPage;
                try src.discardAll(44);
                pos = .{};
                font_id = -1;
                page = try Raster.init(a, @divTrunc(17 * dpi, 2), 11 * dpi, dpi);
                continue;
            },
            243...246 => {
                const id = try field(&src, op - 242, false);
                if (fonts.count() >= 4096) return error.TooManyFonts;
                try fonts.put(a, id, try Font.read(&src));
                continue;
            },
            248 => if (page != null) return error.UnclosedPage else return,
            else => {},
        }
        const r = if (page) |*p| p else return error.MissingPage;
        switch (op) {
            0...131, 133...136 => {
                const n = if (op < 128) op else try field(&src, if (op <= 131) op - 127 else op - 132, false);
                const font = fonts.getPtr(font_id) orelse return error.MissingFont;
                const advance = try font.glyph(r, scale, pos, n);
                if (op < 132) pos.h += advance;
            },
            132, 137 => {
                const h = try field(&src, 4, true);
                const w = try field(&src, 4, true);
                rule(r, scale, pos, w, h);
                if (op == 132) pos.h += w;
            },
            140 => {
                if (stack.items.len != 0) return error.UnbalancedPage;
                try mem.writememimage(r.image, out);
                r.deinit();
                page = null;
            },
            141 => try stack.append(a, pos),
            142 => pos = stack.pop() orelse return error.StackUnderflow,
            143...146 => pos.h += try field(&src, op - 142, true),
            147...151 => {
                if (op != 147) pos.w = try field(&src, op - 147, true);
                pos.h += pos.w;
            },
            152...156 => {
                if (op != 152) pos.x = try field(&src, op - 152, true);
                pos.h += pos.x;
            },
            157...160 => pos.v += try field(&src, op - 156, true),
            161...165 => {
                if (op != 161) pos.y = try field(&src, op - 161, true);
                pos.v += pos.y;
            },
            166...170 => {
                if (op != 166) pos.z = try field(&src, op - 166, true);
                pos.v += pos.z;
            },
            171...234 => font_id = op - 171,
            235...238 => font_id = try field(&src, op - 234, false),
            239...242 => try src.discardAll(@intCast(try field(&src, op - 238, false))),
            else => return error.InvalidDviCommand,
        }
    }
}
test "DVI signed movement, stack, rules, text, skipped special and page reset" {
    const t = std.testing;
    const pre = "\xf7\x02\x00\x03\xe0\x30\x00\x00\x00\x64\x00\x00\x03\xe8\x00";
    const bop = "\x8b" ++ @as([44]u8, @splat(0));
    const font = "\xf3\x00" ++ @as([7]u8, @splat(0)) ++ "\x10" ++ @as([5]u8, @splat(0)) ++ "\x05cmr10";
    const rectangle = "\x84\x00\x00\x00\x02\x00\x00\x00\x08";
    const doc = pre ++ font ++ bop ++ "\x8d\x8f\xfe\x9d\x0a" ++ rectangle ++ "\x8e\xef\x03abc" ++ rectangle ++ "\x8c" ++ bop ++ "\xabA\x8c\xf8";
    var bytes = Io.Writer.Allocating.init(t.allocator);
    defer bytes.deinit();
    try render(t.allocator, doc, 100, &bytes.writer);
    var reader = Io.Reader.fixed(bytes.written());
    var a = try mem.readmemimage(t.allocator, &reader);
    defer a.deinit();
    try t.expectEqual(0, a.pixel(d.Pt(98, 109)));
    try t.expectEqual(0, a.pixel(d.Pt(100, 99)));
    try t.expectEqual(255, a.pixel(d.Pt(99, 99)));
    var b = try mem.readmemimage(t.allocator, &reader);
    defer b.deinit();
    try t.expect(std.mem.min(u8, b.data) < 128);
    try t.expectError(error.StackUnderflow, render(t.allocator, pre ++ bop ++ "\x8e", 100, &bytes.writer));
}
