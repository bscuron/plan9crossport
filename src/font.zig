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
    scale: i32 = 1,

    pub fn render(g: Glyph, dst: mem.Image, origin: draw.Point, clip: draw.Rectangle, color: u32) void {
        const left = origin.x +| g.bearing;
        const top = origin.y +| g.baseline +| g.rect.min.y * g.scale;
        var rect = draw.Rect(left, top, left +| draw.Dx(g.rect) * g.scale, top +| draw.Dy(g.rect) * g.scale);
        if (!draw.rectclip(&rect, clip) or !draw.rectclip(&rect, dst.r) or !draw.rectclip(&rect, dst.clipr)) return;
        var y = rect.min.y;
        while (y < rect.max.y) : (y += 1) {
            var x = rect.min.x;
            while (x < rect.max.x) : (x += 1) {
                const point = draw.Pt(x, y);
                const src = draw.Pt(g.rect.min.x + @divTrunc(x - left, g.scale), g.rect.min.y + @divTrunc(y - top, g.scale));
                const alpha = g.image.rgba(src) >> 24;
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
};
pub const Font = struct {
    arena: std.heap.ArenaAllocator,
    io: Io,
    height: i32,
    ascent: i32,
    ranges: []Range,
    subfont_depth: u8 = 8,
    scale: i32 = 1,
    pcf: ?@import("pcf.zig") = null,
    outline: ?*const @import("ttf.zig") = null,
    generated: ?*@import("fontsrv.zig").Generator = null,
    catalogue_arena: ?*std.heap.ArenaAllocator = null,

    pub fn open(io: Io, gpa: Alloc, path: Str) !Font {
        if (!alias(path) and std.mem.findAny(u8, path, "*,") == null) return openLocal(io, gpa, path);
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
        return openDpiAt(io, gpa, root, path, false);
    }
    /// Select the alternate name after a comma for high DPI displays. Without
    /// one, double the requested fontsrv size or expand the bitmap pixels.
    pub fn openDpiAt(io: Io, gpa: Alloc, root: Str, spec: Str, high: bool) !Font {
        const pair = std.mem.cutScalar(u8, spec, ',');
        var path = if (pair) |names| (if (high) names[1] else names[0]) else spec;
        var factor: i32 = 1;
        if (std.mem.cutScalar(u8, path, '*')) |scaled| {
            if (scaled[0].len > 0) {
                const n = std.fmt.parseInt(u8, scaled[0], 10) catch 0;
                if (n != 0) {
                    factor = n;
                    path = scaled[1];
                }
            }
        }
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        if (high and pair == null) {
            if (std.mem.startsWith(u8, path, "/mnt/font/")) {
                const rest = std.mem.cutScalar(u8, path[10..], '/') orelse return error.BadFont;
                var n: usize = 0;
                while (n < rest[1].len and std.ascii.isDigit(rest[1][n])) n += 1;
                const size = try std.fmt.parseInt(u8, rest[1][0..n], 10);
                if (size <= 127) path = try std.fmt.bufPrint(&buf, "/mnt/font/{s}/{d}{s}", .{ rest[0], size * 2, rest[1][n..] }) else factor *= 2;
            } else factor *= 2;
        }
        var f = try openBase(io, gpa, root, path);
        f.scale = factor;
        f.height *= factor;
        f.ascent *= factor;
        return f;
    }
    fn openBase(io: Io, gpa: Alloc, root: Str, path: Str) !Font {
        if (std.mem.startsWith(u8, path, "/mnt/font/")) {
            var arena = std.heap.ArenaAllocator.init(gpa);
            errdefer arena.deinit();
            // Catalogue faces allocate subfonts lazily. Keep their parent
            // allocator at a stable address when this Font moves by value.
            const backing = try arena.allocator().create(std.heap.ArenaAllocator);
            backing.* = .init(gpa);
            errdefer backing.deinit();
            const a = backing.allocator();
            const generator = try @import("fontsrv.zig").Generator.open(io, a, root, path[10..]);
            const ranges = try a.alloc(Range, generator.face.blocks.len);
            for (ranges, generator.face.blocks) |*r, lo| r.* = .{ .low = lo, .high = lo + 31, .offset = 0, .path = "" };
            return .{ .arena = arena, .io = io, .height = generator.height(), .ascent = generator.ascent(), .ranges = ranges, .generated = generator, .catalogue_arena = backing };
        }
        // libdraw/defont.h embeds the Lucida Typewriter Latin-1 subfont.
        if (std.mem.eql(u8, path, "*default*")) return embedded(io, gpa, @embedFile("font/lucm/latin1.9"));
        const rel = if (std.mem.startsWith(u8, path, "#9/font/")) path[8..] else if (std.mem.startsWith(u8, path, "/lib/font/bit/")) path[14..] else return openLocal(io, gpa, path);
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
            const subpath = if (std.mem.eql(u8, filename, "*default*") or std.fs.path.isAbsolute(filename))
                filename
            else
                try std.fs.path.join(a, &.{ std.fs.path.dirname(path) orelse ".", filename });
            try ranges.append(a, .{ .low = low, .high = high, .offset = if (fourth == null) 0 else try std.fmt.parseInt(u16, third, 0), .path = subpath });
        }
        if (ranges.items.len == 0) return error.BadFont;
        return .{ .arena = arena, .io = io, .height = height, .ascent = ascent, .ranges = ranges.items };
    }
    pub fn deinit(f: *Font) void {
        if (f.catalogue_arena) |backing| backing.deinit();
        f.arena.deinit();
        f.* = undefined;
    }
    /// Open a packed subfont as a font whose rune numbers start at zero.
    /// A path without a depth suffix selects the deepest available file.
    pub fn openSubfont(io: Io, gpa: Alloc, path: Str) !Font {
        var font = Font{ .io = io, .arena = std.heap.ArenaAllocator.init(gpa), .height = 0, .ascent = 0, .ranges = &.{} };
        errdefer font.deinit();
        try font.initSubfont(try font.read(path));
        return font;
    }
    pub fn embedded(io: Io, gpa: Alloc, comptime bytes: Str) !Font {
        var font = Font{ .io = io, .arena = std.heap.ArenaAllocator.init(gpa), .height = 0, .ascent = 0, .ranges = &.{} };
        errdefer font.deinit();
        try font.initSubfont(try Subfont.load(font.arena.allocator(), bytes));
        return font;
    }
    fn initSubfont(font: *Font, sub: Subfont) !void {
        if (sub.table.len < 12) return error.BadSubfont;
        font.ranges = try font.arena.allocator().alloc(Range, 1);
        font.height = draw.Dy(sub.bits.r);
        font.ascent = sub.ascent;
        font.ranges[0] = .{ .low = 0, .high = @intCast(sub.table.len / 6 - 2), .offset = 0, .path = "", .sub = sub };
    }
    fn read(f: *Font, path: Str) !Subfont {
        const a = f.arena.allocator();
        if (std.mem.eql(u8, path, "*default*")) return Subfont.load(a, @embedFile("font/lucm/latin1.9"));
        // libdraw/subfontname.c tries the highest usable log-depth
        // suffix first. An unsuffixed subfont is the final fallback.
        var buf: [std.fs.max_path_bytes + 2]u8 = undefined;
        for ([_]Str{ ".3", ".2", ".1", ".0", "" }, [_]u8{ 8, 4, 2, 1, 0 }) |suffix, depth| {
            if (depth > f.subfont_depth) continue;
            const file = try std.fmt.bufPrint(&buf, "{s}{s}", .{ path, suffix });
            const bytes = Io.Dir.cwd().readFileAlloc(f.io, file, a, .limited(1 << 25)) catch |err| switch (err) {
                error.FileNotFound, error.AccessDenied => continue,
                else => return err,
            };
            return Subfont.load(a, bytes);
        }
        return error.FileNotFound;
    }
    /// libdraw's named subfont cache remembers one file per display.
    /// Each font owns its glyphs, so only the name is borrowed here.
    pub const SubfontCache = struct {
        owner: ?*const Font = null,
        path: Str = "",
        loaded: bool = false,

        pub fn forget(cache: *SubfontCache, f: *const Font) void {
            if (cache.owner == f) cache.* = .{};
        }
    };

    pub fn cachedGlyph(f: *Font, rune: u21, cache: *SubfontCache) !?Glyph {
        cache.loaded = false;
        return f.lookup(rune, true, cache);
    }

    pub fn glyph(f: *Font, rune: u21) !?Glyph {
        return f.lookup(rune, true, null);
    }
    pub fn glyphExact(f: *Font, rune: u21) !?Glyph {
        return f.lookup(rune, false, null);
    }
    fn lookup(f: *Font, rune: u21, comptime fallback: bool, cache: ?*SubfontCache) !?Glyph {
        // loadchar stops at the first matching descriptor, even when
        // its subfont is unavailable or the glyph has no advance.
        for (f.ranges) |*r| {
            if (rune < r.low or rune > r.high) continue;
            if (r.sub == null) {
                const a = f.arena.allocator();
                r.sub = if (f.outline) |outline|
                    try outline.block(a, r.low, @divTrunc(f.height, f.scale), true)
                else if (f.generated) |generated|
                    try generated.block(a, r.low)
                else if (f.pcf) |pcf|
                    try pcf.block(a, r.low)
                else
                    f.read(r.path) catch |err| switch (err) {
                        error.FileNotFound => break,
                        else => return err,
                    };
                if (cache) |c| {
                    const named = r.path.len != 0 and f.pcf == null;
                    if (!named or c.owner == null or c.owner.?.scale != f.scale or !std.mem.eql(u8, c.path, r.path))
                        c.loaded = true;
                    c.owner = f;
                    c.path = if (named) r.path else "";
                }
            }
            const sf = &r.sub.?;
            const index = @as(usize, rune - r.low) + r.offset;
            if (index + 1 >= sf.table.len / 6 or sf.table[6 * index + 5] == 0) {
                // TryPJW tests the translated index here. Index zero
                // already denotes the missing-character slot.
                if (index == 0) return null;
                break;
            }
            const ch = sf.table[6 * index ..];
            const rect = draw.Rect(std.mem.readInt(u16, ch[0..2], .little), ch[2], std.mem.readInt(u16, ch[6..8], .little), ch[3]);
            if (!draw.rectinrect(rect, sf.bits.r)) return error.BadSubfont;
            return .{ .image = sf.bits, .rect = rect, .bearing = @as(i32, @as(i8, @bitCast(ch[4]))) * f.scale, .advance = @as(i32, ch[5]) * f.scale, .baseline = f.ascent - sf.ascent * f.scale, .scale = f.scale };
        }
        if (fallback and rune != 0) return f.lookup(0, false, cache);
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

test "first matching range controls fallback even when rune zero is missing" {
    const t = std.testing;
    var f = try Font.embedded(t.io, t.allocator, @embedFile("font/lucm/latin1.9"));
    defer f.deinit();
    const valid = f.ranges[0];
    var missing = valid;
    missing.offset = 500;
    var ranges = [_]Range{ missing, valid };
    f.ranges = &ranges;
    try t.expect(try f.glyphExact('A') == null);
    try t.expect(try f.glyph('A') == null);
    try t.expect(try f.glyph(0) == null);
    // Restrict the first range to 'A' so the second supplies rune zero.
    ranges[0].low = 'A';
    ranges[0].high = 'A';
    ranges[1].offset = 'F';
    const replacement = (try f.glyph(0)).?;
    try t.expectEqual(replacement.rect, (try f.glyph('A')).?.rect);
}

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
test "DPI pairing and integer scaling duplicate the source pixels" {
    const t = std.testing;
    var raw = try Font.openDpiAt(t.io, t.allocator, "src", "*default*,/mnt/font/Fixed/20/font", false);
    defer raw.deinit();
    var pair = try Font.openDpiAt(t.io, t.allocator, "src", "*default*,/mnt/font/Fixed/20/font", true);
    defer pair.deinit();
    var doubled = try Font.openDpiAt(t.io, t.allocator, "src", "/mnt/font/Fixed/15a/font", true);
    defer doubled.deinit();
    try t.expectEqual(20, pair.height);
    try t.expectEqual(30, doubled.height);
    try t.expectEqual(1, doubled.scale);
    var scaled = try Font.openAt(t.io, t.allocator, "src", "2**default*");
    defer scaled.deinit();
    try t.expectEqual(30, scaled.height);
    try t.expectEqual(18, try scaled.runeWidth('W'));
    var small = try mem.Image.init(t.allocator, draw.Rect(0, 0, 9, 15), draw.GREY8);
    defer small.deinit();
    var large = try mem.Image.init(t.allocator, draw.Rect(0, 0, 18, 30), draw.GREY8);
    defer large.deinit();
    (try raw.glyph('W')).?.render(small, draw.ZP, small.r, 0xffffffff);
    (try scaled.glyph('W')).?.render(large, draw.ZP, large.r, 0xffffffff);
    try t.expect(std.mem.max(u8, small.data) > 0);
    for (0..30) |y| for (0..18) |x| {
        try t.expectEqual(small.data[y / 2 * 9 + x / 2], large.data[y * 18 + x]);
    };
}
