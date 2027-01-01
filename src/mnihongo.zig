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

const Bio = @import("bio.zig").Biobuf;
const utf = @import("utf.zig");
const atoi = @import("strtol.zig").atoi;

fn token(in: *Bio, tmp: *std.Io.Writer.Allocating, line: bool) !Str {
    tmp.writer.end = 0;
    while (try in.getc()) |c| {
        if (!line and (c == ' ' or c == '\t' or c == '\n')) {
            try in.ungetc();
            break;
        }
        try tmp.writer.writeByte(c);
        if (c == '\n') break;
    }
    return std.mem.sliceTo(tmp.written(), 0);
}

fn filter(font: *Font, alloc: std.mem.Allocator, in: *Bio, out: *Writer) !u8 {
    var tmp = std.Io.Writer.Allocating.init(alloc);
    defer tmp.deinit();
    var x: i32 = 0;
    var y: i32 = 0;
    var jp: i32 = -1;
    var current: i32 = 1;
    while (try in.getc()) |c| {
        switch (c) {
            ' ', '\n', 0, 'w' => try out.writeByte(c),
            '0'...'9' => {
                const second = try in.getc() orelse return error.InvalidMotion;
                const char = try in.getc() orelse return error.MissingRune;
                x +%= @as(i32, c - '0') * 10 + second - '0';
                try out.writeByte(c);
                try utf.write(out, second);
                try utf.write(out, char);
            },
            'c' => {
                const rune = try in.getrune() orelse return error.MissingRune;
                if (rune == ' ') continue;
                if (current == jp) {
                    try in.ungetrune();
                    try mask(font, alloc, try token(in, &tmp, false), x, y, out);
                } else {
                    try out.writeByte('c');
                    try utf.write(out, rune);
                }
            },
            'C', 'f' => {
                const value = try token(in, &tmp, false);
                if (c == 'f') {
                    current = atoi(value);
                    if (current < 0 or current > 20) current = 1;
                }
                try out.print("{c}{f}", .{ c, utf.fmtString(value) });
            },
            'N', 's', 'p', 'H', 'h', 'V', 'v' => {
                const value = try @import("charstod.zig").read(in.reader);
                if (!(value >= std.math.minInt(i32) and value <= std.math.maxInt(i32))) return error.InvalidMotion;
                const n: i32 = @intFromFloat(value);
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
                const line = try token(in, &tmp, true);
                try out.print("{c}{f}", .{ c, utf.fmtString(line) });
                if (c != 'x') continue;
                var fields = std.mem.tokenizeAny(u8, line, " \t\r\n");
                const op = fields.next() orelse continue;
                if (op[0] != 'f') continue;
                const field = fields.next() orelse continue;
                if (!std.ascii.isDigit(field[0])) continue;
                const pos = atoi(field);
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
    var bio = Bio{ .reader = &in.interface };
    return filter(&font, a, &bio, out);
}
