// Translate Jp font runs in ditroff output into PostScript image masks.
const std = @import("std");
const draw = @import("draw.zig");
const Font = @import("font.zig").Font;
const Str = []const u8;
const Writer = std.Io.Writer;

fn mask(font: *Font, alloc: std.mem.Allocator, text: Str, x: i32, y: i32, out: *Writer) !void {
    const width = try font.stringWidth(text);
    if (width == 0) return;
    const r = draw.Rect(0, 0, width, font.height);
    var bits = try @import("memdraw.zig").Image.init(alloc, r, draw.GREY1);
    defer bits.deinit();
    var pen: i32 = 0;
    var rest = text;
    while (@import("utf.zig").decode(rest)) |rune| {
        if (try font.glyph(rune.value)) |g| {
            g.render(bits, draw.Pt(pen, 0), r, 0xffffffff);
            pen += g.advance;
        }
        rest = rest[rune.width..];
    }
    try out.print("x X PS save {d} {d} m\nx X PS currentpoint translate 10 10 scale ptsize dup scale\n", .{ x, y });
    const w = bits.stride * 8;
    try out.print("x X PS {d} {d} true [{d} 0 0 -{d} 0 {d}]\nx X PS {{<{x}>}}\nx X PS imagemask restore\n", .{ w, font.height, w, w, font.height - 2, bits.data });
}

fn token(s: *Str, delimiters: Str) Str {
    const end = std.mem.findAny(u8, s.*, delimiters) orelse s.len;
    const result = s.*[0..end];
    s.* = s.*[end..];
    return result;
}

fn filter(font: *Font, alloc: std.mem.Allocator, input: Str, out: *Writer) !u8 {
    var x: i32 = 0;
    var y: i32 = 0;
    var jp: i32 = -1;
    var current: i32 = 1;
    var s = input;
    while (s.len > 0) {
        const c = s[0];
        s = s[1..];
        switch (c) {
            ' ', '\n', 0, 'w' => try out.writeByte(c),
            '0'...'9' => {
                if (s.len < 2 or !std.ascii.isDigit(s[0])) return error.InvalidMotion;
                x +%= (c - '0') * 10 + (s[0] - '0');
                try out.writeByte(c);
                try out.writeAll(s[0..2]);
                s = s[2..];
            },
            'c' => {
                const rune = @import("utf.zig").decode(s) orelse return error.MissingRune;
                if (rune.value == ' ') {
                    s = s[1..];
                } else if (current == jp) {
                    try mask(font, alloc, token(&s, " \t\n"), x, y, out);
                } else {
                    try out.writeByte('c');
                    try out.writeAll(s[0..rune.width]);
                    s = s[rune.width..];
                }
            },
            'C', 'f' => {
                const value = token(&s, " \t\n");
                if (c == 'f') {
                    current = std.fmt.parseInt(i32, value, 10) catch 0;
                    if (current < 0 or current > 20) current = 1;
                }
                try out.print("{c}{s}", .{ c, value });
            },
            'N', 's', 'p', 'H', 'h', 'V', 'v' => {
                s = std.mem.trimStart(u8, s, " \t");
                var i: usize = if (s.len > 0 and (s[0] == '-' or s[0] == '+')) 1 else 0;
                while (i < s.len and (std.ascii.isDigit(s[i]) or s[i] == '.')) i += 1;
                const value = try std.fmt.parseFloat(f64, s[0..i]);
                if (!(value >= std.math.minInt(i32) and value <= std.math.maxInt(i32))) return error.InvalidMotion;
                const n: i32 = @intFromFloat(value);
                s = s[i..];
                try out.print("{c}{d}", .{ c, n });
                switch (c) {
                    'H' => x = n,
                    'h' => x +%= n,
                    'V' => y = n,
                    'v' => y +%= n,
                    else => {},
                }
            },
            'x', 'D', 'n', '#' => {
                const line = token(&s, "\n");
                try out.print("{c}{s}", .{ c, line });
                if (c != 'x') continue;
                var fields = std.mem.tokenizeAny(u8, line, " \t");
                const op = fields.next() orelse continue;
                if (op[0] != 'f') continue;
                const pos = std.fmt.parseInt(i32, fields.next() orelse continue, 10) catch continue;
                const name = fields.next() orelse continue;
                if (std.mem.startsWith(u8, name, "Jp")) jp = pos else if (jp == pos) {
                    jp = -1;
                }
            },
            else => {
                std.debug.print("mnihongo: unknown input character {o} {c}\n", .{ c, c });
                return 1;
            },
        }
    }
    return 0;
}

pub fn run(io: std.Io, a: std.mem.Allocator, root: ?Str, out: *Writer) !u8 {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const tmp = arena.allocator();
    const base = root orelse std.fs.path.dirname(try std.process.executableDirPathAlloc(io, tmp)) orelse ".";
    var font = try Font.open(io, a, try std.fs.path.join(tmp, &.{ base, "font/pelm/unicode.9x24.font" }));
    defer font.deinit();
    var buf: [8192]u8 = undefined;
    var in = std.Io.File.stdin().readerStreaming(io, &buf);
    return filter(&font, a, try in.interface.allocRemaining(tmp, .unlimited), out);
}
