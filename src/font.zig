// Plan 9 font descriptors and packed subfont metrics.
// The font image is followed by three 12-byte numeric fields and n+1 Fontchars.
const std = @import("std");
const mem = @import("memdraw.zig");
const draw = @import("draw.zig");
const Str = []const u8;
const Alloc = std.mem.Allocator;
pub const Subfont = struct {
    bits: mem.Image,
    height: ?i32 = null,
    ascent: i32,
    table: Str,
    pub const Header = struct {
        table_size: usize,
        height: i32,
        ascent: i32,

        pub fn read(in: *std.Io.Reader) !Header {
            var buf: [36]u8 = undefined;
            try in.readSliceAll(&buf);
            const number = @import("strtol.zig").atoi;
            const n = number(&buf);
            if (n < 0 or n > 65536) return error.BadSubfont;
            return .{ .table_size = @intCast((n + 1) * 6), .height = number(buf[12..]), .ascent = number(buf[24..]) };
        }
    };

    // allocsubfont checks the supplied height before storing the two byte fields.
    pub fn metrics(height: i32, ascent: i32) !struct { height: u8, ascent: i8 } {
        if (height == 0) return error.BadSubfont;
        return .{ .height = @truncate(@as(u32, @bitCast(height))), .ascent = @truncate(ascent) };
    }

    pub fn load(a: Alloc, bytes: Str) !Subfont {
        var r = std.Io.Reader.fixed(bytes);
        var bits = try mem.readmemimage(a, &r);
        errdefer bits.deinit();
        const header = try Header.read(&r);
        const table = try r.take(header.table_size);
        const m = try metrics(header.height, header.ascent);
        return .{ .bits = bits, .height = m.height, .ascent = m.ascent, .table = table };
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
    shared: ?*Font.Shared = null,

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
    offset: i32,
    path: Str,
    resolved: ?Str = null,
    scaled_name: ?Str = null,
    sub: ?Subfont = null,
    shared: ?*Font.Shared = null,
    age: u16 = 0,
};
pub const Font = struct {
    arena: std.heap.ArenaAllocator,
    io: Io,
    height: i32,
    ascent: i32,
    ranges: []Range,
    subfont_depth: u8 = 8,
    subfonts: []?*Range = &.{},
    scale: i32 = 1,
    pcf: ?@import("pcf.zig") = null,
    outline: ?*const @import("ttf.zig") = null,
    generated: ?*@import("fontsrv.zig").Generator = null,
    catalogue_arena: ?*std.heap.ArenaAllocator = null,
    service: Service = .installed,

    const Service = union(enum) { installed, disabled, root: Str };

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
    pub const FontScale = struct { scale: i32, base: Str };

    /// libdraw parsefontscale accepts only decimal digits immediately
    /// followed by '*'. Other prefixes belong to the filename.
    pub fn parseFontScale(name: Str) FontScale {
        const plain = FontScale{ .scale = 1, .base = name };
        const parts = std.mem.cutScalar(u8, name, '*') orelse return plain;
        for (parts[0]) |c| if (!std.ascii.isDigit(c)) return plain;
        const scale = std.fmt.parseInt(i32, parts[0], 10) catch return plain;
        if (scale <= 0) return plain;
        return .{ .scale = scale, .base = parts[1] };
    }

    /// Standalone users keep the low-DPI face if its alternate cannot open.
    pub fn openDpiAt(io: Io, gpa: Alloc, root: Str, spec: Str, high: bool) !Font {
        if (high) {
            if (openHiDpiAt(io, gpa, root, spec)) |font| return font else |err| switch (err) {
                error.OutOfMemory => return err,
                else => {},
            }
        }
        const low = if (std.mem.cutScalar(u8, spec, ',')) |names| names[0] else spec;
        const parsed = parseFontScale(low);
        return openScaled(io, gpa, root, parsed.base, parsed.scale);
    }

    /// A Display already owns the low-DPI face and keeps its cache on failure.
    pub fn openHiDpiAt(io: Io, gpa: Alloc, root: Str, spec: Str) !Font {
        if (std.mem.cutScalar(u8, spec, ',')) |names| {
            const high = parseFontScale(names[1]);
            return openScaled(io, gpa, root, high.base, high.scale);
        }
        const parsed = parseFontScale(spec);
        if (parsed.scale > std.math.maxInt(i16)) return error.BadFont;
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        if (std.mem.startsWith(u8, spec, "/mnt/font/")) {
            const rest = std.mem.cutScalar(u8, spec[10..], '/') orelse return error.BadFont;
            var n: usize = 0;
            // hidpiname doubles the decimal size before fontsrv packs the
            // request into a qid. A leading sign instead selects pixel scaling.
            var size: i32 = 0;
            while (n < rest[1].len and std.ascii.isDigit(rest[1][n])) : (n += 1)
                size = size *% 10 +% (rest[1][n] - '0');
            if (n != 0) {
                const path = try std.fmt.bufPrint(&buf, "/mnt/font/{s}/{d}{s}", .{ rest[0], size *% 2, rest[1][n..] });
                return openBase(io, gpa, root, path);
            }
        }
        // hidpiname prepends a scale to the stored name. Only the new
        // prefix is stripped, so an existing prefix is literal filename text.
        // openfont1 rewrites /lib/font/bit paths and drops a unit scale.
        var path = spec;
        if (parsed.base.len != spec.len and std.mem.startsWith(u8, parsed.base, "/lib/font/bit/")) {
            path = if (parsed.scale == 1) parsed.base else try std.fmt.bufPrint(&buf, "{d}*{s}/font/{s}", .{ parsed.scale, root, parsed.base[14..] });
        }
        return openScaled(io, gpa, root, path, parsed.scale * 2);
    }

    fn openScaled(io: Io, gpa: Alloc, root: Str, path: Str, factor: i32) !Font {
        if (factor > std.math.maxInt(i16)) return error.BadFont;
        var f = try openBase(io, gpa, root, path);
        errdefer f.deinit();
        // Font metrics are signed shorts in libdraw. Reject unrepresentable
        // dimensions before they can wrap into an invalid drawing size.
        f.height = std.math.cast(i16, @as(i64, f.height) * factor) orelse return error.BadFont;
        f.ascent = std.math.cast(i16, @as(i64, f.ascent) * factor) orelse return error.BadFont;
        f.scale = factor;
        for (f.ranges) |r| {
            if (std.mem.startsWith(u8, r.path, "/mnt/font/")) {
                f.service = .{ .root = try f.arena.allocator().dupe(u8, root) };
                break;
            }
        }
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
            const ranges = try a.alloc(Range, generator.blocks().len);
            for (ranges, generator.blocks()) |*r, lo| r.* = .{ .low = lo, .high = lo + 31, .offset = 0, .path = "" };
            return .{ .arena = arena, .io = io, .height = generator.height(), .ascent = generator.ascent(), .ranges = ranges, .generated = generator, .catalogue_arena = backing };
        }
        // libdraw/defont.h names the embedded bitmap in a descriptor.
        // Resolve it lazily through the same cache as a file-backed range.
        if (std.mem.eql(u8, path, "*default*")) return buildFont(io, gpa, "15 13\n0 255\t*default*\n", path);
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
        return parseDescriptor(io, &arena, descriptor, path);
    }

    /// Build a bitmap font from a descriptor in memory. Relative subfont
    /// names are resolved against the directory of path, as in openfont.
    pub fn buildFont(io: Io, gpa: Alloc, descriptor: Str, path: Str) !Font {
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        // buildfont keeps the supplied header metrics. subfontname still
        // strips a scale prefix when locating and scaling the glyphs.
        const parsed = parseFontScale(path);
        if (parsed.scale > std.math.maxInt(i16)) return error.BadFont;
        var font = try parseDescriptor(io, &arena, try arena.allocator().dupe(u8, descriptor), parsed.base);
        font.scale = parsed.scale;
        return font;
    }

    const separators = " \t\r\n";

    fn nextNumber(rest: *Str) u64 {
        const field = @import("strtol.zig").number(rest.*, true);
        rest.* = std.mem.trimStart(u8, field.rest, separators);
        return field.value;
    }

    fn endpoint(rest: *Str) !u21 {
        if (rest.len == 0 or !std.ascii.isDigit(rest.*[0])) return error.BadFont;
        const value = nextNumber(rest);
        if (value > @import("utf.zig").Runemax) return error.BadFont;
        return @intCast(value);
    }

    fn parseDescriptor(io: Io, arena: *std.heap.ArenaAllocator, descriptor: Str, path: Str) !Font {
        const a = arena.allocator();
        var rest = std.mem.sliceTo(descriptor, 0);
        // Windows editors can add a UTF-8 BOM and CRLF to bitmap descriptors.
        if (std.mem.startsWith(u8, rest, "\xef\xbb\xbf")) rest = rest[3..];
        // buildfont assigns the header to signed shorts before validating it.
        const height: i16 = @bitCast(@as(u16, @truncate(nextNumber(&rest))));
        const ascent: i16 = @bitCast(@as(u16, @truncate(nextNumber(&rest))));
        if (height <= 0 or ascent <= 0) return error.BadFont;
        var ranges: std.ArrayList(Range) = .empty;
        while (rest.len != 0) {
            const low = try endpoint(&rest);
            const high = try endpoint(&rest);
            if (high < low or rest.len == 0) return error.BadFont;

            // A numeric prefix of a filename (e.g. 9x15.0000) is not an offset.
            const field = @import("strtol.zig").number(rest, true);
            var offset: i32 = 0;
            if (field.rest.len < rest.len and field.rest.len != 0 and std.mem.findScalar(u8, separators, field.rest[0]) != null) {
                offset = @bitCast(@as(u32, @truncate(field.value)));
                rest = std.mem.trimStart(u8, field.rest, separators);
            }
            const end = std.mem.findAny(u8, rest, separators) orelse rest.len;
            const filename = rest[0..end];
            rest = std.mem.trimStart(u8, rest[end..], separators);
            const subpath = try subfontPath(a, filename, path);
            try ranges.append(a, .{ .low = low, .high = high, .offset = offset, .path = subpath });
        }
        if (ranges.items.len == 0) return error.BadFont;
        return .{ .arena = arena.*, .io = io, .height = height, .ascent = ascent, .ranges = ranges.items };
    }
    pub fn deinit(f: *Font) void {
        for (f.ranges) |r| if (r.shared) |shared| shared.release();
        if (f.catalogue_arena) |backing| backing.deinit();
        f.arena.deinit();
        f.* = undefined;
    }
    /// Open a packed subfont as a font whose rune numbers start at zero.
    /// A path without a depth suffix selects the deepest available file.
    pub fn openSubfont(io: Io, gpa: Alloc, path: Str) !Font {
        var font = Font{ .io = io, .arena = std.heap.ArenaAllocator.init(gpa), .height = 0, .ascent = 0, .ranges = &.{} };
        errdefer font.deinit();
        var buf: [std.fs.max_path_bytes + 2]u8 = undefined;
        const file = try font.resolve(path, &buf);
        try font.initSubfont(try readFile(io, font.service, &font.arena, file), 0);
        return font;
    }
    pub fn embedded(io: Io, gpa: Alloc, comptime bytes: Str) !Font {
        var font = Font{ .io = io, .arena = std.heap.ArenaAllocator.init(gpa), .height = 0, .ascent = 0, .ranges = &.{} };
        errdefer font.deinit();
        try font.initSubfont(try Subfont.load(font.arena.allocator(), bytes), 0);
        return font;
    }
    /// Borrow a single packed subfont. Its pixels and metrics must outlive
    /// this font. Like mkfont, the first glyph corresponds to min.
    pub fn fromSubfont(io: Io, gpa: Alloc, sub: Subfont, min: u21) !Font {
        var font = Font{ .io = io, .arena = .init(gpa), .height = 0, .ascent = 0, .ranges = &.{} };
        errdefer font.deinit();
        try font.initSubfont(sub, min);
        return font;
    }
    fn initSubfont(font: *Font, sub: Subfont, min: u21) !void {
        if (sub.table.len < 12 or sub.table.len % 6 != 0) return error.BadSubfont;
        const last = sub.table.len / 6 - 2;
        if (last > std.math.maxInt(u21) - min) return error.BadSubfont;
        font.ranges = try font.arena.allocator().alloc(Range, 1);
        font.height = sub.height orelse draw.Dy(sub.bits.r);
        font.ascent = sub.ascent;
        font.ranges[0] = .{ .low = min, .high = min + @as(u21, @intCast(last)), .offset = 0, .path = "", .sub = sub };
    }
    fn subfontPath(a: Alloc, name: Str, base: Str) !Str {
        if (std.mem.eql(u8, name, "*default*") or std.fs.path.isAbsolute(name)) return name;
        // Keep the descriptor directory spelling as part of the cache key.
        const separators_path = if (@import("builtin").os.tag == .windows) "/\\" else "/";
        const prefix = if (std.mem.findLastAny(u8, base, separators_path)) |i| base[0 .. i + 1] else "./";
        return std.mem.concat(a, u8, &.{ prefix, name });
    }

    /// Resolve a libdraw subfontname without opening a font. The caller
    /// owns the returned name, including any canonical scale prefix.
    pub fn subfontName(io: Io, a: Alloc, name: Str, descriptor: Str, max_depth: i32) !?[]u8 {
        const parsed = parseFontScale(descriptor);
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        const path = try subfontPath(scratch.allocator(), name, parsed.base);
        var buf: [std.fs.max_path_bytes + 2]u8 = undefined;
        const file = resolveAt(io, path, &buf, max_depth, true) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        if (parsed.scale > 1) return try std.fmt.allocPrint(a, "{d}*{s}", .{ parsed.scale, file });
        return try a.dupe(u8, file);
    }

    fn resolve(f: *Font, path: Str, buf: []u8) !Str {
        return resolveAt(f.io, path, buf, f.subfont_depth, f.service != .disabled);
    }

    fn resolveAt(io: Io, path: Str, buf: []u8, max_depth: i32, service: bool) !Str {
        if (std.mem.eql(u8, path, "*default*")) return path;
        // libdraw/subfontname.c tries the highest usable log-depth
        // suffix first. An unsuffixed subfont is the final fallback.
        for ([_]Str{ ".3", ".2", ".1", ".0", "" }, [_]u8{ 8, 4, 2, 1, 0 }) |suffix, depth| {
            if (depth != 0 and depth > max_depth) continue;
            const file = try std.fmt.bufPrint(buf, "{s}{s}", .{ path, suffix });
            Io.Dir.cwd().access(io, file, .{ .read = true }) catch |err| switch (err) {
                error.FileNotFound, error.AccessDenied => continue,
                else => return err,
            };
            return file;
        }
        if (service and std.mem.startsWith(u8, path, "/mnt/font/")) return path;
        return error.FileNotFound;
    }

    fn readFile(io: Io, service: Service, arena: *std.heap.ArenaAllocator, file: Str) !Subfont {
        const a = arena.allocator();
        if (std.mem.eql(u8, file, "*default*")) return Subfont.load(a, @embedFile("font/lucm/latin1.9"));
        const bytes = Io.Dir.cwd().readFileAlloc(io, file, a, .limited(1 << 25)) catch |err| {
            if (!std.mem.startsWith(u8, file, "/mnt/font/") or
                (err != error.FileNotFound and err != error.AccessDenied)) return err;
            // _getsubfont tries the file before invoking fontsrv. Keep only
            // the packed subfont in the caller's (possibly shared) arena.
            var scratch = std.heap.ArenaAllocator.init(arena.child_allocator);
            defer scratch.deinit();
            const temp = scratch.allocator();
            const root = switch (service) {
                .disabled => return err,
                .root => |root| root,
                .installed => std.fs.path.dirname(try std.process.executableDirPathAlloc(io, temp)) orelse ".",
            };
            return @import("fontsrv.zig").Generator.readSubfont(io, temp, a, root, file[10..]);
        };
        return Subfont.load(a, bytes);
    }

    // Each loaded range owns a reference. Replacing the display's last
    // cached name preserves the bitmap while any range still uses it.
    pub const Shared = struct {
        arena: std.heap.ArenaAllocator,
        refs: usize = 1,
        path: Str,
        scale: i32,
        sub: Subfont,
        cache: ?*SubfontCache,
        // Display clients may attach the corresponding server-side image.
        remote: ?struct { ptr: *anyopaque, release: *const fn (*anyopaque) void } = null,

        pub fn open(io: Io, a: Alloc, name: Str) !*Shared {
            const parsed = parseFontScale(name);
            if (parsed.scale > std.math.maxInt(i16)) return error.BadFont;
            return load(io, a, .installed, name, parsed.base, parsed.scale);
        }

        fn load(io: Io, a: Alloc, service: Service, key: Str, file: Str, scale: i32) !*Shared {
            const next = try a.create(Shared);
            errdefer a.destroy(next);
            next.* = .{ .arena = .init(a), .path = undefined, .sub = undefined, .scale = scale, .cache = null };
            errdefer next.arena.deinit();
            next.path = try next.arena.allocator().dupe(u8, key);
            next.sub = readFile(io, service, &next.arena, file) catch |err| switch (err) {
                error.OutOfMemory, error.Canceled => return err,
                else => {
                    // _fontpipe can close without returning an error string.
                    // A failed walk never supplied a subfont to read.
                    if (err == error.FileNotFound or err == error.NotDir or err == error.AccessDenied) {
                        const reason = if (std.mem.startsWith(u8, file, "/mnt/font/")) "" else @errorName(err);
                        std.debug.print("getsubfont: can't open {s}: {s}\n", .{ file, reason });
                    } else std.debug.print("getsubfont: can't read {s}: {s}\n", .{ key, @errorName(err) });
                    return error.UnreadableSubfont;
                },
            };
            return next;
        }

        pub fn release(shared: *Shared) void {
            shared.refs -= 1;
            if (shared.refs != 0) return;
            if (shared.cache) |cache| cache.clear();
            if (shared.remote) |remote| remote.release(remote.ptr);
            const a = shared.arena.child_allocator;
            shared.arena.deinit();
            a.destroy(shared);
        }
    };

    pub const SubfontCache = struct {
        a: Alloc,
        last: ?*Shared = null,
        loaded: bool = false,
        retained: bool = false,
        on_attach: ?*const fn (*SubfontCache, *Shared, i32) anyerror!void = null,

        // _string keeps the last _getsubfont reference. _stringnwidth
        // drops it after measuring. Only the current file can be reused.
        pub fn retainLast(cache: *SubfontCache) void {
            const last = cache.last orelse return;
            if (cache.retained) return;
            last.refs += 1;
            cache.retained = true;
        }

        pub fn install(cache: *SubfontCache, shared: *Shared) void {
            cache.clear();
            shared.cache = cache;
            cache.last = shared;
        }

        pub fn clear(cache: *SubfontCache) void {
            const last = cache.last orelse return;
            last.cache = null;
            cache.last = null;
            if (cache.retained) last.release();
            cache.retained = false;
        }
    };

    fn read(f: *Font, range: *Range, cache: ?*SubfontCache, missing: ?*?Str) !Subfont {
        // cf2subfont remembers the first resolved name, even if loading
        // the bitmap fails. An unsuccessful name lookup can be retried.
        const file = range.resolved orelse blk: {
            var buf: [std.fs.max_path_bytes + 2]u8 = undefined;
            const name = try f.resolve(range.path, &buf);
            range.resolved = if (std.mem.eql(u8, name, range.path)) range.path else try f.arena.allocator().dupe(u8, name);
            break :blk range.resolved.?;
        };
        const c = cache orelse return readFile(f.io, f.service, &f.arena, file);
        // subfontname includes the canonical scale prefix in the cache
        // key, even when openfont received leading zeroes.
        if (f.scale != 1 and range.scaled_name == null)
            range.scaled_name = try std.fmt.allocPrint(f.arena.allocator(), "{d}*{s}", .{ f.scale, file });
        const key = range.scaled_name orelse file;
        if (c.last) |last| {
            if (std.mem.eql(u8, last.path, key)) {
                last.refs += 1;
                range.shared = last;
                return last.sub;
            }
        }
        if (missing) |request| {
            request.* = key;
            return error.SubfontNeeded;
        }
        const next = try Shared.load(f.io, c.a, f.service, key, file, f.scale);
        c.install(next);
        c.loaded = true;
        range.shared = next;
        return next.sub;
    }

    pub fn cachedGlyph(f: *Font, rune: u21, cache: *SubfontCache) !?Glyph {
        return f.cachedGlyphAt(rune, cache, 1);
    }

    pub fn cachedGlyphAt(f: *Font, rune: u21, cache: *SubfontCache, age: u16) !?Glyph {
        return f.cacheLookup(rune, cache, age, null);
    }

    pub fn cacheLookup(f: *Font, rune: u21, cache: *SubfontCache, age: u16, missing: ?*?Str) !?Glyph {
        cache.loaded = false;
        return f.lookup(rune, true, cache, age, missing);
    }

    const subfont_age = 10000;

    fn evict(slot: *?*Range) void {
        const r = slot.*.?;
        r.shared.?.release();
        r.shared = null;
        r.sub = null;
        r.age = 0;
        slot.* = null;
    }

    // loadchar chooses a slot before trying the new name. Even a failed
    // lookup can evict an old bitmap or grow the cache.
    fn subfontSlot(f: *Font, age: u16) !*?*Range {
        const a = f.arena.allocator();
        if (f.subfonts.len == 0) {
            f.subfonts = try a.alloc(?*Range, 2);
            @memset(f.subfonts, null);
        }
        var oldest = &f.subfonts[0];
        for (f.subfonts) |*slot| {
            const r = slot.* orelse return slot;
            if (r.age < oldest.*.?.age) oldest = slot;
        }
        // MAXSUBF is checked before growing by DSUBF, so 50 grows to 54.
        const n = f.subfonts.len;
        if (n <= 50 and age -| oldest.*.?.age <= subfont_age) {
            if (a.realloc(f.subfonts, n + 4)) |grown| {
                f.subfonts = grown;
                @memset(grown[n..], null);
                return &grown[n];
            } else |_| {} // libdraw reuses the oldest slot if growth fails.
        }
        evict(oldest);
        return oldest;
    }

    // agefont releases old named subfonts independently of uploaded glyphs.
    // Keep the resolved name so a later glyph miss reloads the same file.
    pub fn renormalizeSubfonts(f: *Font) void {
        for (f.subfonts) |*slot| {
            const r = slot.* orelse continue;
            if (r.age < subfont_age) {
                evict(slot);
            } else {
                r.age = (r.age >> 2) + 1;
            }
        }
    }

    pub fn glyph(f: *Font, rune: u21) !?Glyph {
        return f.lookup(rune, true, null, 0, null);
    }
    pub fn glyphExact(f: *Font, rune: u21) !?Glyph {
        return f.lookup(rune, false, null, 0, null);
    }
    fn lookup(f: *Font, rune: u21, comptime fallback: bool, cache: ?*SubfontCache, age: u16, missing: ?*?Str) !?Glyph {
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
                else blk: {
                    const slot = if (cache != null) try f.subfontSlot(age) else null;
                    const sub = f.read(r, cache, missing) catch |err| switch (err) {
                        error.FileNotFound => break,
                        else => return err,
                    };
                    if (slot) |s| {
                        const shared = r.shared.?;
                        errdefer {
                            r.shared = null;
                            shared.release();
                        }
                        if (cache.?.on_attach) |attach| try attach(cache.?, shared, f.ascent);
                        s.* = r;
                        break :blk shared.sub;
                    }
                    break :blk sub;
                };
                if (cache) |c| {
                    if (r.shared == null) {
                        c.clear();
                        c.loaded = true;
                    }
                }
            }
            if (cache != null and r.shared != null) r.age = age;
            // A lookup can materialize a scaled display subfont after
            // this range has already cached its initial local bitmap.
            const sf = if (r.shared) |shared| &shared.sub else &r.sub.?;
            const index = std.math.cast(usize, @as(i64, rune - r.low) + r.offset) orelse break;
            if (index + 1 >= sf.table.len / 6 or sf.table[6 * index + 5] == 0) {
                // TryPJW tests the translated index here. Index zero
                // already denotes the missing-character slot.
                if (index == 0) return null;
                break;
            }
            const ch = sf.table[6 * index ..];
            const rect = draw.Rect(std.mem.readInt(u16, ch[0..2], .little), ch[2], std.mem.readInt(u16, ch[6..8], .little), ch[3]);
            if (!draw.rectinrect(rect, sf.bits.r)) return error.BadSubfont;
            // A manually installed subfont already contains its final pixels.
            const scale = if (r.shared) |shared| shared.scale else f.scale;
            const baseline = std.math.cast(i32, f.ascent - @as(i64, sf.ascent) * scale) orelse return error.BadSubfont;
            return .{ .image = sf.bits, .shared = r.shared, .rect = rect, .bearing = @as(i32, @as(i8, @bitCast(ch[4]))) * scale, .advance = @as(i32, ch[5]) * scale, .baseline = baseline, .scale = scale };
        }
        if (fallback and rune != 0) return f.lookup(0, false, cache, age, missing);
        return null;
    }
    pub fn runeWidth(f: *Font, rune: u21) !i32 {
        return if (try f.glyph(rune)) |g| g.advance else 0;
    }
    // _stringnwidth subtracts the number of cache slots emitted by
    // cachechars. Missing runes consume input but no slot unless they
    // resolve to the font's fallback character.
    fn measureWidth(f: *Font, comptime T: type, text: []const T, limit: usize) !i32 {
        var width: i32 = 0;
        var rest = text;
        var remaining = limit;
        while (remaining != 0 and rest.len != 0 and rest[0] != 0) {
            const rune: @import("utf.zig").Rune = if (T == u8)
                @import("utf.zig").decode(rest).?
            else
                .{ .value = rest[0], .width = 1 };
            rest = rest[rune.width..];
            const glyph_info = try f.glyph(rune.value) orelse continue;
            width = try std.math.add(i32, width, glyph_info.advance);
            remaining -= 1;
        }
        return width;
    }
    pub fn stringNWidth(f: *Font, s: Str, limit: usize) !i32 {
        return f.measureWidth(u8, s, limit);
    }
    pub fn runeStringNWidth(f: *Font, runes: []const u21, limit: usize) !i32 {
        return f.measureWidth(u21, runes, limit);
    }
    pub fn stringWidth(f: *Font, s: Str) !i32 {
        return f.stringNWidth(s, 1 << 24);
    }
    pub fn runeStringWidth(f: *Font, runes: []const u21) !i32 {
        return f.runeStringNWidth(runes, 1 << 24);
    }
    pub fn stringSize(f: *Font, s: Str) !draw.Point {
        return draw.Pt(try f.stringWidth(s), f.height);
    }
    pub fn runeStringSize(f: *Font, runes: []const u21) !draw.Point {
        return draw.Pt(try f.runeStringWidth(runes), f.height);
    }
};

test "mkfont remaps one subfont and keeps it across age rollover" {
    const t = std.testing;
    var sub = try Subfont.load(t.allocator, @embedFile("font/lucm/latin1.9"));
    defer sub.bits.deinit();
    try t.expectError(error.BadSubfont, Font.fromSubfont(t.io, t.allocator, sub, std.math.maxInt(u21)));
    var f = try Font.fromSubfont(t.io, t.allocator, sub, 0x100);
    defer f.deinit();
    try t.expectEqual(0, try f.runeWidth('A'));
    try t.expectEqual(9, try f.runeWidth(0x141));
    try t.expectEqual(9, try f.runeWidth(0x1ff));
    try t.expectEqual(0, try f.runeWidth(0x200));
    f.renormalizeSubfonts();
    try t.expectEqual(9, try f.runeWidth(0x167));
}

test "buildfont reads base-zero fields across lines and bounds rune ranges" {
    const t = std.testing;
    var f = try Font.buildFont(t.io, t.allocator, "010\n0x9\t0101 0x42 -01\n9x15.0000 67 0x10ffff 123.1\n\x00ignored", "probe.font");
    defer f.deinit();
    try t.expectEqual(8, f.height);
    try t.expectEqual(9, f.ascent);
    try t.expectEqual(2, f.ranges.len);
    try t.expectEqual(65, f.ranges[0].low);
    try t.expectEqual(66, f.ranges[0].high);
    try t.expectEqual(-1, f.ranges[0].offset);
    try t.expectEqualStrings("9x15.0000", std.fs.path.basename(f.ranges[0].path));
    try t.expectEqual(0x10ffff, f.ranges[1].high);
    try t.expectEqual(0, f.ranges[1].offset);
    try t.expectEqualStrings("123.1", std.fs.path.basename(f.ranges[1].path));

    for ([_]Str{ "8 0 0 1 a", "32768 1 0 1 a", "8 7", "8 7 0 1\n", "8 7 1 0 a", "8 7 +1 2 a", "8 7 0 0x110000 a", "8 7 #comment\n0 1 a" }) |bad|
        try t.expectError(error.BadFont, Font.buildFont(t.io, t.allocator, bad, "probe.font"));
}

test "default font shares its lazy cache entry with a matching descriptor" {
    const t = std.testing;
    var cache = Font.SubfontCache{ .a = t.allocator };
    defer cache.clear();
    var other = try Font.buildFont(t.io, t.allocator, "30 26\n0 255 *default*\n", "2*virtual.font");
    defer other.deinit();
    {
        var f = try Font.openAt(t.io, t.allocator, "src", "02**default*");
        defer f.deinit();
        try t.expect(f.ranges[0].sub == null);
        const a = (try f.cachedGlyph('A', &cache)).?;
        try t.expect(cache.loaded);
        try t.expectEqualStrings("2**default*", cache.last.?.path);
        const b = (try other.cachedGlyph('B', &cache)).?;
        try t.expect(!cache.loaded);
        try t.expect(a.image.data.ptr == b.image.data.ptr);
    }
    try t.expectEqual(18, try other.runeWidth('C'));
}

test "local descriptors can mix mounted font service paths and default glyphs" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "mixed.font", .data = "30 22\n65 66 1 /mnt/font/Fixed/30a/x000040.bit\n67 67 67 *default*\n" });
    const path = try std.fs.path.join(t.allocator, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path, "mixed.font" });
    defer t.allocator.free(path);
    var cache = Font.SubfontCache{ .a = t.allocator };
    defer cache.clear();
    var other = try Font.openAt(t.io, t.allocator, "src", path);
    defer other.deinit();
    {
        var root = "src".*;
        var f = try Font.openAt(t.io, t.allocator, &root, path);
        defer f.deinit();
        @memset(&root, 'X');
        const a = (try f.cachedGlyph('A', &cache)).?;
        try t.expectEqual(draw.GREY8, a.image.chan);
        try t.expectEqual(18, a.advance);
        const b = (try other.cachedGlyph('B', &cache)).?;
        try t.expectEqual(a.image.data.ptr, b.image.data.ptr);
    }
    try t.expectEqual(45, try other.stringWidth("ABC"));
}

test "subfont lookup remembers only successfully resolved paths" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fs.path.join(t.allocator, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path, "retry.font" });
    defer t.allocator.free(path);
    var f = try Font.buildFont(t.io, t.allocator, "15 13\n65 65 65 retry\n66 66 66 retry\n", path);
    defer f.deinit();
    try t.expectEqual(0, try f.runeWidth('B'));
    try tmp.dir.writeFile(t.io, .{ .sub_path = "retry.3", .data = "bad" });
    try t.expectError(error.EndOfStream, f.runeWidth('A'));
    try tmp.dir.deleteFile(t.io, "retry.3");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "retry.0", .data = @embedFile("font/fixed/4x6.0000") });
    try t.expectEqual(4, try f.runeWidth('B'));
    try t.expectEqual(0, try f.runeWidth('A'));
    try tmp.dir.writeFile(t.io, .{ .sub_path = "retry.3", .data = @embedFile("font/fixed/8x13.0000") });
    try t.expectEqual(8, try f.runeWidth('A'));
}

test "loadchar evicts the oldest slot before trying a missing subfont" {
    const t = std.testing;
    var cache = Font.SubfontCache{ .a = t.allocator };
    defer cache.clear();
    var f = try Font.buildFont(t.io, t.allocator, "15 13 65 65 65 latin1.9 66 66 66 latin1.9 67 67 absent 0 0 70 latin1.9", "src/font/lucm/test.font");
    defer f.deinit();
    _ = try f.cachedGlyphAt('B', &cache, 1);
    _ = try f.cachedGlyphAt('A', &cache, 2);
    const replacement = (try f.cachedGlyphAt('C', &cache, 10002)).?;
    try t.expectEqual(9, replacement.advance);
    try t.expectEqual(2, f.subfonts.len);
    try t.expectEqual(0, f.subfonts[0].?.low);
    try t.expect(f.ranges[1].sub == null);
    try t.expectEqual(2, cache.last.?.refs);
}

test "agefont drops stale subfont references without evicting a newer peer" {
    const t = std.testing;
    var cache = Font.SubfontCache{ .a = t.allocator };
    defer cache.clear();
    var f = try Font.buildFont(t.io, t.allocator, "15 13 65 65 65 latin1.9 66 66 66 latin1.9", "src/font/lucm/test.font");
    defer f.deinit();
    _ = try f.cachedGlyphAt('A', &cache, 9999);
    _ = try f.cachedGlyphAt('B', &cache, 10000);
    try t.expectEqual(2, cache.last.?.refs);
    f.renormalizeSubfonts();
    try t.expectEqual(1, cache.last.?.refs);
    try t.expect(f.ranges[0].sub == null);
    try t.expectEqual(2501, f.ranges[1].age);
    _ = try f.cachedGlyphAt('A', &cache, 65535);
    try t.expect(!cache.loaded);
    f.renormalizeSubfonts();
    try t.expectEqual(16384, f.ranges[0].age);
    try t.expect(f.ranges[1].sub == null);
    f.renormalizeSubfonts();
    f.renormalizeSubfonts();
    try t.expect(cache.last == null);
    _ = try f.cachedGlyphAt('B', &cache, 16385);
    try t.expect(cache.loaded);
}

test "shared named subfont survives either font closing first" {
    const t = std.testing;
    const path = "src/font/lucm/latin1.9.font";
    var cache = Font.SubfontCache{ .a = t.allocator };
    defer cache.clear();
    for ([_]usize{ 0, 1 }) |first| {
        var fonts: [2]Font = undefined;
        for (&fonts) |*font| font.* = try Font.openLocal(t.io, t.allocator, path);
        const a = (try fonts[0].cachedGlyph('A', &cache)).?;
        try t.expect(cache.loaded);
        const b = (try fonts[1].cachedGlyph('B', &cache)).?;
        try t.expect(!cache.loaded);
        try t.expect(a.image.data.ptr == b.image.data.ptr);
        fonts[first].deinit();
        try t.expect(cache.last != null);
        try t.expectEqual(9, try fonts[1 - first].runeWidth('B'));
        fonts[1 - first].deinit();
        try t.expect(cache.last == null);
    }
}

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
    ranges[0].offset = -1;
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
test "parsefontscale takes decimal prefixes and preserves literal filenames" {
    const t = std.testing;
    for ([_]Str{ "+2*face", "1_2*face", "0*face", " 3*face", "42", "*default*", "2147483648*face" }) |name| {
        const parsed = Font.parseFontScale(name);
        try t.expectEqual(1, parsed.scale);
        try t.expectEqualStrings(name, parsed.base);
    }
    const nested = Font.parseFontScale("001*2*face");
    try t.expectEqual(1, nested.scale);
    try t.expectEqualStrings("2*face", nested.base);
    var large = try Font.openAt(t.io, t.allocator, "src", "0256*src/font/lucm/latin1.9.font");
    defer large.deinit();
    try t.expectEqual(256, large.scale);
    try t.expectEqual(15 * 256, large.height);
    try t.expectEqual(13 * 256, large.ascent);
    try t.expectError(error.BadFont, Font.openAt(t.io, t.allocator, "src", "2185**default*"));
    try t.expectError(error.BadFont, Font.openDpiAt(t.io, t.allocator, "src", "2147483647**default*", true));
}

test "high DPI keeps explicit scales when the literal alternate is missing" {
    const t = std.testing;
    const face = "src/font/lucm/latin1.9.font";
    const cases = .{
        .{ "1*" ++ face, 15 },
        .{ "2*" ++ face, 30 },
        .{ "1*/lib/font/bit/lucm/latin1.9.font", 30 },
        .{ "2*/lib/font/bit/lucm/latin1.9.font", 30 },
        .{ "2**default*", 30 },
        .{ "2**default*,3**default*", 45 },
        .{ "2*/mnt/font/Fixed/15/font", 30 },
    };
    inline for (cases) |case| {
        var font = try Font.openDpiAt(t.io, t.allocator, "src", case[0], true);
        defer font.deinit();
        try t.expectEqual(case[1], font.height);
    }
}

test "high DPI doubles the fontsrv path before packing its size and range" {
    const t = std.testing;
    var zero = try Font.openDpiAt(t.io, t.allocator, "src", "/mnt/font/Fixed/128/font", true);
    defer zero.deinit();
    try t.expectEqual(128, zero.height);
    var gray = try Font.openDpiAt(t.io, t.allocator, "src", "/mnt/font/Fixed/129/font", true);
    defer gray.deinit();
    try t.expectEqual(2, gray.height);
    try t.expectEqual(draw.GREY8, (try gray.glyph('A')).?.image.chan);
    var signed = try Font.openDpiAt(t.io, t.allocator, "src", "/mnt/font/Fixed/+12/font", true);
    defer signed.deinit();
    try t.expectEqual(2, signed.scale);
    try t.expectEqual(24, signed.height);

    // 271 doubles to 542, shifting the glyph block by one at size 30.
    var shifted = try Font.openDpiAt(t.io, t.allocator, "src", "/mnt/font/Fixed/271/font", true);
    defer shifted.deinit();
    var normal = try Font.openAt(t.io, t.allocator, "src", "/mnt/font/Fixed/30/font");
    defer normal.deinit();
    const upper = (try shifted.glyph('A')).?;
    const lower = (try normal.glyph('a')).?;
    try t.expectEqualSlices(u8, lower.image.data, upper.image.data);
    try t.expect(!std.mem.eql(u8, (try normal.glyph('A')).?.image.data, upper.image.data));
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

test "packed subfont numeric prefixes and synthetic font dimensions" {
    const t = std.testing;
    const image = "         k1           0           0           8           8 " ++ @as([8]u8, @splat(0));
    const data = image ++ "    010tail   0x10ftail    0377tail " ++ @as([9 * 6]u8, @splat(0));
    try t.expectError(error.EndOfStream, Subfont.load(t.allocator, data[0 .. data.len - 1]));
    var sub = try Subfont.load(t.allocator, data);
    defer sub.bits.deinit();
    var font = try Font.fromSubfont(t.io, t.allocator, sub, 0);
    defer font.deinit();
    try t.expectEqual(15, font.height);
    try t.expectEqual(-1, font.ascent);
    try t.expectEqual(7, font.ranges[0].high);
}

test "font measurement stops at NUL and limits emitted glyphs" {
    // libdraw mkfont and _stringnwidth with and without a PJW fallback.
    // The zero-width entry either falls back or is skipped entirely.
    const t = std.testing;
    var bits = try mem.Image.init(t.allocator, draw.Rect(0, 0, 4, 9), draw.GREY1);
    defer bits.deinit();
    const metrics = [_]u8{
        0, 0, 0, 9, 0, 6,
        1, 0, 0, 9, 0, 4,
        2, 0, 0, 9, 0, 0,
        3, 0, 0, 9, 0, 7,
        4, 0, 0, 0, 0, 0,
    };
    for ([_]struct { u21, Str, []const u21, [6]i32 }{
        .{ 0, "λ\x01\x02\x03\x00\x01", &.{ 'λ', 1, 2, 3, 0, 1 }, .{ 0, 6, 10, 16, 23, 23 } },
        .{ 'A', "λABC\x00A", &.{ 'λ', 'A', 'B', 'C', 0, 'A' }, .{ 0, 4, 11, 11, 11, 11 } },
    }, 0..) |case, i| {
        const min, const s, const runes, const expected = case;
        var f = try Font.fromSubfont(t.io, t.allocator, .{ .bits = bits, .ascent = 7, .table = metrics[i * 6 ..] }, min);
        defer f.deinit();
        for (expected, 0..) |width, limit| {
            try t.expectEqual(width, try f.stringNWidth(s, limit));
            try t.expectEqual(width, try f.runeStringNWidth(runes, limit));
        }
        const size = draw.Pt(expected[5], 9);
        try t.expectEqual(size, try f.stringSize(s));
        try t.expectEqual(size, try f.runeStringSize(runes));
        if (min == 0) try t.expectEqual(12, try f.stringWidth("\xe2\x82"));
    }
}

test "Windows bitmap descriptors keep CR out of subfont names" {
    const t = std.testing;
    var font = try Font.buildFont(t.io, t.allocator, "\xef\xbb\xbf15\t13\r\n0 255 *default*\r\n256 300 2 next.9\r\n", "test.font");
    defer font.deinit();
    try t.expectEqual(9, try font.runeWidth('0'));
    try t.expectEqualStrings("next.9", std.fs.path.basename(font.ranges[1].path));
}
