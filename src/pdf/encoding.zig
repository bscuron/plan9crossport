// Decode simple font encodings and the variable-length codes found in
// PDF ToUnicode maps. A map entry is a UTF-16BE string.
const std = @import("std");
const pdf = @import("document.zig");
const data = @import("../tcsdata.zig");
const eq = pdf.eq;
const Alloc = std.mem.Allocator;
const Str = []const u8;
const Encoding = @This();
const Code = @import("cmap.zig").Code;
map: std.AutoHashMapUnmanaged(u64, u21) = .empty,
base: Str = "",

pub fn rune(e: *const Encoding, c: u16) u21 {
    return e.decode(.{ .value = c, .len = if (c <= 255) 1 else 2 });
}
pub fn decode(e: *const Encoding, raw: Code) u21 {
    if (e.map.get(raw.key())) |v| return v;
    if (raw.value > 65535) return '?';
    const c: u16 = @intCast(raw.value);
    if (e.base.len == 0 or c > 255) return c;
    const index = @as(usize, c) * 2;
    const r = std.mem.readInt(u16, e.base[index..][0..2], .little);
    return if (r == 65535) '?' else r;
}

pub fn name(s: Str) ?u21 {
    const n = s[1..];
    if (n.len == 1) return n[0];
    if (n.len == 7 and pdf.starts(n, "uni")) return std.fmt.parseInt(u16, n[3..], 16) catch null;
    if (n.len >= 5 and n.len <= 7 and n[0] == 'u') return std.fmt.parseInt(u21, n[1..], 16) catch null;
    const ascii = [_]Str{ "space", "exclam", "quotedbl", "numbersign", "dollar", "percent", "ampersand", "quotesingle", "parenleft", "parenright", "asterisk", "plus", "comma", "hyphen", "period", "slash", "zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "colon", "semicolon", "less", "equal", "greater", "question", "at" };
    for (ascii, 32..) |word, i| if (eq(n, word)) return @intCast(i);
    for ([_]struct { Str, u21 }{
        .{ "bracketleft", '[' },  .{ "backslash", '\\' },    .{ "bracketright", ']' },    .{ "asciicircum", '^' },      .{ "underscore", '_' }, .{ "grave", 96 },      .{ "braceleft", '{' }, .{ "bar", '|' },     .{ "braceright", '}' }, .{ "asciitilde", '~' },
        .{ "quoteleft", 0x2018 }, .{ "quoteright", 0x2019 }, .{ "quotedblleft", 0x201c }, .{ "quotedblright", 0x201d }, .{ "endash", 0x2013 },  .{ "emdash", 0x2014 }, .{ "bullet", 0x2022 }, .{ "Euro", 0x20ac }, .{ "fi", 0xfb01 },      .{ "fl", 0xfb02 },
    }) |entry| if (eq(n, entry[0])) return entry[1];
    return @import("../tcs.zig").htmlEntity(n);
}
pub fn simple(e: *Encoding, a: Alloc, doc: *const pdf.Document, encoding: Str) !void {
    return simpleNames(e, a, doc, encoding, null);
}
pub fn simpleNames(e: *Encoding, a: Alloc, doc: *const pdf.Document, encoding: Str, slots: ?*[256]Str) !void {
    const base = if (pdf.starts(encoding, "<<")) doc.resolve(pdf.get(encoding, "/BaseEncoding")) else encoding;
    if (eq(base, "/WinAnsiEncoding")) e.base = data.tabcp1252;
    if (eq(base, "/MacRomanEncoding")) e.base = data.tabmacroman;
    var list = pdf.Lexer.array(doc.resolve(pdf.get(encoding, "/Differences")));
    var c: u16 = 0;
    while (list.next()) |item| {
        if (item[0] != '/') {
            c = try std.fmt.parseInt(u8, item, 10);
            continue;
        }
        if (c > 255) return error.InvalidEncoding;
        if (slots) |names| names[c] = item;
        if (name(item)) |r| try e.map.put(a, (Code{ .value = c }).key(), r);
        c += 1;
    }
}

fn scalar(s: Str) !u21 {
    var it = try pdf.ByteString.init(s);
    var v: u21 = 0;
    for (0..2) |_| v = (v << 8) | (try it.next() orelse return error.BadCMap);
    if (v >= 0xd800 and v <= 0xdbff) {
        var lo: u21 = 0;
        for (0..2) |_| lo = (lo << 8) | (try it.next() orelse return error.BadCMap);
        if (lo < 0xdc00 or lo > 0xdfff) return error.BadCMap;
        return 0x10000 + ((v - 0xd800) << 10) + (lo - 0xdc00);
    }
    return v;
}

pub fn unicode(e: *Encoding, a: Alloc, stream: Str) !void {
    var it = pdf.Lexer{ .data = stream };
    var budget: usize = 65536;
    while (it.next()) |op| {
        const range = eq(op, "beginbfrange");
        if (!range and !eq(op, "beginbfchar")) continue;
        while (it.next()) |token| {
            if (eq(token, "endbfchar") or eq(token, "endbfrange")) break;
            const start = (try Code.parse(token)).key();
            const last = if (range) (try Code.parse(it.next() orelse return error.BadCMap)).key() else start;
            if (last < start or last >> 32 != start >> 32 or last - start + 1 > budget) return error.BadCMap;
            const dst = it.value() orelse return error.BadCMap;
            var list = pdf.Lexer.array(dst);
            const array = pdf.starts(dst, "[");
            const base = if (array) 0 else try scalar(dst);
            var c = start;
            while (c <= last) : (c += 1) {
                const r: u21 = if (array) try scalar(list.next() orelse return error.BadCMap) else base + @as(u21, @intCast(c - start));
                if (r <= 0x10ffff and (r < 0xd800 or r > 0xdfff)) try e.map.put(a, @intCast(c), r);
                budget -= 1;
            }
        }
    }
}

test "ToUnicode handles scalar and array range targets and surrogate pairs" {
    const t = std.testing;
    var e: Encoding = .{};
    defer e.map.deinit(t.allocator);
    try e.unicode(t.allocator, "1 beginbfchar <01> <D83DDE00> endbfchar 2 beginbfrange <02><04><0041> <AB10><AB11>[<03BB><05D0>] endbfrange");
    try t.expectEqual(0x1f600, e.rune(1));
    try t.expectEqual('A', e.rune(2));
    try t.expectEqual('C', e.rune(4));
    try t.expectEqual(0x03bb, e.rune(0xab10));
    try t.expectEqual(0x05d0, e.rune(0xab11));
}
