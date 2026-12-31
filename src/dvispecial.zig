// Interpret the declarative page and color specials emitted by dvips
// drivers. Unknown specials, including PostScript, remain inert.
const std = @import("std");
const Reader = std.Io.Reader;
const Str = []const u8;
const Special = @This();
const spaces = " \t\r\n";
const Tokens = std.mem.TokenIterator(u8, .any);
fn eq(a: Str, b: Str) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

ink: u8 = 0,
tpic: @import("dvitpic.zig") = .{},
stack: std.ArrayList(u8) = .empty,
width: i32,
height: i32,

fn component(it: *Tokens) ?f64 {
    const v = std.fmt.parseFloat(f64, it.next() orelse return null) catch return null;
    return if (std.math.isFinite(v)) std.math.clamp(v, 0, 1) else null;
}
fn color(first: Str, it: *Tokens) ?u8 {
    if (eq(first, "gray") or eq(first, "grey")) return @intFromFloat(@round(255 * (component(it) orelse return null)));
    for ([_]struct { Str, u8 }{
        .{ "Black", 0 },  .{ "White", 255 },   .{ "Red", 76 },     .{ "Green", 150 }, .{ "Blue", 29 },
        .{ "Cyan", 179 }, .{ "Magenta", 105 }, .{ "Yellow", 226 },
    }) |pair| if (eq(first, pair[0])) return pair[1];
    var rgb: [3]f64 = undefined;
    if (eq(first, "rgb") or eq(first, "cmyk")) {
        for (&rgb) |*c| c.* = component(it) orelse return null;
        if (eq(first, "cmyk")) {
            const k = component(it) orelse return null;
            for (&rgb) |*c| c.* = @max(0, 1 - c.* - k);
        }
    } else if (eq(first, "hsb")) {
        const h = component(it) orelse return null;
        const s = component(it) orelse return null;
        const b = component(it) orelse return null;
        for (&rgb, [_]f64{ 0, 4, 2 }) |*c, offset| {
            const t = @mod(h * 6 + offset, 6);
            c.* = b * (1 - s * std.math.clamp(@min(t, 4 - t), 0, 1));
        }
    } else return null;
    return @intFromFloat(@round(255 * (0.299 * rgb[0] + 0.587 * rgb[1] + 0.114 * rgb[2])));
}
pub fn apply(s: *Special, a: std.mem.Allocator, data: Str) !void {
    var it = std.mem.tokenizeAny(u8, data, spaces);
    if (!eq(it.next() orelse return, "color")) return;
    const op = it.next() orelse return;
    if (eq(op, "pop")) {
        s.ink = s.stack.pop() orelse 0;
    } else if (eq(op, "push")) {
        if (s.stack.items.len >= 16384) return error.ColorStackOverflow;
        try s.stack.append(a, s.ink);
        if (it.next()) |model| s.ink = color(model, &it) orelse s.ink;
    } else if (color(op, &it)) |ink| {
        s.stack.clearRetainingCapacity();
        s.ink = ink;
    }
}
fn dimension(field: Str, dpi: i32) ?i32 {
    const raw = std.mem.trim(u8, field, spaces);
    if (raw.len < 3) return null;
    const unit = raw[raw.len - 2 ..];
    const n = std.fmt.parseFloat(f64, std.mem.trim(u8, raw[0 .. raw.len - 2], spaces)) catch return null;
    const inches = n * @as(f64, @floatFromInt(dpi));
    for ([_]struct { Str, f64 }{
        .{ "in", 1 },                       .{ "cm", 2.54 },                 .{ "mm", 25.4 },                          .{ "bp", 72 },                                   .{ "pt", 72.27 },
        .{ "sp", @as(f64, 72.27) * 65536 }, .{ "pc", @as(f64, 72.27) / 12 }, .{ "dd", @as(f64, 72.27) * 1157 / 1238 }, .{ "cc", @as(f64, 72.27) * 1157 / (1238 * 12) },
    }) |pair| {
        if (eq(unit, pair[0])) {
            const pixels = @round(inches / pair[1]);
            if (!std.math.isFinite(pixels) or pixels < 1 or pixels > 32000) return null;
            return @intFromFloat(pixels);
        }
    }
    return null;
}
pub fn read(src: *Reader, op: u8) !Str {
    var size: usize = 0;
    for (try src.take(op - 238)) |c| size = (size << 8) | c;
    return src.take(size);
}
// Page-wide properties may occur after material that they affect.
// Advance a copy of the fixed reader over operands without executing them.
pub fn layout(s: *Special, reader: Reader, dpi: i32) !u8 {
    var r = reader;
    var bg: u8 = 255;
    while (true) {
        const op = try r.takeByte();
        switch (op) {
            0...127, 138, 141, 142, 147, 152, 161, 166, 171...234 => {},
            140 => return bg,
            128...131 => try r.discardAll(op - 127),
            132, 137 => try r.discardAll(8),
            133...136 => try r.discardAll(op - 132),
            143...146 => try r.discardAll(op - 142),
            148...151 => try r.discardAll(op - 147),
            153...156 => try r.discardAll(op - 152),
            157...160 => try r.discardAll(op - 156),
            162...165 => try r.discardAll(op - 161),
            167...170 => try r.discardAll(op - 166),
            235...238 => try r.discardAll(op - 234),
            239...242 => {
                const raw = try read(&r, op);
                var it = std.mem.tokenizeAny(u8, raw, spaces ++ "=");
                const key = it.next() orelse continue;
                if (eq(key, "background")) {
                    bg = color(it.next() orelse continue, &it) orelse bg;
                } else if (eq(key, "papersize")) {
                    const pair = std.mem.trimStart(u8, it.rest(), spaces ++ "=");
                    const comma = std.mem.findScalar(u8, pair, ',') orelse continue;
                    const width = dimension(pair[0..comma], dpi) orelse continue;
                    const height = dimension(pair[comma + 1 ..], dpi) orelse continue;
                    s.width = width;
                    s.height = height;
                }
            },
            243...246 => {
                try r.discardAll(op - 242 + 12);
                const n: usize = try r.takeByte();
                try r.discardAll(n + try r.takeByte());
            },
            // The normal interpreter reports the first invalid opcode.
            else => return bg,
        }
    }
}
