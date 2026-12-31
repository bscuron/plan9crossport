// Decoded streams live in the page or document arena. A final JPEG filter
// is decoded by image.zig once its dimensions and color space are known.
const std = @import("std");
const pdf = @import("document.zig");
const Alloc = std.mem.Allocator;
const Str = []const u8;
const eq = pdf.eq;
const Io = std.Io;
const limit = 128 * 1024 * 1024;
pub const Result = struct { data: Str, jpeg: bool = false, encoded: ?usize = null };
fn space(c: u8) bool {
    return c == 0 or std.ascii.isWhitespace(c);
}
fn hex(a: Alloc, data: Str) !Str {
    var out: std.ArrayList(u8) = .empty;
    var high: ?u8 = null;
    for (data) |c| {
        if (space(c)) continue;
        if (c == '>') break;
        const v = try std.fmt.charToDigit(c, 16);
        if (high) |h| {
            if (out.items.len == limit) return error.StreamTooLong;
            try out.append(a, h | v);
            high = null;
        } else high = v << 4;
    }
    if (high) |h| try out.append(a, h);
    return out.items;
}
fn ascii85(a: Alloc, data: Str) !Str {
    var out: std.ArrayList(u8) = .empty;
    var word: u64 = 0;
    var n: usize = 0;
    for (data, 0..) |c, i| {
        if (space(c)) continue;
        if (out.items.len > limit - 4) return error.StreamTooLong;
        if (c == '~') {
            if (i + 1 >= data.len or data[i + 1] != '>') return error.InvalidAscii85;
            break;
        }
        if (c == 'z' and n == 0) {
            try out.appendNTimes(a, 0, 4);
            continue;
        }
        if (c < '!' or c > 'u') return error.InvalidAscii85;
        word = word * 85 + (c - '!');
        n += 1;
        if (n == 5) {
            if (word > 0xffffffff) return error.InvalidAscii85;
            try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToBig(u32, @intCast(word))));
            n = 0;
            word = 0;
        }
    }
    if (n == 1) return error.InvalidAscii85;
    if (n != 0) {
        for (n..5) |_| word = word * 85 + 84;
        if (word > 0xffffffff) return error.InvalidAscii85;
        const bytes = std.mem.toBytes(std.mem.nativeToBig(u32, @intCast(word)));
        try out.appendSlice(a, bytes[0 .. n - 1]);
    }
    return out.items;
}
fn rle(a: Alloc, data: Str, consumed: *usize) !Str {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < data.len) {
        const code: usize = data[i];
        i += 1;
        if (code == 128) break;
        const count = if (code < 128) code + 1 else 257 - code;
        if (count > limit - out.items.len) return error.StreamTooLong;
        if (code < 128) {
            if (count > data.len - i) return error.InvalidRun;
            try out.appendSlice(a, data[i..][0..count]);
            i += count;
        } else {
            if (i == data.len) return error.InvalidRun;
            try out.appendNTimes(a, data[i], count);
            i += 1;
        }
    }
    consumed.* = i;
    return out.items;
}
fn param(params: Str, key: Str, default: usize) !usize {
    const raw = pdf.get(params, key);
    return if (raw.len == 0) default else std.fmt.parseInt(usize, raw, 10);
}
fn predict(rows: []u8, params: Str) !Str {
    const kind = try param(params, "/Predictor", 1);
    if (kind == 1) return rows;
    const colors = try param(params, "/Colors", 1);
    const bits = try param(params, "/BitsPerComponent", 8);
    const cols = try param(params, "/Columns", 1);
    if (colors == 0 or colors > 32 or cols == 0 or cols > 65536 or (bits != 1 and bits != 2 and bits != 4 and bits != 8 and bits != 16)) return error.InvalidPredictor;
    const stride = (cols * colors * bits + 7) / 8;
    if (kind == 2 and bits == 8) {
        if (rows.len % stride != 0) return error.InvalidPredictor;
        var i: usize = 0;
        while (i < rows.len) : (i += stride) {
            for (colors..stride) |x| rows[i + x] +%= rows[i + x - colors];
        }
        return rows;
    }
    if (kind < 10 or kind > 15 or rows.len % (stride + 1) != 0) return error.UnsupportedPredictor;
    const n = rows.len / (stride + 1);
    try @import("../png.zig").unfilter(rows, stride + 1, (colors * bits + 7) / 8);
    for (0..n) |i| std.mem.copyForwards(u8, rows[i * stride ..][0..stride], rows[i * (stride + 1) + 1 ..][0..stride]);
    return rows[0 .. n * stride];
}
fn apply(a: Alloc, data: Str, name: Str, params: Str, consumed: *usize) !Str {
    if (eq(name, "/ASCIIHexDecode") or eq(name, "/AHx")) {
        consumed.* = if (std.mem.findScalar(u8, data, '>')) |i| i + 1 else data.len;
        return hex(a, data);
    }
    if (eq(name, "/ASCII85Decode") or eq(name, "/A85")) {
        consumed.* = if (std.mem.find(u8, data, "~>")) |i| i + 2 else data.len;
        return ascii85(a, data);
    }
    if (eq(name, "/RunLengthDecode") or eq(name, "/RL")) return rle(a, data, consumed);
    if (!eq(name, "/FlateDecode") and !eq(name, "/Fl")) return error.UnsupportedFilter;
    var input = Io.Reader.fixed(data);
    const flate = std.compress.flate;
    const window = try a.alloc(u8, flate.max_window_len);
    defer a.free(window);
    var decoder = flate.Decompress.init(&input, .zlib, window);
    const bytes = try decoder.reader.allocRemaining(a, .limited(limit));
    consumed.* = input.seek;
    return predict(bytes, params);
}
pub fn decode(a: Alloc, obj: pdf.Object) !Result {
    var data = obj.stream orelse return error.MissingStream;
    const filter = pdf.get(obj.value, "/Filter");
    if (filter.len == 0) return .{ .data = data };
    const params = pdf.get(obj.value, "/DecodeParms");
    var filters = if (pdf.starts(filter, "[")) pdf.Lexer.array(filter) else pdf.Lexer{ .data = filter };
    var options = if (pdf.starts(params, "[")) pdf.Lexer.array(params) else pdf.Lexer{ .data = params };
    var i: usize = 0;
    var encoded: ?usize = null;
    while (filters.next()) |f| {
        if (eq(f, "/DCTDecode") or eq(f, "/DCT")) {
            if (filters.next() != null) return error.UnsupportedFilter;
            return .{ .data = data, .jpeg = true, .encoded = encoded };
        }
        if (i == 16) return error.TooManyFilters;
        var n: usize = undefined;
        data = try apply(a, data, f, options.value() orelse "", &n);
        if (i == 0) encoded = n;
        i += 1;
    }
    return .{ .data = data, .encoded = encoded };
}
test "PDF filter arrays, ASCII85, RunLength and PNG/TIFF predictors" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const decoded = try decode(a, .{ .value = "<</Filter[/AHx /RL]>>", .stream = "fe 41 01 42 43 80>" });
    try t.expectEqualStrings("AAABC", decoded.data);
    try t.expectEqualStrings("Hello", try ascii85(a, "87cURDZ~>"));
    try t.expectEqualStrings("\x00\x00\x00\x00", try ascii85(a, "z~>"));
    var png = [_]u8{ 1, 8, 4, 2, 2, 3 };
    try t.expectEqualSlices(u8, &.{ 8, 12, 10, 15 }, try predict(&png, "<</Predictor 15/Columns 2>>"));
    var tiff = [_]u8{ 1, 2, 3, 4, 5, 6 };
    try t.expectEqualSlices(u8, &.{ 1, 2, 3, 5, 7, 9 }, try predict(&tiff, "<</Predictor 2/Columns 2/Colors 3>>"));
}
