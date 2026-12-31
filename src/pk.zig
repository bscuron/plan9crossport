// TeX packed bitmap fonts. Packet formats and run lengths follow PKtype
// sections 14–29, https://tug.ctan.org/info/knuth-pdf/other/pktype.pdf
const std = @import("std");
const mem = @import("memdraw.zig");
const Reader = std.Io.Reader;
const Alloc = std.mem.Allocator;
const Str = []const u8;
const Pk = @This();

glyphs: [256]?Glyph = @splat(null),

pub const Glyph = struct {
    width: usize,
    height: usize,
    hoff: i32,
    voff: i32,
    tfm: i32,
    pixels: Str,
    pub fn paint(g: Glyph, im: mem.Image, x: i32, y: i32, color: u8) void {
        const left = @as(i64, x) - g.hoff;
        const top = @as(i64, y) - g.voff;
        for (0..g.height) |row| {
            const j = top + @as(i64, @intCast(row));
            if (j < 0 or j >= im.r.max.y) continue;
            const dst = im.data[@as(usize, @intCast(j)) * im.stride ..];
            for (g.pixels[row * g.width ..][0..g.width], 0..) |ink, col| {
                const i = left + @as(i64, @intCast(col));
                if (ink != 0 and i >= 0 and i < im.r.max.x) dst[@intCast(i)] = color;
            }
        }
    }
};

const Runs = struct {
    bytes: Str,
    index: usize = 0,
    dyn: usize,
    fn nibble(r: *Runs) !usize {
        if (r.index / 2 >= r.bytes.len) return error.TruncatedPk;
        const b = r.bytes[r.index / 2];
        r.index += 1;
        return if (r.index % 2 == 1) b >> 4 else b & 15;
    }
    fn count(r: *Runs, start: usize) !usize {
        if (start >= 14) return error.InvalidRun;
        if (start == 0) {
            var digits: usize = 1;
            var n = try r.nibble();
            while (n == 0) {
                digits += 1;
                if (digits > 6) return error.InvalidRun;
                n = try r.nibble();
            }
            for (0..digits) |_| n = n * 16 + try r.nibble();
            return n - 15 + 16 * (13 - r.dyn) + r.dyn;
        }
        if (start <= r.dyn) return start;
        return (start - r.dyn - 1) * 16 + try r.nibble() + r.dyn + 1;
    }
    fn decode(r: *Runs, pixels: []u8, width: usize, first_black: bool) !void {
        var dark = first_black;
        var out: usize = 0;
        var repeat: usize = 0;
        while (out < pixels.len) {
            var start = try r.nibble();
            if (start >= 14) {
                if (repeat != 0) return error.InvalidRun;
                repeat = if (start == 15) 1 else try r.count(try r.nibble());
                start = try r.nibble();
            }
            var n = try r.count(start);
            while (n > 0) {
                if (out >= pixels.len) return error.InvalidRun;
                const take = @min(width - out % width, n);
                @memset(pixels[out..][0..take], @intFromBool(dark));
                out += take;
                n -= take;
                if (out % width == 0) {
                    if (repeat > (pixels.len - out) / width) return error.InvalidRun;
                    while (repeat > 0) : (repeat -= 1) {
                        @memcpy(pixels[out..][0..width], pixels[out - width .. out]);
                        out += width;
                    }
                }
            }
            dark = !dark;
        }
        if ((r.index + 1) / 2 != r.bytes.len) return error.InvalidRun;
    }
};
fn uint(r: *Reader, n: u8) !u32 {
    var value: u32 = 0;
    for (try r.take(n)) |b| value = value << 8 | b;
    return value;
}
fn signed(r: *Reader, n: u8) !i32 {
    const shift: u5 = @intCast(32 - 8 * n);
    return @as(i32, @bitCast((try uint(r, n)) << shift)) >> shift;
}
fn packet(a: Alloc, data: Str, flag: u8, bytes: u8, budget: *usize) !Glyph {
    var r = Reader.fixed(data);
    const tfm = if (bytes == 4) try signed(&r, 4) else @as(i32, @intCast(try uint(&r, 3)));
    try r.discardAll(if (bytes == 4) 8 else bytes);
    const width: usize = try uint(&r, bytes);
    const height: usize = try uint(&r, bytes);
    const hoff = try signed(&r, bytes);
    const voff = try signed(&r, bytes);
    if (width > 16384 or height > 16384 or width * height > budget.*) return error.PkTooLarge;
    budget.* -= width * height;
    const pixels = try a.alloc(u8, width * height);
    const packed_data = r.buffered();
    if (flag >> 4 == 14) {
        if ((pixels.len + 7) / 8 != packed_data.len) return error.TruncatedPk;
        for (pixels, 0..) |*v, i| v.* = (packed_data[i / 8] >> @intCast(7 - i % 8)) & 1;
    } else {
        var runs = Runs{ .bytes = packed_data, .dyn = flag >> 4 };
        try runs.decode(pixels, width, flag & 8 != 0);
    }
    return .{ .width = width, .height = height, .hoff = hoff, .voff = voff, .tfm = tfm, .pixels = pixels };
}

// All decoded glyphs live in the document arena. Limit their combined
// pixel storage even when a document selects many sizes of the same font.
pub fn load(a: Alloc, data: Str, budget: *usize) !*const Pk {
    var r = Reader.fixed(data);
    if (try r.takeByte() != 247 or try r.takeByte() != 89) return error.InvalidPk;
    try r.discardAll(try r.takeByte());
    try r.discardAll(16);
    if (budget.* < @sizeOf(Pk)) return error.PkTooLarge;
    budget.* -= @sizeOf(Pk);
    const font = try a.create(Pk);
    font.* = .{};
    while (true) {
        const flag = try r.takeByte();
        switch (flag) {
            0...239 => {
                const bytes: u8 = switch (flag & 7) {
                    0...3 => 1,
                    4...6 => 2,
                    else => 4,
                };
                var length = try uint(&r, bytes);
                if (bytes != 4) length |= @as(u32, flag & 3) << @intCast(bytes * 8);
                const code = try uint(&r, if (bytes == 4) 4 else 1);
                const contents = try r.take(length);
                if (code < 256) font.glyphs[code] = try packet(a, contents, flag, bytes, budget);
            },
            240...243 => try r.discardAll(try uint(&r, flag - 239)),
            244 => try r.discardAll(4),
            245 => return font,
            246 => continue,
            else => return error.InvalidPk,
        }
    }
}

test "PK extended and long packets, specials and multi-digit runs" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var budget: usize = 1024 * 1024;
    const data = "\xf7\x59\x00" ++ @as([16]u8, @splat(0)) ++
        "\xf0\x02ab\xf4\x00\x00\x00\x00\xf6" ++
        "\xdc\x00\x0fA\x08\x00\x00\x00\x0c\x00\x07\x00\x02\xff\xfe\x00\x01\x01\x00" ++
        "\xe7\x00\x00\x00\x1d\x00\x00\x00B\xff\xfc\x00\x00" ++ @as([8]u8, @splat(0)) ++
        "\x00\x00\x00\x04\x00\x00\x00\x02\x00\x00\x00\x01\xff\xff\xff\xfc\x33\xf5";
    const font = try load(arena.allocator(), data, &budget);
    const a = font.glyphs['A'].?;
    try t.expectEqual(-2, a.hoff);
    try t.expectEqualSlices(u8, &@as([14]u8, @splat(1)), a.pixels);
    const b = font.glyphs['B'].?;
    try t.expectEqual(-4, b.voff);
    try t.expectEqual(-262144, b.tfm);
    try t.expectEqualSlices(u8, &.{ 0, 0, 1, 1, 0, 0, 1, 1 }, b.pixels);
}

test "PK run lengths cross rows but cannot overrun glyphs or nest repeat markers" {
    const t = std.testing;
    var pixels: [12]u8 = undefined;
    var packed_runs = Runs{ .dyn = 8, .bytes = "\x93" };
    try packed_runs.decode(&pixels, 4, true);
    try t.expectEqualSlices(u8, &@as([12]u8, @splat(1)), &pixels);
    for ([_]Str{ "\x94", "\xff", "\xe3\x40", "\xe0\x10\x40" }) |data| {
        var invalid = Runs{ .dyn = 8, .bytes = data };
        try t.expectError(error.InvalidRun, invalid.decode(&pixels, 4, true));
    }
    var short = Runs{ .dyn = 8, .bytes = "\xe0\x10\x30" };
    try t.expectError(error.TruncatedPk, short.decode(&pixels, 4, true));
}
