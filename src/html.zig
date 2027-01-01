// The scanner returns slices of the original input and leaves ownership
// with the caller. Decode entity references only after tokenization.
const std = @import("std");
const utf = @import("utf.zig");
const Str = []const u8;
const whitespace = " \t\r\n\x0c";

pub const Item = struct {
    kind: enum { text, start, end },
    text: Str,
    attrs: Str = "",
    self_closing: bool = false,

    pub fn is(item: Item, name: Str) bool {
        return item.kind != .text and std.ascii.eqlIgnoreCase(item.text, name);
    }

    pub fn attributes(item: Item) Attributes {
        return .{ .rest = item.attrs };
    }

    pub fn attribute(item: Item, name: Str) ?Str {
        var attrs_it = item.attributes();
        while (attrs_it.next()) |entry| {
            if (std.ascii.eqlIgnoreCase(name, entry.key)) return entry.value;
        }
        return null;
    }
};

/// Iteration retains source order and repeated attributes.
pub const Attributes = struct {
    rest: Str,
    pub const Entry = struct { key: Str, value: Str };

    pub fn next(it: *Attributes) ?Entry {
        var rest = std.mem.trimStart(u8, it.rest, whitespace ++ "/");
        if (rest.len == 0) return null;
        const n = std.mem.findAny(u8, rest, whitespace ++ "=") orelse rest.len;
        const key = rest[0..n];
        rest = std.mem.trimStart(u8, rest[n..], whitespace);
        var value: Str = "";
        if (rest.len != 0 and rest[0] == '=') {
            rest = std.mem.trimStart(u8, rest[1..], whitespace);
            if (rest.len != 0 and (rest[0] == '"' or rest[0] == '\'')) {
                const q = rest[0];
                rest = rest[1..];
                const end = std.mem.findScalar(u8, rest, q) orelse rest.len;
                value = rest[0..end];
                rest = rest[@min(end + 1, rest.len)..];
            } else {
                const end = std.mem.findAny(u8, rest, whitespace) orelse rest.len;
                value = rest[0..end];
                rest = rest[end..];
            }
        }
        it.rest = rest;
        return .{ .key = key, .value = value };
    }
};

pub const Scanner = struct {
    rest: Str,
    raw: ?Str = null,

    pub fn next(s: *Scanner) ?Item {
        while (s.rest.len > 0) {
            const input = s.rest;
            if (s.raw) |name| {
                s.raw = null;
                const n = std.ascii.findIgnoreCase(input, name) orelse input.len;
                if (n != 0) {
                    s.rest = input[n..];
                    return .{ .kind = .text, .text = input[0..n] };
                }
            }
            if (std.mem.startsWith(u8, input, "<!--")) {
                const end = std.mem.find(u8, input[4..], "-->") orelse {
                    s.rest = "";
                    return null;
                };
                s.rest = input[end + 7 ..];
                continue;
            }
            if (input[0] != '<' or input.len == 1 or (!std.ascii.isAlphabetic(input[1]) and std.mem.findScalar(u8, "/!?", input[1]) == null)) {
                const n = 1 + (std.mem.findScalar(u8, input[1..], '<') orelse input.len - 1);
                s.rest = input[n..];
                return .{ .kind = .text, .text = input[0..n] };
            }
            var quote: u8 = 0;
            var end: usize = 1;
            while (end < input.len) : (end += 1) {
                const c = input[end];
                if (quote != 0) {
                    if (c == quote) quote = 0;
                } else if (c == '"' or c == '\'') quote = c else if (c == '>') break;
            }
            if (end == input.len) {
                s.rest = "";
                return .{ .kind = .text, .text = input };
            }
            s.rest = input[end + 1 ..];
            if (input[1] == '!' or input[1] == '?') continue;
            const closing = input[1] == '/';
            const inside = std.mem.trim(u8, input[if (closing) @as(usize, 2) else 1..end], whitespace);
            const size = std.mem.findAny(u8, inside, whitespace ++ "/") orelse inside.len;
            if (size == 0) continue;
            const tag = Item{ .kind = if (closing) .end else .start, .text = inside[0..size], .attrs = inside[size..], .self_closing = inside[inside.len - 1] == '/' };
            if (!closing and !tag.self_closing) {
                if (tag.is("script")) s.raw = "</script";
                if (tag.is("style")) s.raw = "</style";
            }
            return tag;
        }
        return null;
    }
};

pub const Encoding = enum(u8) { ascii = 1, latin1 = 2, utf8 = 3, unicode = 4 };

/// libhtml/utils.c converts counted strings, including embedded zeroes.
/// Unlike the lexer this does not remap Latin-1 punctuation bytes.
pub fn toStr(a: std.mem.Allocator, bytes: Str, encoding: Encoding) ![:0]u32 {
    if (encoding == .unicode) return error.UnsupportedEncoding;
    if (encoding != .utf8) {
        const result = try a.allocSentinel(u32, bytes.len, 0);
        for (bytes, result) |c, *r| r.* = c;
        return result;
    }
    var result: std.ArrayList(u32) = .empty;
    errdefer result.deinit(a);
    var input = bytes;
    while (utf.decode(input)) |r| {
        try result.append(a, r.value);
        input = input[r.width..];
    }
    return result.toOwnedSliceSentinel(a, 0);
}

pub fn fromStr(a: std.mem.Allocator, runes: []const u32, encoding: Encoding) ![:0]u8 {
    if (encoding == .unicode) return error.UnsupportedEncoding;
    const len = if (encoding == .utf8) utf.runenlen(runes) else runes.len;
    const result = try a.allocSentinel(u8, len, 0);
    if (encoding == .utf8) {
        var pos: usize = 0;
        for (runes) |r| {
            var buf: [utf.UTFmax]u8 = undefined;
            const n = utf.runetochar(&buf, r);
            @memcpy(result[pos..][0..n], buf[0..n]);
            pos += n;
        }
    } else {
        const limit: u32 = if (encoding == .ascii) 127 else 255;
        for (runes, result) |r, *c| c.* = if (r > limit) 0x80 else @intCast(r);
    }
    return result;
}

// libhtml/lex.c uses a pre-euro Windows punctuation table for ISO-8859-1.
const winchars = [_]u21{
    8226, 8226, 8226, 8218, 402,  8222, 8230, 8224, 8225,
    710,  8240, 352,  8249, 338,  8226, 8226, 8226, 8226,
    8216, 8217, 8220, 8221, 8226, 8211, 8212, 732,  8482,
    353,  8250, 339,  8226, 8226, 376,
};

fn nextRune(input: *Str, encoding: Encoding) ?u21 {
    if (input.len == 0) return null;
    switch (encoding) {
        .utf8 => {
            if (!utf.fullrune(input.*)) return null;
            const rune = utf.decode(input.*).?;
            input.* = input.*[rune.width..];
            return rune.value;
        },
        .unicode => {
            if (input.len < 2) return null;
            const c = std.mem.readInt(u16, input.*[0..2], .big);
            input.* = input.*[2..];
            return c;
        },
        .ascii, .latin1 => {
            const c = input.*[0];
            input.* = input.*[1..];
            if (encoding == .latin1 and c >= 127 and c <= 159) return winchars[c - 127];
            return c;
        },
    }
}

/// Decode a document before tokenization, preserving literal ampersands.
pub fn sourceText(a: std.mem.Allocator, s: Str, encoding: Encoding) !Str {
    var result = std.Io.Writer.Allocating.init(a);
    errdefer result.deinit();
    var input = s;
    var cr = false;
    while (nextRune(&input, encoding)) |r| {
        const skip = cr and r == '\n';
        cr = r == '\r';
        if (skip or (r < ' ' and !std.ascii.isWhitespace(@intCast(r)))) continue;
        try utf.write(&result.writer, if (cr) '\n' else r);
    }
    return result.toOwnedSlice();
}

pub fn decode(a: std.mem.Allocator, s: Str, encoding: Encoding) !Str {
    const normalized = try sourceText(a, s, encoding);
    defer a.free(normalized);
    return decodeEntities(a, normalized);
}

pub fn decodeEntities(a: std.mem.Allocator, s: Str) !Str {
    var result = std.Io.Writer.Allocating.init(a);
    errdefer result.deinit();
    var input = s;
    while (std.mem.findScalar(u8, input, '&')) |index| {
        try result.writer.writeAll(input[0..index]);
        input = input[index + 1 ..];
        if (std.mem.findScalar(u8, input[0..@min(input.len, 39)], ';')) |n| {
            if (@import("tcs.zig").htmlEntity(input[0..n])) |r| {
                try utf.write(&result.writer, r);
                input = input[n + 1 ..];
                continue;
            }
        }
        try result.writer.writeByte('&');
    }
    try result.writer.writeAll(input);
    return result.toOwnedSlice();
}

test "HTML tags, quoted attributes, comments and raw script text" {
    var s = Scanner{ .rest = "<!-- a --><A href='a>b'>text</a><script>a<b</script>" };
    const link = s.next().?;
    try std.testing.expect(link.is("a"));
    try std.testing.expectEqualStrings("a>b", link.attribute("HREF").?);
    try std.testing.expectEqualStrings("text", s.next().?.text);
    try std.testing.expectEqual(.end, s.next().?.kind);
    try std.testing.expect(s.next().?.is("script"));
    try std.testing.expectEqualStrings("a<b", s.next().?.text);
    try std.testing.expect(s.next().?.is("script"));
    try std.testing.expect(s.next() == null);
}

/// Structured items are distinct from the scanner's borrowed tokens.
pub const items = @import("htmlitems.zig");
pub const parsehtml = items.parsehtml;
pub const parseplain = items.parseplain;
pub const parsehtmlWithTargets = items.parsehtmlWithTargets;
pub const TargetMap = items.TargetMap;
pub const Docinfo = items.Docinfo;
pub const printitems = @import("htmlinspect.zig").printitems;
pub const validitems = @import("htmlinspect.zig").validitems;
pub const Dimen = items.Dimen;
pub const dimenkind = items.dimenkind;
pub const dimenspec = items.dimenspec;

test {
    _ = items;
}

test "libhtml counted string conversion preserves embedded zero and high bytes" {
    const t = std.testing;
    const original = [_]u32{ 'A', 0, 0x80, 0xff, 0x20ac, 0x1f600 };
    for ([_]Encoding{ .ascii, .latin1, .utf8 }, [_]Str{ "A\x00\x80\x80\x80\x80", "A\x00\x80\xff\x80\x80", "A\x00\xc2\x80ÿ€😀" }) |encoding, expected| {
        const bytes = try fromStr(t.allocator, &original, encoding);
        defer t.allocator.free(bytes);
        try t.expectEqualStrings(expected, bytes);
        try t.expectEqual(0, bytes[bytes.len]);
        const runes = try toStr(t.allocator, bytes, encoding);
        defer t.allocator.free(runes);
        try t.expectEqual(0, runes[runes.len]);
        if (encoding == .utf8) {
            try t.expectEqualSlices(u32, &original, runes);
        } else {
            for (runes, bytes) |r, c| try t.expectEqual(c, r);
        }
    }
}

test "libhtml plain text and HTML lexical encodings" {
    const t = std.testing;
    var plain = try parseplain(t.allocator, "<b>&amp;\r\nx\ty\x01\r\x80", "", .latin1);
    defer plain.deinit();
    try t.expectEqual(.plain, plain.mediatype);
    const first = plain.items.?;
    try t.expectEqual(0, first.state);
    try t.expectEqualStrings("<b>&amp;", first.data.text.s);
    try t.expectEqual(17, first.data.text.fnt);
    try t.expectEqualStrings("x       ", first.next.?.data.text.s);
    try t.expectEqualStrings("y", first.next.?.next.?.data.text.s);
    try t.expectEqualStrings("•", first.next.?.next.?.next.?.data.text.s);
    var unicode = try parsehtml(t.allocator, "\x00<\x00b\x00>\x03\xbb\x00<\x00/\x00b\x00>\x00", "", .unicode);
    defer unicode.deinit();
    try t.expectEqualStrings("λ", unicode.items.?.data.text.s);
    try t.expectEqual(12, unicode.items.?.data.text.fnt);
    var ascii = try parseplain(t.allocator, "\x80\xff", "", .ascii);
    defer ascii.deinit();
    try t.expectEqualStrings("\xc2\x80ÿ", ascii.items.?.data.text.s);
}

test "libhtml printitems preserves the reference diagnostic format" {
    const t = std.testing;
    var doc = try parsehtml(t.allocator, "<b>Hi</b><hr size=4 width=20%>", "", .utf8);
    defer doc.deinit();
    var output = std.Io.Writer.Allocating.init(t.allocator);
    defer output.deinit();
    try printitems(&output.writer, doc.items, "items");
    try t.expect(try validitems(&output.writer, doc.items));
    try t.expectEqualStrings("items\n Text 'Hi', fnt=12, fg=0 w=0, h=0, a=0, anchor=0\n" ++
        "brk(0)Rule size=4, al=center, wspec=20% w=0, h=0, a=0, anchor=0\n", output.writer.buffered());
}

test "libhtml validitems reports nested failures and rejects missing grid slots safely" {
    const t = std.testing;
    var doc = try parsehtml(t.allocator, "<table><tr><td><img src=x width=9999></table>", "", .utf8);
    defer doc.deinit();
    var output = std.Io.Writer.Allocating.init(t.allocator);
    defer output.deinit();
    try t.expect(try validitems(&output.writer, null));
    try t.expect(try validitems(&output.writer, doc.items));
    doc.images.?.imwidth = 10000;
    try t.expect(!try validitems(&output.writer, doc.items));
    try t.expect(std.mem.startsWith(u8, output.writer.buffered(), "invalid item: Image src=x"));
    try t.expect(std.mem.find(u8, output.writer.buffered(), "\n\ninvalid item: brk(0)Table tableid=1") != null);
    doc.images.?.imwidth = 1;
    doc.tables.?.rows[0].ascent = -9999;
    try t.expect(try validitems(&output.writer, doc.items));
    doc.tables.?.rows[0].ascent = -10000;
    try t.expect(!try validitems(&output.writer, doc.items));
    doc.tables.?.rows[0].ascent = 0;
    doc.tables.?.grid[0][0] = null;
    try t.expect(!try validitems(&output.writer, doc.items));
}
