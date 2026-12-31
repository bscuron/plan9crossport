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
    if (kind == 2) {
        if (rows.len % stride != 0) return error.InvalidPredictor;
        var i: usize = 0;
        while (i < rows.len) : (i += stride) {
            const row = rows[i..][0..stride];
            if (bits == 8) {
                for (colors..stride) |x| row[x] +%= row[x - colors];
            } else if (bits == 16) {
                for (colors..cols * colors) |x| {
                    const here = row[2 * x ..][0..2];
                    const prev = row[2 * (x - colors) ..][0..2];
                    std.mem.writeInt(u16, here, std.mem.readInt(u16, here, .big) +% std.mem.readInt(u16, prev, .big), .big);
                }
            } else {
                // Horizontal differencing applies per component, even if
                // several pixels share a byte. Ignore row padding.
                const mask: u8 = (@as(u8, 1) << @intCast(bits)) - 1;
                var previous: [32]u8 = @splat(0);
                for (0..cols * colors) |x| {
                    const target = &row[x * bits / 8];
                    const shift: u3 = @intCast(8 - bits - (x * bits) % 8);
                    const channel = x % colors;
                    const v = (((target.* >> shift) & mask) + previous[channel]) & mask;
                    target.* = (target.* & ~(mask << shift)) | (v << shift);
                    previous[channel] = v;
                }
            }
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
    if (eq(name, "/LZWDecode") or eq(name, "/LZW")) {
        const early = try param(params, "/EarlyChange", 1);
        if (early > 1) return error.InvalidEarlyChange;
        var decoder = try @import("../lzw.zig").Decoder.init(data, 8, .big, @intCast(early));
        var bytes: std.ArrayList(u8) = .empty;
        while (try decoder.next()) |run| {
            if (run.len > limit - bytes.items.len) return error.StreamTooLong;
            try bytes.appendSlice(a, run);
        }
        consumed.* = decoder.pos;
        return predict(bytes.items, params);
    }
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

test "PDF LZW stops after the end code and rejects invalid references" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // CLEAR, A, B, AB, ABA, EOD.
    const result = try decode(a, .{ .value = "<</Filter/LZWDecode>>", .stream = "\x80\x10\x48\x50\x28\x24\x04 EI" });
    try t.expectEqualStrings("ABABABA", result.data);
    try t.expectEqual(7, result.encoded.?);
    const predicted = try decode(a, .{ .value = "<</Filter/LZW/DecodeParms<</Predictor 2/Columns 3>>>>", .stream = "\x80\x00\x40\x40\x38\x08" });
    try t.expectEqualSlices(u8, &.{ 1, 3, 6 }, predicted.data);
    try t.expectError(error.BadCode, decode(a, .{ .value = "<</Filter/LZW>>", .stream = "\x80\x40\xa0\x20" }));
    try t.expectError(error.Truncated, decode(a, .{ .value = "<</Filter/LZW>>", .stream = "\x80\x00" }));
}

test "PDF LZW code widths with both EarlyChange conventions" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    for (0..2) |early| {
        var data: [6000]u8 = @splat(0);
        var offset: usize = 0;
        // Four thousand identical literal codes force every width change
        // and exercise a full dictionary. Follow a reset by one more byte.
        for (0..4004) |i| {
            const code: u16 = switch (i) {
                0, 4001 => 256,
                4002 => 'B',
                4003 => 257,
                else => 'A',
            };
            const width: usize = if (i > 4001 or i <= 255 - early) 9 else if (i <= 767 - early) 10 else if (i <= 1791 - early) 11 else 12;
            for (0..width) |j| {
                const bit: u8 = @intCast((code >> @intCast(width - 1 - j)) & 1);
                data[offset / 8] |= bit << @intCast(7 - offset % 8);
                offset += 1;
            }
        }
        const result = try decode(arena.allocator(), .{ .value = if (early == 1) "<</Filter/LZW>>" else "<</Filter/LZW/DecodeParms<</EarlyChange 0>>>>", .stream = &data });
        try t.expectEqual(4001, result.data.len);
        try t.expect(std.mem.allEqual(u8, result.data[0..4000], 'A'));
        try t.expectEqual(@as(u8, 'B'), result.data[4000]);
        try t.expectEqual((offset + 7) / 8, result.encoded.?);
    }
}

test "PDF TIFF predictor works on packed, interleaved and 16-bit channels" {
    const t = std.testing;
    var binary = [_]u8{ 0b11001101, 0b00110000 };
    try t.expectEqualSlices(u8, &.{ 0b10001001, 0b00100000 }, try predict(&binary, "<</Predictor 2/BitsPerComponent 1/Columns 6>>"));
    var nibbles = [_]u8{ 0x12, 0x3f, 0xfc };
    try t.expectEqualSlices(u8, &.{ 0x12, 0x41, 0x3d }, try predict(&nibbles, "<</Predictor 2/BitsPerComponent 4/Colors 2/Columns 3>>"));
    var deep = [_]u8{ 0x00, 0xff, 0x00, 0x02, 0xff, 0xff };
    try t.expectEqualSlices(u8, &.{ 0x00, 0xff, 0x01, 0x01, 0x01, 0x00 }, try predict(&deep, "<</Predictor 2/BitsPerComponent 16/Columns 3>>"));
}
