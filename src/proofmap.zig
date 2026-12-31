// Troff character names and bitmap font prefixes from the proof MAP file.
const std = @import("std");
const Font = @import("font.zig").Font;
const mem = @import("memdraw.zig");
const d = @import("draw.zig");
const word = @import("ditroff.zig").word;
const Alloc = std.mem.Allocator;
const Str = []const u8;
const Io = std.Io;
const Group = struct {
    height: f64 = 0.48,
    codes: std.StringHashMapUnmanaged(u21) = .empty,
};
const Face = struct {
    prefix: Str,
    fallback: Str,
    group: *Group,
};
pub const Book = struct {
    arena: std.heap.ArenaAllocator,
    io: Io,
    root: Str,
    names: std.StringHashMapUnmanaged(Face) = .empty,
    cache: std.StringHashMapUnmanaged(?Font) = .empty,
    special: Str = "S",
    debug: bool = false,
    pub fn open(io: Io, a: Alloc, dir: Str, debug: bool) !Book {
        return openMap(io, a, dir, "MAP", debug);
    }
    pub fn openMap(io: Io, a: Alloc, dir: Str, map_name: Str, debug: bool) !Book {
        var b = Book{ .arena = std.heap.ArenaAllocator.init(a), .io = io, .root = dir, .debug = debug };
        errdefer b.deinit();
        const alloc = b.arena.allocator();
        const path = try std.fs.path.join(alloc, &.{ dir, map_name });
        const data = try Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(16 << 20));
        var lines = std.mem.splitScalar(u8, data, '\n');
        var group: ?*Group = null;
        while (lines.next()) |raw| {
            var rest = raw;
            const op = word(&rest);
            if (op.len == 0 or op[0] == '#') continue;
            if (std.mem.eql(u8, op, "map")) {
                const g = try alloc.create(Group);
                g.* = .{};
                group = g;
                while (lines.next()) |row| {
                    var values = row;
                    const code = word(&values);
                    if (code.len == 0) break;
                    const value = try std.fmt.parseInt(u21, word(&values), 10);
                    try g.codes.put(alloc, code, value);
                }
            } else if (std.mem.eql(u8, op, "xheight")) {
                const g = group orelse return error.InvalidMap;
                var row = lines.next() orelse return error.InvalidMap;
                const h = try std.fmt.parseFloat(f64, word(&row));
                if (!std.math.isFinite(h) or h <= 0) return error.InvalidMap;
                g.height = h;
            } else if (std.mem.eql(u8, op, "troff") or std.mem.eql(u8, op, "special")) {
                const name = word(&rest);
                const prefix = word(&rest);
                if (name.len == 0 or prefix.len == 0) return error.InvalidMap;
                if (op[0] == 's') b.special = name;
                if (!b.names.contains(name)) try b.names.put(alloc, name, .{ .group = group orelse return error.InvalidMap, .prefix = prefix, .fallback = word(&rest) });
            }
        }
        return b;
    }
    pub fn deinit(b: *Book) void {
        var fonts = b.cache.valueIterator();
        while (fonts.next()) |value| if (value.*) |*f| f.deinit();
        b.arena.deinit();
    }
    fn atSize(b: *Book, prefix: Str, size: i32) !?*Font {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = try std.fmt.bufPrint(&buf, "{s}/{s}{d}.font", .{ b.root, prefix, size });
        const alloc = b.arena.allocator();
        const entry = try b.cache.getOrPut(alloc, path);
        if (!entry.found_existing) {
            entry.value_ptr.* = null;
            entry.key_ptr.* = try alloc.dupe(u8, path);
            entry.value_ptr.* = Font.openLocal(b.io, alloc, path) catch |err| switch (err) {
                error.FileNotFound => Font.openSubfont(b.io, alloc, path[0 .. path.len - 5]) catch |e| switch (e) {
                    error.FileNotFound => return null,
                    else => return e,
                },
                else => return err,
            };
            if (b.debug) std.debug.print("proof: using {s}\n", .{path[0 .. path.len - 5]});
        }
        return if (entry.value_ptr.*) |*f| f else null;
    }
    pub fn glyph(b: *Book, image: mem.Image, position: d.Point, name: Str, code: Str, size: i64, mag: f64) !bool {
        if (size <= 0) return false;
        const primary = b.names.get(name);
        const fallback = if (primary) |face| face.fallback else "";
        for ([_]Str{ name, b.special, fallback }) |candidate| {
            const face = b.names.get(candidate) orelse continue;
            const rune = face.group.codes.get(code) orelse continue;
            const wanted: i32 = @intFromFloat(std.math.clamp(@as(f64, @floatFromInt(size)) * mag * face.group.height / 0.72, 4, 256));
            for ([_]Str{ face.prefix, "times/R.", "pelm/" }) |prefix| {
                var i = wanted;
                while (i >= 4) : (i -= 1) {
                    const f = try b.atSize(prefix, i) orelse continue;
                    const g = try f.glyphExact(rune) orelse break;
                    g.render(image, d.Pt(position.x, position.y -| f.ascent), image.r, 0xff);
                    return true;
                }
            }
        }
        return false;
    }
};
test "proof maps troff and special character names to packed font glyphs" {
    const t = std.testing;
    var b = try Book.open(t.io, t.allocator, "src/font", false);
    defer b.deinit();
    const r = b.names.get("R").?;
    try t.expectEqualStrings("times/R.", r.prefix);
    try t.expectEqual(4, r.group.codes.get("fi").?);
    try t.expect(b.names.get(b.special).?.group.codes.get("ua") != null);
    var image = try mem.Image.init(t.allocator, d.Rect(0, 0, 64, 64), d.GREY8);
    defer image.deinit();
    @memset(image.data, 255);
    try t.expect(try b.glyph(image, d.Pt(4, 30), "R", "A", 16, 1));
    try t.expect(std.mem.min(u8, image.data) == 0);
}
