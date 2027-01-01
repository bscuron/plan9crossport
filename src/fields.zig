// In-place field splitting from lib9/getfields.c and tokenize.c.
const std = @import("std");
const utf = @import("utf.zig");
const Str = []const u8;

/// Delimiters are runes. Once the output array fills, its last field
/// includes the unsplit remainder, including any trailing delimiters.
pub fn getfields(input: []u8, fields: []Str, multi: bool, delimiters: Str) usize {
    if (fields.len == 0) return 0;
    const text = std.mem.sliceTo(input, 0);
    var start: usize = 0;
    var i: usize = 0;
    var n: usize = 0;
    while (utf.decode(text[i..])) |r| : (i += r.width) {
        if (utf.utfrune(delimiters, r.value) == null) continue;
        if (!multi or start < i) {
            if (n + 1 == fields.len) break;
            fields[n] = text[start..i];
            n += 1;
        }
        text[i] = 0;
        start = i + r.width;
    }
    if (!multi or start < text.len) {
        fields[n] = text[start..];
        n += 1;
    }
    return n;
}

// The quote scanners in tokenize.c test separators one byte at a time.
fn separator(set: Str, c: u8) bool {
    return c < 128 and std.mem.findScalar(u8, set, c) != null;
}

fn tokens(input: []u8, fields: []Str, set: Str, comptime unquote: bool) usize {
    const text = std.mem.sliceTo(input, 0);
    var i: usize = 0;
    for (fields, 0..) |*field, n| {
        while (i < text.len and separator(set, text[i])) : (i += 1) {
            if (!unquote) text[i] = 0;
        }
        if (i == text.len) return n;
        const start = i;
        if (!unquote and n + 1 == fields.len) {
            field.* = text[i..];
            return fields.len;
        }
        var end = i;
        var quoted = false;
        while (i < text.len and (quoted or !separator(set, text[i]))) : (i += 1) {
            if (text[i] == '\'') {
                if (quoted and i + 1 < text.len and text[i + 1] == '\'') {
                    i += 1;
                } else {
                    quoted = !quoted;
                    continue;
                }
            }
            if (unquote) {
                text[end] = text[i];
                end += 1;
            }
        }
        if (unquote) {
            field.* = text[start..end];
            if (end < text.len) text[end] = 0;
            if (i == end and i < text.len) i += 1;
        } else field.* = text[start..i];
    }
    return fields.len;
}

/// Keep rc quotes and doubled apostrophes in the returned fields.
pub fn gettokens(input: []u8, fields: []Str, delimiters: Str) usize {
    return tokens(input, fields, std.mem.sliceTo(delimiters, 0), false);
}

/// Remove rc quoting and discard any tokens past the output limit.
pub fn tokenize(input: []u8, fields: []Str) usize {
    return tokens(input, fields, " \t\r\n", true);
}

test "multibyte field separators, adjacent delimiters and unsplit tails" {
    const t = std.testing;
    var out: [3]Str = undefined;
    for ([_]bool{ false, true }) |multi| {
        var text = "λaλbλλcλλ".*;
        try t.expectEqual(3, getfields(&text, &out, multi, "λ"));
        try t.expectEqualStrings(if (multi) "a" else "", out[0]);
        try t.expectEqualStrings(if (multi) "b" else "a", out[1]);
        try t.expectEqualStrings(if (multi) "cλλ" else "bλλcλλ", out[2]);
    }
    var empty = ",".*;
    try t.expectEqual(0, getfields(&empty, out[0..0], false, ","));
    try t.expectEqual(2, getfields(&empty, &out, false, ","));
    try t.expectEqualStrings("", out[1]);
}

test "gettokens preserves quotes and tokenize decodes rc fields" {
    const t = std.testing;
    var out: [4]Str = undefined;
    var text = " a'b c' 'd''e' '' 'f g".*;
    var copy = text;
    try t.expectEqual(3, gettokens(&text, out[0..3], " "));
    try t.expectEqualStrings("a'b c'", out[0]);
    try t.expectEqualStrings("'d''e'", out[1]);
    try t.expectEqualStrings("'' 'f g", out[2]);
    try t.expectEqual(4, tokenize(&copy, &out));
    for (out, [_]Str{ "ab c", "d'e", "", "f g" }) |got, expected| try t.expectEqualStrings(expected, got);
    var truncated = "abc def".*;
    try t.expectEqual(1, tokenize(&truncated, out[0..1]));
    try t.expectEqualStrings("abc", out[0]);
}
