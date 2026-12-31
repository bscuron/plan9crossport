// Read standard DVI version 2 directly. TeX specials are length-delimited
// data and never executed. Use the installed troff metrics for fallback text.
const std = @import("std");
const Raster = @import("raster.zig").Raster;
const Special = @import("dvispecial.zig");
const Pk = @import("pk.zig");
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
pub const Search = struct {
    io: Io,
    dirs: Str,
    fn valid(name: Str) bool {
        if (name.len == 0) return false;
        // Font definitions may include a TeX installation path. Resolve
        // only the base name and only in explicitly configured directories.
        for (name) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.findScalar(u8, "-_.+", c) == null) return false;
        return true;
    }
    fn find(s: Search, a: Alloc, leaf: Str, limit: usize) !?[]u8 {
        var paths = std.mem.tokenizeScalar(u8, s.dirs, std.fs.path.delimiter);
        while (paths.next()) |dir| {
            const file = try std.fs.path.join(a, &.{ dir, leaf });
            defer a.free(file);
            return Io.Dir.cwd().readFileAlloc(s.io, file, a, .limited(limit)) catch |err| switch (err) {
                error.FileNotFound, error.NotDir => continue,
                else => return err,
            };
        }
        return null;
    }
    fn bitmap(s: Search, a: Alloc, arena: Alloc, name: Str, resolution: i32, budget: *usize) !?*const Pk {
        if (!valid(name)) return null;
        const leaf = try std.fmt.allocPrint(a, "{s}.{d}pk", .{ name, resolution });
        defer a.free(leaf);
        const data = try s.find(a, leaf, 16 * 1024 * 1024) orelse return null;
        defer a.free(data);
        return try Pk.load(arena, data, budget);
    }
    fn lookup(s: Search, a: Alloc, name: Str, f: *Font) !void {
        if (!valid(name)) return;
        const leaf = try std.fmt.allocPrint(a, "{s}.tfm", .{name});
        defer a.free(leaf);
        const data = try s.find(a, leaf, 262144) orelse return;
        defer a.free(data);
        try f.widths(data);
    }
};
const Font = struct {
    size: i64,
    metrics: Metrics = .{},
    pk: ?*const Pk = null,
    fn widths(f: *Font, data: Str) !void {
        if (data.len < 24) return error.TruncatedMetricFile;
        const total: usize = std.mem.readInt(u16, data[0..2], .big);
        const header: usize = std.mem.readInt(u16, data[2..4], .big);
        const first: usize = std.mem.readInt(u16, data[4..6], .big);
        const last: usize = std.mem.readInt(u16, data[6..8], .big);
        const count: usize = std.mem.readInt(u16, data[8..10], .big);
        if (total * 4 > data.len or last > 255 or first > last or count == 0 or count > 256) return error.InvalidMetricFile;
        const chars = 6 + header;
        const table = chars + last - first + 1;
        if (table + count > total) return error.TruncatedMetricFile;
        for (first..last + 1) |i| {
            const index: usize = data[4 * (chars + i - first)];
            if (index >= count) return error.InvalidMetricFile;
            if (index == 0) continue;
            const fraction: i64 = std.mem.readInt(i32, data[4 * (table + index) ..][0..4], .big);
            // TFM widths are signed 12.20 fixed point multiples of the em.
            f.metrics.widths[i] = @divFloor(fraction * f.size, 1 << 20);
        }
    }
    fn read(r: *Io.Reader, a: Alloc, search: ?Search, arena: Alloc, budget: *usize, dpi: i32, mag: i64) !Font {
        try r.discardAll(4);
        const size = try field(r, 4, true);
        if (size <= 0) return error.InvalidFontSize;
        const design = try field(r, 4, true);
        const area = try r.takeByte();
        const count = try r.takeByte();
        try r.discardAll(area);
        var f = Font{ .size = size };
        const name = try r.take(count);
        f.metrics.load(family(name));
        for (&f.metrics.widths) |*w| w.* = @divTrunc(w.* * size, 100);
        if (search) |s| {
            if (design > 0) {
                const resolution = @round(@as(f64, @floatFromInt(dpi)) * @as(f64, @floatFromInt(mag)) * @as(f64, @floatFromInt(size)) / (1000 * @as(f64, @floatFromInt(design))));
                if (resolution >= 1 and resolution <= 96000) f.pk = try s.bitmap(a, arena, name, @intFromFloat(resolution), budget);
                if (f.pk) |pk| for (&pk.glyphs, 0..) |*slot, i| {
                    if (slot.*) |g| f.metrics.widths[i] = @divFloor(@as(i64, g.tfm) * size, 1 << 20);
                };
            }
            try s.lookup(a, name, &f);
        }
        return f;
    }
    fn glyph(f: *const Font, r: *Raster, scale: f64, p: Position, n: i64) !i64 {
        const code: u8 = if (n >= 0 and n < 256) @intCast(n) else '?';
        if (f.pk) |pk| {
            if (pk.glyphs[code]) |g| {
                g.paint(r.image, units(p.h, scale, r.dpi), units(p.v, scale, r.dpi), @intCast(r.ink));
                return f.metrics.widths[code];
            }
        }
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
        return f.metrics.widths[code];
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
        @memset(row[@intCast(rect.min.x)..@intCast(rect.max.x)], @intCast(r.ink));
    }
}
pub fn render(a: Alloc, data: Str, dpi: i32, out: *Io.Writer, search: ?Search) !void {
    var src = Io.Reader.fixed(data);
    if (try src.takeByte() != 247 or try src.takeByte() != 2) return error.InvalidDvi;
    const num = try field(&src, 4, true);
    const den = try field(&src, 4, true);
    const mag = try field(&src, 4, true);
    if (num <= 0 or den <= 0 or mag <= 0) return error.InvalidDviUnits;
    const scale = @as(f64, @floatFromInt(num)) * @as(f64, @floatFromInt(mag)) / (@as(f64, @floatFromInt(den)) * 254000000);
    try src.discardAll(try src.takeByte());
    var bitmap_arena = std.heap.ArenaAllocator.init(a);
    defer bitmap_arena.deinit();
    var budget: usize = 32 * 1024 * 1024;
    var fonts: std.AutoHashMapUnmanaged(i64, Font) = .empty;
    defer fonts.deinit(a);
    var font_id: i64 = -1;
    var pos = Position{};
    var stack: std.ArrayList(Position) = .empty;
    defer stack.deinit(a);
    if (dpi < 1 or dpi > 9600) return error.InvalidResolution;
    var specials = Special{ .width = @divTrunc(17 * dpi, 2), .height = 11 * dpi };
    defer specials.stack.deinit(a);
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
                const bg = specials.layout(src, dpi) catch |err| switch (err) {
                    error.EndOfStream => 255,
                    else => return err,
                };
                if (@as(i64, specials.width) * specials.height > 128 * 1024 * 1024) return error.InvalidPageSize;
                page = try Raster.init(a, specials.width, specials.height, dpi);
                if (bg != 255) @memset(page.?.image.data, bg);
                page.?.ink = specials.ink;
                continue;
            },
            243...246 => {
                const id = try field(&src, op - 242, false);
                if (fonts.count() >= 4096) return error.TooManyFonts;
                try fonts.put(a, id, try Font.read(&src, a, search, bitmap_arena.allocator(), &budget, dpi, mag));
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
            239...242 => {
                try specials.apply(a, try Special.read(&src, op));
                r.ink = specials.ink;
            },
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
    try render(t.allocator, doc, 100, &bytes.writer, null);
    var reader = Io.Reader.fixed(bytes.written());
    var a = try mem.readmemimage(t.allocator, &reader);
    defer a.deinit();
    try t.expectEqual(0, a.pixel(d.Pt(98, 109)));
    try t.expectEqual(0, a.pixel(d.Pt(100, 99)));
    try t.expectEqual(255, a.pixel(d.Pt(99, 99)));
    var b = try mem.readmemimage(t.allocator, &reader);
    defer b.deinit();
    try t.expect(std.mem.min(u8, b.data) < 128);
    try t.expectError(error.StackUnderflow, render(t.allocator, pre ++ bop ++ "\x8e", 100, &bytes.writer, null));
}

test "TFM widths use big endian character indices and signed em fractions" {
    const t = std.testing;
    var metrics = [_]u8{ 0, 13, 0, 2, 0, 65, 0, 66, 0, 3 } ++ @as([22]u8, @splat(0)) ++ [_]u8{ 1, 0, 0, 0, 2, 0, 0, 0, 0, 0, 0, 0, 0, 8, 0, 0, 255, 252, 0, 0 };
    var f = Font{ .size = 655360 };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "cmr10.tfm", .data = &metrics });
    const dir = try std.fs.path.join(t.allocator, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path });
    defer t.allocator.free(dir);
    const search = Search{ .io = t.io, .dirs = dir };
    try search.lookup(t.allocator, "cmr10", &f);
    try t.expectEqual(327680, f.metrics.widths['A']);
    try t.expectEqual(-163840, f.metrics.widths['B']);
    metrics[32] = 3;
    try t.expectError(error.InvalidMetricFile, f.widths(&metrics));
}

test "DVI reads size-specific PK bitmaps and packet widths in TEXFONTS" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const pk = "\xf7\x59\x00" ++ @as([16]u8, @splat(0)) ++
        "\xe0\x09A\x08\x00\x00\x08\x03\x02\xff\x01\xa8" ++
        "\xd8\x0aB\x08\x00\x00\x08\x04\x03\x00\x02\xe2\x31\xf5";
    try tmp.dir.writeFile(t.io, .{ .sub_path = "pkdemo.200pk", .data = pk });
    const dir = try std.fs.path.join(t.allocator, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path });
    defer t.allocator.free(dir);
    const pre = "\xf7\x02\x00\x03\xe0\x30\x00\x00\x00\x64\x00\x00\x03\xe8\x00";
    const font = "\xf3\x00" ++ @as([7]u8, @splat(0)) ++ "\x10\x00\x00\x00\x08\x00\x06pkdemo";
    const doc = pre ++ font ++ "\x8b" ++ @as([44]u8, @splat(0)) ++ "\xabAB\x8c\xf8";
    var bytes = Io.Writer.Allocating.init(t.allocator);
    defer bytes.deinit();
    try render(t.allocator, doc, 100, &bytes.writer, .{ .io = t.io, .dirs = dir });
    var reader = Io.Reader.fixed(bytes.written());
    var im = try mem.readmemimage(t.allocator, &reader);
    defer im.deinit();
    for ([_]u32{ 0, 255, 0, 255, 0, 255 }, 0..) |ink, i| try t.expectEqual(ink, im.pixel(d.Pt(@intCast(101 + i % 3), @intCast(99 + i / 3))));
    for (98..101) |y| for (108..112) |x| {
        try t.expectEqual(if (x == 111) @as(u32, 255) else 0, im.pixel(d.Pt(@intCast(x), @intCast(y))));
    };
}

fn special(comptime data: Str) [data.len + 2]u8 {
    return [_]u8{ 239, data.len } ++ data[0..data.len].*;
}
test "DVI page layout scans late background and nested color specials" {
    const t = std.testing;
    const pre = "\xf7\x02\x00\x03\xe0\x30\x00\x00\x00\x64\x00\x00\x03\xe8\x00";
    const bop = "\x8b" ++ @as([44]u8, @splat(0));
    const rect = "\x84\x00\x00\x00\x02\x00\x00\x00\x04";
    const data = pre ++ bop ++ special("color push rgb 1 0 0") ++ rect ++ special("color push gray .5") ++ rect ++ special("color pop") ++ rect ++ special("color pop") ++ rect ++ special("background gray .8") ++ special("papersize=2in, 38.1mm") ++ "\x8c" ++ bop ++ "\x8c\xf8";
    var bytes = Io.Writer.Allocating.init(t.allocator);
    defer bytes.deinit();
    try render(t.allocator, data, 100, &bytes.writer, null);
    var reader = Io.Reader.fixed(bytes.written());
    var first = try mem.readmemimage(t.allocator, &reader);
    defer first.deinit();
    try t.expectEqual(d.Rect(0, 0, 200, 150), first.r);
    try t.expectEqual(204, first.pixel(d.Pt(0, 0)));
    for ([_]u32{ 76, 128, 76, 0 }, 0..) |ink, i| try t.expectEqual(ink, first.pixel(d.Pt(@intCast(100 + 4 * i), 99)));
    var second = try mem.readmemimage(t.allocator, &reader);
    defer second.deinit();
    try t.expectEqual(first.r, second.r);
    try t.expectEqual(255, second.pixel(d.Pt(0, 0)));
}
