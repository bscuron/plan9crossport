// PostScript picture inclusion. The three embedded PostScript fragments come
// from the pinned src/cmd/postscript/tr2post/ps_include.h string tables.
const std = @import("std");
const Io = std.Io;
const Str = []const u8;
fn prefix(s: Str, t: Str) bool {
    return std.mem.startsWith(u8, s, t);
}
fn copy(out: *Io.Writer, data: Str) !void {
    // Indent DSC comments, preserving any '%' that belongs to Ascii85 data.
    var rest = data;
    while (rest.len != 0) {
        const end = if (std.mem.findScalar(u8, rest, '\n')) |i| i + 1 else rest.len;
        if (rest[0] == '%') try out.writeByte(' ');
        try out.writeAll(rest[0..end]);
        rest = rest[end..];
    }
}
const Sections = struct {
    prologue: Str = "",
    globals: std.ArrayList(Str) = .empty,
    page: Str = "",
    trailer: Str = "",
    box: [4]f64 = .{ 0, 0, 612, 792 },

    fn parse(a: std.mem.Allocator, data: Str, page: usize) !Sections {
        var result: Sections = .{};
        var start: usize = 0;
        var end: usize = 0;
        var trailer = data.len;
        var global: ?usize = null;
        var found = false;
        var bounded = false;
        var current: usize = 0;
        var pos: usize = 0;
        while (pos < data.len) {
            const next = if (std.mem.findScalar(u8, data[pos..], '\n')) |i| pos + i + 1 else data.len;
            const line = data[pos..next];
            pos = next;
            if (!prefix(line, "%%")) continue;
            var fields = std.mem.tokenizeAny(u8, line, " \t\r\n");
            _ = fields.next();
            if (prefix(line, "%%Page: ") or prefix(line, "%%EndPage: ")) {
                _ = fields.next();
                current = std.fmt.parseInt(usize, fields.next() orelse continue, 10) catch continue;
                if (prefix(line, "%%Page: ")) {
                    if (!found) start = pos;
                    if (current == page) found = true else if (found and end <= start) {
                        end = pos;
                    }
                } else {
                    if (current == page) {
                        found = true;
                        end = pos;
                    }
                    if (!found) start = pos;
                }
            } else if ((!bounded and prefix(line, "%%BoundingBox: ")) or (current == page and prefix(line, "%%PageBoundingBox: "))) {
                var box: [4]f64 = undefined;
                for (&box) |*num| num.* = std.fmt.parseFloat(f64, fields.next() orelse break) catch break else {
                    result.box = box;
                    bounded = prefix(line, "%%PageBoundingBox:");
                }
            } else if (prefix(line, "%%EndProlog") or prefix(line, "%%EndSetup") or prefix(line, "%%EndDocumentSetup")) {
                result.prologue = data[0..pos];
                start = pos;
            } else if (prefix(line, "%%Trailer")) {
                trailer = pos;
            } else if (prefix(line, "%%BeginGlobal") and end <= start) {
                global = pos;
            } else if (prefix(line, "%%EndGlobal") and end <= start) {
                if (global) |begin| try result.globals.append(a, data[begin..pos]);
                global = null;
            }
        }
        if (end <= start) end = trailer;
        if (end > start) result.page = data[start..end];
        result.trailer = data[trailer..];
        return result;
    }
};
fn numeric(s: Str) f64 {
    var n: usize = 0;
    while (n < s.len and std.mem.findScalar(u8, "0123456789+-.", s[n]) != null) n += 1;
    return std.fmt.parseFloat(f64, s[0..n]) catch 0;
}
pub fn include(doc: anytype, s: Str) !void {
    var tokens = std.mem.splitScalar(u8, s, ':');
    _ = tokens.next();
    const offset = numeric(tokens.next() orelse return error.InvalidPicture);
    const indent = numeric(tokens.next() orelse return error.InvalidPicture);
    const length = numeric(tokens.next() orelse return error.InvalidPicture);
    const trap = numeric(tokens.next() orelse return error.InvalidPicture);
    var name = tokens.next() orelse return error.InvalidPicture;
    var page: usize = 1;
    if (std.mem.findScalar(u8, name, '(')) |i| {
        if (name[name.len - 1] == ')') {
            page = try std.fmt.parseInt(usize, name[i + 1 .. name.len - 1], 10);
            name = name[0..i];
        }
    }
    var dims = std.mem.splitScalar(u8, tokens.next() orelse "", ',');
    var frame: [4]f64 = @splat(0);
    for (&frame) |*n| {
        const value = dims.next() orelse break;
        if (value.len == 0) continue;
        n.* = numeric(value);
        const last = value[value.len - 1];
        if (last == 'i' or (std.ascii.isDigit(last) and dims.index != null)) n.* *= 720;
    }
    if (frame[0] <= 0) frame[0] = trap;
    if (frame[1] <= 0) frame[1] = length - indent;
    frame[3] += offset + indent;
    const flags = tokens.next() orelse "";
    var ax: f64 = 0.5;
    var ay: f64 = 0.5;
    var angle: f64 = 0;
    var white: f64 = 0;
    var outline: f64 = 0;
    var scale: f64 = 0;
    for (flags, 0..) |c, i| switch (c) {
        'c' => {
            ax = 0.5;
            ay = 0.5;
        },
        'l' => ax = 0,
        'r' => ax = 1,
        't' => ay = 1,
        'b' => ay = 0,
        'w' => white = 1,
        'o' => outline = 1,
        's' => scale = 1,
        'a' => angle = if (i + 1 < flags.len and std.mem.findScalar(u8, "0123456789+-.", flags[i + 1]) != null) numeric(flags[i + 1 ..]) else angle + 90,
        else => {},
    };
    const a = doc.fonts.a;
    const data = try Io.Dir.cwd().readFileAlloc(doc.fonts.io, name, a, .unlimited);
    const sections = try Sections.parse(a, data, page);
    const out = doc.out;
    try out.writeAll("cleartomark\nsaveobj restore\n" ++ @embedFile("head.ps"));
    const cx = frame[3] + frame[1] / 2;
    const cy = -@as(f64, @floatFromInt(doc.pos.y)) - frame[2] - frame[0] / 2;
    const values = sections.box ++ [_]f64{ white, outline, scale, cx, cy, frame[1], frame[0], ax, ay, -angle };
    for ([_]Str{ "llx", "lly", "urx", "ury", "w", "o", "s", "cx", "cy", "sx", "sy", "ax", "ay", "rot" }, values) |key, v| try doc.param(key, v);
    try out.writeAll(@embedFile("setup.ps"));
    try copy(out, sections.prologue);
    for (sections.globals.items) |global| try copy(out, global);
    try copy(out, sections.page);
    try copy(out, sections.trailer);
    try out.writeAll(@embedFile("tail.ps") ++ "/saveobj save def\nmark\n");
    doc.current = null;
}
test "DSC page bounding boxes supersede document defaults" {
    const s = try Sections.parse(std.testing.allocator, "%%BoundingBox: 0 0 612 792\n%%Page: one 1\na\n%%Page: two 2\n%%PageBoundingBox: 1 2 3 4\nb\n%%EndPage: two 2\n%%Trailer\nc\n", 2);
    try std.testing.expectEqual([4]f64{ 1, 2, 3, 4 }, s.box);
    try std.testing.expectEqualStrings("%%PageBoundingBox: 1 2 3 4\nb\n%%EndPage: two 2\n", s.page);
    try std.testing.expectEqualStrings("c\n", s.trailer);
}
