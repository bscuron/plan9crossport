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

pub const Encoding = enum { latin1, utf8 };

pub fn decode(a: std.mem.Allocator, s: Str, encoding: Encoding) !Str {
    var result = std.Io.Writer.Allocating.init(a);
    errdefer result.deinit();
    var input = s;
    while (input.len > 0) {
        const b = input[0];
        if (b == '&') {
            if (std.mem.findScalar(u8, input[1..@min(input.len, 40)], ';')) |n| {
                if (@import("tcs.zig").htmlEntity(input[1 .. n + 1])) |r| {
                    try utf.write(&result.writer, r);
                    input = input[n + 2 ..];
                    continue;
                }
            }
        }
        if (encoding == .latin1 and b >= 128) {
            const table = @import("tcsdata.zig").tabcp1252;
            const index = @as(usize, b) * 2;
            const r = std.mem.readInt(u16, table[index..][0..2], .little);
            try utf.write(&result.writer, if (r == 65535) b else r);
        } else try result.writer.writeByte(b);
        input = input[1..];
    }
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
pub const parsehtmlWithTargets = items.parsehtmlWithTargets;
pub const TargetMap = items.TargetMap;
pub const Docinfo = items.Docinfo;
pub const Dimen = items.Dimen;
pub const dimenkind = items.dimenkind;
pub const dimenspec = items.dimenspec;

test {
    _ = items;
}
