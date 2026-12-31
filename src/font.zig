// Plan 9 font descriptors and packed subfont metrics.
// The font image is followed by three 12-byte decimal fields and n+1 Fontchars.
const std = @import("std");
const mem = @import("memdraw.zig");
const draw = @import("draw.zig");
const Str = []const u8;
const Alloc = std.mem.Allocator;
pub const Subfont = struct {
    bits: mem.Image,
    ascent: i32,
    table: Str,
    pub fn load(a: Alloc, bytes: Str) !Subfont {
        var r = std.Io.Reader.fixed(bytes);
        var bits = try mem.readmemimage(a, &r);
        errdefer bits.deinit();
        const header = try r.take(36);
        const n = try std.fmt.parseInt(usize, std.mem.trim(u8, header[0..12], " "), 10);
        if (n > 65536) return error.BadSubfont;
        const ascent = try std.fmt.parseInt(i32, std.mem.trim(u8, header[24..36], " "), 10);
        return .{ .bits = bits, .ascent = ascent, .table = try r.take((n + 1) * 6) };
    }
};

const Io = std.Io;
pub const Glyph = struct {
    image: mem.Image,
    rect: draw.Rectangle,
    bearing: i32,
    advance: i32,
    baseline: i32,

    pub fn render(g: Glyph, dst: mem.Image, origin: draw.Point, clip: draw.Rectangle, color: u32) void {
        var y = g.rect.min.y;
        while (y < g.rect.max.y) : (y += 1) {
            var x = g.rect.min.x;
            while (x < g.rect.max.x) : (x += 1) {
                const point = draw.Pt(origin.x + g.bearing + (x - g.rect.min.x), origin.y + g.baseline + y);
                if (!draw.ptinrect(point, clip) or !draw.ptinrect(point, dst.r) or !draw.ptinrect(point, dst.clipr)) continue;
                const alpha = g.image.rgba(draw.Pt(x, y)) >> 24;
                if (alpha == 0) continue;
                const bg = dst.rgba(point);
                var result: u32 = 0;
                inline for (.{ 0, 8, 16, 24 }) |shift| {
                    const mixed = (((color >> shift) & 255) * alpha + ((bg >> shift) & 255) * (255 - alpha) + 127) / 255;
                    result |= mixed << shift;
                }
                dst.put(point, mem.encode(dst.chan, result));
            }
        }
    }
};
const Range = struct {
    low: u21,
    high: u21,
    offset: u16,
    path: Str,
    sub: ?Subfont = null,
    missing: bool = false,
};
pub const Font = struct {
    arena: std.heap.ArenaAllocator,
    io: Io,
    height: i32,
    ascent: i32,
    ranges: []Range,
    pcf: ?@import("pcf.zig") = null,
    outline: ?*const @import("ttf.zig") = null,
    generated: ?*@import("fontsrv.zig").Generator = null,

    pub fn open(io: Io, gpa: Alloc, path: Str) !Font {
        if (!alias(path)) return openLocal(io, gpa, path);
        const bin = try std.process.executableDirPathAlloc(io, gpa);
        defer gpa.free(bin);
        return openAt(io, gpa, std.fs.path.dirname(bin) orelse ".", path);
    }
    fn alias(path: Str) bool {
        for ([_]Str{ "/mnt/font/", "/lib/font/bit/", "#9/font/", "*default*" }) |prefix| {
            if (std.mem.startsWith(u8, path, prefix)) return true;
        }
        return false;
    }
    /// Resolve virtual names against a caller-supplied PLAN9 installation.
    pub fn openAt(io: Io, gpa: Alloc, root: Str, path: Str) !Font {
        if (std.mem.startsWith(u8, path, "/mnt/font/")) {
            var arena = std.heap.ArenaAllocator.init(gpa);
            errdefer arena.deinit();
            const a = arena.allocator();
            const generator = try @import("fontsrv.zig").Generator.open(io, a, root, path[10..]);
            const ranges = try a.alloc(Range, generator.face.blocks.len);
            for (ranges, generator.face.blocks) |*r, lo| r.* = .{ .low = lo, .high = lo + 31, .offset = 0, .path = "" };
            return .{ .arena = arena, .io = io, .height = generator.height(), .ascent = generator.ascent(), .ranges = ranges, .generated = generator };
        }
        const rel = if (std.mem.eql(u8, path, "*default*")) "fixed/unicode.9x15.font" else if (std.mem.startsWith(u8, path, "#9/font/")) path[8..] else if (std.mem.startsWith(u8, path, "/lib/font/bit/")) path[14..] else return openLocal(io, gpa, path);
        const file = try std.fs.path.join(gpa, &.{ root, "font", rel });
        defer gpa.free(file);
        return openLocal(io, gpa, file);
    }
    pub fn openLocal(io: Io, gpa: Alloc, path: Str) !Font {
        return openIndex(io, gpa, path, 0);
    }
    pub fn openIndex(io: Io, gpa: Alloc, path: Str, index: usize) !Font {
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        if (std.ascii.endsWithIgnoreCase(path, ".ttf") or std.ascii.endsWithIgnoreCase(path, ".ttc") or std.ascii.endsWithIgnoreCase(path, ".otf")) {
            const Ttf = @import("ttf.zig");
            const t = try a.create(Ttf);
            t.* = try Ttf.open(io, a, path, index);
            const ranges = try a.alloc(Range, t.blocks.count());
            var iter = t.blocks.iterator(.{});
            for (ranges) |*r| {
                const lo: u21 = @intCast(iter.next().? * 32);
                r.* = .{ .low = lo, .high = lo + 31, .offset = 0, .path = "" };
            }
            return .{ .io = io, .arena = arena, .ranges = ranges, .height = 16, .ascent = t.ascent(16), .outline = t };
        }
        if (std.mem.endsWith(u8, path, ".pcf") or std.mem.endsWith(u8, path, ".pcf.gz")) {
            const pcf = try @import("pcf.zig").open(io, a, path);
            var ranges: std.ArrayList(Range) = .empty;
            for (0..pcf.encoding.len / 32) |i| {
                const lo: u21 = @intCast(i * 32);
                if (std.mem.min(u16, pcf.encoding[lo..][0..32]) != 65535)
                    try ranges.append(a, .{ .low = lo, .high = lo + 31, .offset = 0, .path = path });
            }
            return .{ .io = io, .arena = arena, .pcf = pcf, .ranges = ranges.items, .height = pcf.height, .ascent = pcf.ascent };
        }
        const descriptor = try Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1 << 20));
        var lines = std.mem.splitScalar(u8, descriptor, '\n');
        var height: i32 = 0;
        var ascent: i32 = 0;
        var ranges: std.ArrayList(Range) = .empty;
        while (lines.next()) |line| {
            var cols = std.mem.tokenizeAny(u8, line, " \t\r");
            const first = cols.next() orelse continue;
            if (first[0] == '#') continue;
            const second = cols.next() orelse return error.BadFont;
            if (height == 0) {
                height = try std.fmt.parseInt(u16, first, 10);
                ascent = try std.fmt.parseInt(u16, second, 10);
                if (height <= 0 or ascent > height) return error.BadFont;
                continue;
            }
            const third = cols.next() orelse return error.BadFont;
            const fourth = cols.next();
            const filename = fourth orelse third;
            const low = try std.fmt.parseInt(u21, first, 0);
            const high = try std.fmt.parseInt(u21, second, 0);
            if (high < low) return error.BadFont;
            try ranges.append(a, .{ .low = low, .high = high, .offset = if (fourth == null) 0 else try std.fmt.parseInt(u16, third, 0), .path = if (std.fs.path.isAbsolute(filename)) filename else try std.fs.path.join(a, &.{ std.fs.path.dirname(path) orelse ".", filename }) });
        }
        if (ranges.items.len == 0) return error.BadFont;
        return .{ .arena = arena, .io = io, .height = height, .ascent = ascent, .ranges = ranges.items };
    }
    pub fn deinit(f: *Font) void {
        f.arena.deinit();
        f.* = undefined;
    }
    fn read(f: *Font, path: Str) !Subfont {
        const a = f.arena.allocator();
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        for ([_]Str{ "", ".3", ".2", ".1", ".0" }) |suffix| {
            const file = try std.fmt.bufPrint(&buf, "{s}{s}", .{ path, suffix });
            const bytes = Io.Dir.cwd().readFileAlloc(f.io, file, a, .limited(1 << 25)) catch |err| if (err == error.FileNotFound) continue else return err;
            return Subfont.load(a, bytes);
        }
        return error.FileNotFound;
    }
    pub fn glyph(f: *Font, rune: u21) !?Glyph {
        return try f.glyphExact(rune) orelse if (rune == 0) null else f.glyphExact(0);
    }
    pub fn glyphExact(f: *Font, rune: u21) !?Glyph {
        for (f.ranges) |*r| {
            if (rune < r.low or rune > r.high or r.missing) continue;
            if (r.sub == null and f.outline != null) r.sub = try f.outline.?.block(f.arena.allocator(), r.low, f.height, true);
            if (r.sub == null and f.generated != null) r.sub = try f.generated.?.block(f.arena.allocator(), r.low);
            if (r.sub == null and f.pcf != null) r.sub = try f.pcf.?.block(f.arena.allocator(), r.low);
            if (r.sub == null) r.sub = f.read(r.path) catch |err| switch (err) {
                error.FileNotFound => {
                    r.missing = true;
                    continue;
                },
                else => return err,
            };
            const sf = &r.sub.?;
            const index = @as(usize, rune - r.low) + r.offset;
            if (index + 1 >= sf.table.len / 6) continue;
            const ch = sf.table[6 * index ..];
            if (ch[5] == 0) continue;
            const rect = draw.Rect(std.mem.readInt(u16, ch[0..2], .little), ch[2], std.mem.readInt(u16, ch[6..8], .little), ch[3]);
            if (!draw.rectinrect(rect, sf.bits.r)) return error.BadSubfont;
            return .{ .image = sf.bits, .rect = rect, .bearing = @as(i8, @bitCast(ch[4])), .advance = ch[5], .baseline = f.ascent - sf.ascent };
        }
        return null;
    }
    pub fn runeWidth(f: *Font, rune: u21) !i32 {
        return if (try f.glyph(rune)) |g| g.advance else 0;
    }
    pub fn stringWidth(f: *Font, s: Str) !i32 {
        var width: i32 = 0;
        var rest = s;
        while (@import("utf.zig").decode(rest)) |r| {
            width = try std.math.add(i32, width, try f.runeWidth(r.value));
            rest = rest[r.width..];
        }
        return width;
    }
};

test "fixed Unicode subfonts, measurement and clipped rendering" {
    var f = try Font.open(std.testing.io, std.testing.allocator, "src/font/fixed/unicode.9x15.font");
    defer f.deinit();
    try std.testing.expectEqual(27, try f.stringWidth("Aλé"));
    var dst = try mem.Image.init(std.testing.allocator, draw.Rect(0, 0, 20, 20), draw.GREY8);
    defer dst.deinit();
    (try f.glyph('A')).?.render(dst, draw.Pt(1, 1), draw.Rect(0, 0, 6, 20), 0xffffffff);
    var ink: usize = 0;
    for (dst.data, 0..) |pixel, i| if (pixel != 0) {
        try std.testing.expect(i % 20 < 6);
        ink += 1;
    };
    try std.testing.expect(ink != 0);
}
test "read X11 9x15 when installed" {
    const t = std.testing;
    var f = Font.open(t.io, t.allocator, "/usr/X11R6/lib/X11/fonts/misc/9x15.pcf.gz") catch |err| if (err == error.FileNotFound) return error.SkipZigTest else return err;
    defer f.deinit();
    try t.expectEqual(15, f.height);
    try t.expectEqual(9, try f.runeWidth('A'));
    const glyph = (try f.glyphExact('A')).?;
    try t.expect(std.mem.max(u8, glyph.image.data) > 0);
}
