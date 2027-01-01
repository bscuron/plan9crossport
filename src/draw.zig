// Geometry and pixel descriptors shared by the display and memory backends.
const std = @import("std");
pub const bezierpts = @import("bezier.zig").bezierpts;
pub const bezsplinepts = @import("bezier.zig").bezsplinepts;

pub const Point = struct {
    x: i32,
    y: i32,
    pub fn format(p: Point, w: *std.Io.Writer) !void {
        try w.print("[{d} {d}]", .{ p.x, p.y });
    }
};
pub const Rectangle = struct {
    min: Point,
    max: Point,
    pub fn format(r: Rectangle, w: *std.Io.Writer) !void {
        try w.print("{f} {f}", .{ r.min, r.max });
    }
};

pub fn Pfmt(f: *@import("format.zig").Fmt) !c_int {
    const arg = try f.nextArg();
    if (arg != .point) return error.InvalidArgument;
    try f.fmtprint("[%d %d]", &.{ .{ .int = arg.point.x }, .{ .int = arg.point.y } });
    return 0;
}

pub fn Rfmt(f: *@import("format.zig").Fmt) !c_int {
    const arg = try f.nextArg();
    if (arg != .rectangle) return error.InvalidArgument;
    try f.fmtprint("%P %P", &.{ .{ .point = arg.rectangle.min }, .{ .point = arg.rectangle.max } });
    return 0;
}

pub const ZP = Pt(0, 0);
pub const ZR = Rpt(ZP, ZP);
pub fn Pt(x: i32, y: i32) Point {
    return .{ .x = x, .y = y };
}
pub fn Rpt(min: Point, max: Point) Rectangle {
    return .{ .min = min, .max = max };
}
pub fn Rect(x: i32, y: i32, x1: i32, y1: i32) Rectangle {
    return Rpt(Pt(x, y), Pt(x1, y1));
}
pub fn Dx(r: Rectangle) i32 {
    return r.max.x - r.min.x;
}
pub fn Dy(r: Rectangle) i32 {
    return r.max.y - r.min.y;
}
pub fn addpt(a: Point, b: Point) Point {
    return Pt(a.x + b.x, a.y + b.y);
}
pub fn subpt(a: Point, b: Point) Point {
    return Pt(a.x - b.x, a.y - b.y);
}
pub fn mulpt(a: Point, n: i32) Point {
    return Pt(a.x * n, a.y * n);
}
pub fn divpt(a: Point, n: i32) Point {
    return Pt(@divTrunc(a.x, n), @divTrunc(a.y, n));
}
pub fn rectaddpt(r: Rectangle, p: Point) Rectangle {
    return Rpt(addpt(r.min, p), addpt(r.max, p));
}
pub fn rectsubpt(r: Rectangle, p: Point) Rectangle {
    return Rpt(subpt(r.min, p), subpt(r.max, p));
}
pub fn insetrect(r: Rectangle, n: i32) Rectangle {
    return Rpt(addpt(r.min, Pt(n, n)), subpt(r.max, Pt(n, n)));
}
pub fn eqpt(a: Point, b: Point) bool {
    return a.x == b.x and a.y == b.y;
}
pub fn eqrect(a: Rectangle, b: Rectangle) bool {
    return eqpt(a.min, b.min) and eqpt(a.max, b.max);
}
fn minpt(a: Point, b: Point) Point {
    return Pt(@min(a.x, b.x), @min(a.y, b.y));
}
fn maxpt(a: Point, b: Point) Point {
    return Pt(@max(a.x, b.x), @max(a.y, b.y));
}
pub fn canonrect(r: Rectangle) Rectangle {
    return Rpt(minpt(r.min, r.max), maxpt(r.min, r.max));
}
pub fn combinerect(r: *Rectangle, s: Rectangle) void {
    r.* = Rpt(minpt(r.min, s.min), maxpt(r.max, s.max));
}
pub fn rectXrect(r: Rectangle, s: Rectangle) bool {
    return r.min.x < s.max.x and s.min.x < r.max.x and r.min.y < s.max.y and s.min.y < r.max.y;
}
pub fn rectinrect(r: Rectangle, s: Rectangle) bool {
    return eqpt(maxpt(r.min, s.min), r.min) and eqpt(minpt(r.max, s.max), r.max);
}
pub fn ptinrect(p: Point, r: Rectangle) bool {
    return p.x >= r.min.x and p.y >= r.min.y and p.x < r.max.x and p.y < r.max.y;
}
pub fn rectclip(r: *Rectangle, s: Rectangle) bool {
    if (!rectXrect(r.*, s)) return false;
    r.* = Rpt(maxpt(r.min, s.min), minpt(r.max, s.max));
    return true;
}
pub fn drawreplxy(min: i32, max: i32, x: i32) i32 {
    return @intCast(@mod(@as(i64, x) - min, @as(i64, max) - min) + min);
}
pub fn drawrepl(r: Rectangle, p: Point) Point {
    return Pt(drawreplxy(r.min.x, r.max.x, p.x), drawreplxy(r.min.y, r.max.y, p.y));
}
fn stride(r: Rectangle, d: u8, bits: i64) usize {
    std.debug.assert(d > 0 and d <= 32 and r.max.x >= r.min.x);
    // libdraw adds bits-1 before a C division. When max.x is negative
    // this rounds toward zero and can include one extra unit.
    return @intCast(@divTrunc(@as(i64, r.max.x) * d + bits - 1, bits) - @divFloor(@as(i64, r.min.x) * d, bits));
}
pub fn bytesperline(r: Rectangle, d: u8) usize {
    return stride(r, d, 8);
}
pub fn wordsperline(r: Rectangle, d: u8) usize {
    return stride(r, d, 32);
}

const names = "rgbkamx";
pub fn strtochan(raw: []const u8) u32 {
    const s = std.mem.trimStart(u8, raw, " \t\r\n\x0b\x0c");
    var chan: u32 = 0;
    var i: usize = 0;
    while (i < s.len and !std.ascii.isWhitespace(s[i])) : (i += 2) {
        const kind = std.mem.findScalar(u8, names, s[i]) orelse return 0;
        if (i + 1 == s.len or !std.ascii.isDigit(s[i + 1])) return 0;
        chan = (chan << 8) | @as(u32, @intCast(kind * 16 + s[i + 1] - '0'));
    }
    return chan;
}
pub fn chantodepth(channel: u32) u8 {
    var chan = channel;
    var depth: u8 = 0;
    while (chan != 0) : (chan >>= 8) {
        const n: u8 = @truncate(chan & 15);
        if ((chan >> 4) & 15 >= names.len or n == 0 or n > 8) return 0;
        depth += n;
    }
    if (depth == 0 or (depth > 8 and depth % 8 != 0) or (depth < 8 and 8 % depth != 0)) return 0;
    return depth;
}
pub fn chantostr(buf: *[8]u8, channel: u32) ?[]const u8 {
    if (chantodepth(channel) == 0) return null;
    var chan = channel;
    var i: usize = buf.len;
    while (chan != 0) : (chan >>= 8) {
        i -= 2;
        buf[i] = names[(chan >> 4) & 15];
        buf[i + 1] = '0' + @as(u8, @truncate(chan & 15));
    }
    return buf[i..];
}
pub const GREY1 = strtochan("k1");
pub const GREY2 = strtochan("k2");
pub const GREY4 = strtochan("k4");
pub const GREY8 = strtochan("k8");
pub const CMAP8 = strtochan("m8");
pub const RGB15 = strtochan("x1r5g5b5");
pub const RGB16 = strtochan("r5g6b5");
pub const RGB24 = strtochan("r8g8b8");
pub const BGR24 = strtochan("b8g8r8");
pub const RGBA32 = strtochan("r8g8b8a8");
pub const ARGB32 = strtochan("a8r8g8b8");
pub const ABGR32 = strtochan("a8b8g8r8");
pub const XRGB32 = strtochan("x8r8g8b8");
pub const XBGR32 = strtochan("x8b8g8r8");
pub const drawld2chan = [_]u32{ GREY1, GREY2, GREY4, CMAP8 };

pub fn setalpha(color: u32, alpha: u8) u32 {
    var result: u32 = alpha;
    for ([_]u5{ 24, 16, 8 }) |shift| result |= (((color >> shift) & 255) * alpha / 255) << shift;
    return result;
}
pub fn cmap2rgb(index: u8) u32 {
    const c: u32 = index;
    const r = c >> 6;
    const v = (c >> 4) & 3;
    const j = (c - v + r) & 15;
    const g = j >> 2;
    const b = j & 3;
    const den = @max(r, g, b);
    if (den == 0) return v * 17 * 0x010101;
    const num = 17 * (4 * den + v);
    return ((r * num / den) << 16) | ((g * num / den) << 8) | (b * num / den);
}
pub fn cmap2rgba(index: u8) u32 {
    return (cmap2rgb(index) << 8) | 255;
}
pub fn rgb2cmap(r: u8, g: u8, b: u8) u8 {
    var best: u8 = 0;
    var distance: i32 = std.math.maxInt(i32);
    for (0..256) |i| {
        const rgb = cmap2rgb(@intCast(i));
        const dr = @as(i32, @intCast(rgb >> 16)) - r;
        const dg = @as(i32, @intCast((rgb >> 8) & 255)) - g;
        const db = @as(i32, @intCast(rgb & 255)) - b;
        const n = dr * dr + dg * dg + db * db;
        if (n < distance) {
            distance = n;
            best = @intCast(i);
        }
    }
    return best;
}
test "half-open rectangles, negative replication and sub-byte image bounds" {
    var r = canonrect(Rect(8, 4, -3, 0));
    try std.testing.expectEqual(2, bytesperline(r, 1));
    try std.testing.expectEqual(2, wordsperline(r, 4));
    try std.testing.expect(!rectclip(&r, Rect(8, 0, 10, 2)));
    try std.testing.expect(rectclip(&r, Rect(0, 0, 9, 2)));
    try std.testing.expect(!ptinrect(r.max, r));
    try std.testing.expectEqual(Pt(7, 1), drawrepl(r, Pt(-1, -1)));
}
test "channel descriptors and Plan 9 palette round trips" {
    var buf: [8]u8 = undefined;
    try std.testing.expectEqual(0x08182848, RGBA32);
    try std.testing.expectEqualStrings("x1r5g5b5", chantostr(&buf, RGB15).?);
    try std.testing.expectEqual(0, chantodepth(strtochan("r5g5b5")));
    try std.testing.expectEqual(0x80400080, setalpha(0xff8000ff, 128));
    for (0..256) |i| {
        const rgb = cmap2rgb(@intCast(i));
        try std.testing.expectEqual(i, rgb2cmap(@truncate(rgb >> 16), @truncate(rgb >> 8), @truncate(rgb)));
    }
}

/// Plan 9 wheel increment. Pass env.get("mousescrollsize") and the current
/// number of visible lines. As in 9term, a click always scrolls at least one.
pub fn mousescrollsize(setting: ?[]const u8, maxlines: usize) usize {
    const value = std.mem.trim(u8, setting orelse return 1, " \t\r\n");
    if (!std.mem.endsWith(u8, value, "%")) return @max(1, std.fmt.parseInt(usize, value, 10) catch 1);
    // libdraw converts the percentage to an integer before scaling the page.
    const percent = std.fmt.parseFloat(f64, value[0 .. value.len - 1]) catch return 1;
    if (!std.math.isFinite(percent) or percent < 1) return 1;
    const n: usize = @intFromFloat(@min(100, percent));
    return @max(1, maxlines / 100 * n + maxlines % 100 * n / 100);
}

test "mousescrollsize accepts lines and percentages of current height" {
    const t = std.testing;
    try t.expectEqual(1, mousescrollsize(null, 24));
    try t.expectEqual(5, mousescrollsize(" 5 ", 2));
    try t.expectEqual(12, mousescrollsize("50%", 25));
    try t.expectEqual(24, mousescrollsize("50%", 48));
    try t.expectEqual(50, mousescrollsize("25.9%", 200));
    try t.expectEqual(6, mousescrollsize("150%", 6));
    try t.expectEqual(std.math.maxInt(usize), mousescrollsize("100%", std.math.maxInt(usize)));
    for ([_][]const u8{ "", "-20", "nan%", "inf%", "-10%", "0", "0%", "1%", "%" }) |setting| try t.expectEqual(1, mousescrollsize(setting, 4));
}
