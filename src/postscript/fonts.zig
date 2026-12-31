// A troff font maps a glyph to a device code. Each block of device codes
// selects a PostScript font and uses the low byte as the character code.
const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const Alloc = std.mem.Allocator;
fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}
const Code = struct { width: i64, value: u16 };
const Range = struct { first: u16, last: u16, font: usize };
const Font = struct {
    special: bool = false,
    space: i64 = 0,
    codes: std.StringHashMapUnmanaged(Code) = .empty,
    ranges: std.ArrayList(Range) = .empty,

    fn metrics(f: *Font, a: Alloc, data: Str) !void {
        var lines = std.mem.tokenizeScalar(u8, data, '\n');
        var charset = false;
        var code: Code = .{ .width = 0, .value = 0 };
        while (lines.next()) |line| {
            var words = std.mem.tokenizeAny(u8, line, " \t\r");
            const key = words.next() orelse continue;
            if (!charset) {
                if (eq(key, "charset")) charset = true;
                if (eq(key, "special")) f.special = true;
                if (eq(key, "spacewidth")) {
                    f.space = try std.fmt.parseInt(i32, words.next() orelse continue, 10);
                    try f.codes.put(a, " ", .{ .width = f.space, .value = ' ' });
                }
                continue;
            }
            const width = words.next() orelse continue;
            if (!eq(width, "\"")) {
                _ = words.next() orelse continue;
                code = .{ .width = std.fmt.parseInt(i32, width, 10) catch continue, .value = std.fmt.parseInt(u16, words.next() orelse continue, 0) catch continue };
            }
            if (!eq(key, "---")) try f.codes.put(a, key, code);
        }
    }
    pub fn glyph(f: Font, name: Str) ?Glyph {
        const code = f.codes.get(name) orelse return null;
        for (f.ranges.items) |range| if (code.value >= range.first and code.value <= range.last) return .{ .code = code.value, .width = code.width, .font = range.font };
        return null;
    }
};
pub const Glyph = struct { code: u16, width: i64, font: usize };
const PSFont = struct { name: Str, used: bool = false };
pub const Fonts = struct {
    io: Io,
    a: Alloc,
    root: Str,
    names: std.ArrayList(PSFont) = .empty,
    loaded: std.StringHashMapUnmanaged(*Font) = .empty,
    mounted: [11]?Str = @splat(null),
    pub fn init(io: Io, a: Alloc, root: Str) !Fonts {
        var fs: Fonts = .{ .io = io, .a = a, .root = root };
        var lines = std.mem.tokenizeScalar(u8, @embedFile("../troff/font/devutf/DESC"), '\n');
        while (lines.next()) |line| {
            var fields = std.mem.tokenizeAny(u8, line, " \t\r");
            if (!eq(fields.next() orelse continue, "fonts")) continue;
            _ = fields.next();
            for (1..fs.mounted.len) |pos| {
                try fs.mount(pos, fields.next() orelse return error.InvalidDESC);
                _ = try fs.get(pos);
            }
            break;
        }
        return fs;
    }
    fn intern(fs: *Fonts, name: Str) !usize {
        for (fs.names.items, 0..) |item, i| if (eq(name, item.name)) return i;
        try fs.names.append(fs.a, .{ .name = name });
        return fs.names.items.len - 1;
    }
    fn read(fs: *Fonts, path: Str, name: Str) !Str {
        const file = try std.fs.path.join(fs.a, &.{ fs.root, path, name });
        return Io.Dir.cwd().readFileAlloc(fs.io, file, fs.a, .unlimited);
    }
    pub fn mount(fs: *Fonts, pos: usize, name: Str) !void {
        if (pos >= fs.mounted.len or name.len == 0 or std.mem.findAny(u8, name, "/\\:") != null) return error.InvalidFont;
        fs.mounted[pos] = name;
    }
    // ditroff's x font mounts a name. Registration in the trailer follows
    // the order in which those fonts are first selected by f commands.
    pub fn get(fs: *Fonts, pos: usize) !*Font {
        if (pos >= fs.mounted.len) return error.InvalidFont;
        const name = fs.mounted[pos] orelse return error.InvalidFont;
        if (fs.loaded.get(name)) |font| return font;
        const font = try fs.a.create(Font);
        font.* = .{};
        const map = try fs.read("postscript/troff", name);
        var lines = std.mem.tokenizeScalar(u8, map, '\n');
        while (lines.next()) |line| {
            var words = std.mem.tokenizeAny(u8, line, " \t\r");
            const first = std.fmt.parseInt(u16, words.next() orelse continue, 0) catch continue;
            const last = try std.fmt.parseInt(u16, words.next() orelse continue, 0);
            const token = words.next() orelse continue;
            const psname = if (std.fmt.parseInt(i32, token, 0)) |_| words.next() orelse continue else |_| token;
            try font.ranges.append(fs.a, .{ .first = first, .last = last, .font = try fs.intern(psname) });
        }
        const data = fs.read("troff/font/devutf", name) catch |err| blk: {
            // Running from a source checkout uses the same tree under src.
            if (err != error.FileNotFound) return err;
            break :blk try fs.read("src/troff/font/devutf", name);
        };
        try font.metrics(fs.a, data);
        try fs.loaded.put(fs.a, name, font);
        return font;
    }
    pub fn fallback(fs: *Fonts, pos: usize, name: Str) !?Glyph {
        for (1..fs.mounted.len) |i| {
            const idx = (i + pos) % fs.mounted.len;
            if (fs.mounted[idx] == null) continue;
            const f = try fs.get(idx);
            if (f.special) if (f.glyph(name)) |g| return g;
        }
        return (try fs.get(1)).glyph(name);
    }
};
