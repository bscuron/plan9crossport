// Plan 9 quote(3). Supply the optional doquote callback per call.
const std = @import("std");
const utf = @import("utf.zig");
const Allocator = std.mem.Allocator;
pub const Predicate = *const fn (u32) bool;

pub fn needsrcquote(c: u32) bool {
    return c <= ' ' or c >= 0x80 or std.mem.findScalar(u8, "`^#*[]=|\\?${}()'<>&;", @intCast(c)) != null;
}

fn quotedCopy(comptime T: type, a: Allocator, input: []const T, extra: ?Predicate) ![]T {
    const text = std.mem.sliceTo(input, 0);
    var necessary = text.len == 0;
    var apostrophes: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        var c: u32 = text[i];
        if (T == u8) {
            const rune = utf.decode(text[i..]).?;
            c = rune.value;
            i += rune.width;
        } else i += 1;
        if (c == '\'') apostrophes += 1;
        if (c <= ' ' or c == '\'' or (extra != null and extra.?(c))) necessary = true;
    }
    if (!necessary) return a.dupe(T, text);
    const out = try a.alloc(T, text.len + apostrophes + 2);
    out[0] = '\'';
    var n: usize = 1;
    for (text) |c| {
        if (c == '\'') {
            out[n] = c;
            n += 1;
        }
        out[n] = c;
        n += 1;
    }
    out[n] = '\'';
    return out;
}

// Only the first word is unquoted. Retain the separator and remaining
// words verbatim, even when they contain additional quotes.
fn unquotedCopy(comptime T: type, a: Allocator, input: []const T) ![]T {
    const text = std.mem.sliceTo(input, 0);
    var out: std.ArrayList(T) = .empty;
    defer out.deinit(a);
    try out.ensureTotalCapacity(a, text.len);
    var quoted = false;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (!quoted and (c == ' ' or c == '\t')) break;
        if (c == '\'') {
            if (quoted and i + 1 < text.len and text[i + 1] == '\'') {
                i += 1;
            } else {
                quoted = !quoted;
                continue;
            }
        }
        out.appendAssumeCapacity(c);
    }
    out.appendSliceAssumeCapacity(text[i..]);
    return out.toOwnedSlice(a);
}

pub fn quotestrdup(a: Allocator, s: []const u8, extra: ?Predicate) ![]u8 {
    return quotedCopy(u8, a, s, extra);
}
pub fn quoterunestrdup(a: Allocator, s: []const u32, extra: ?Predicate) ![]u32 {
    return quotedCopy(u32, a, s, extra);
}
pub fn unquotestrdup(a: Allocator, s: []const u8) ![]u8 {
    return unquotedCopy(u8, a, s);
}
pub fn unquoterunestrdup(a: Allocator, s: []const u32) ![]u32 {
    return unquotedCopy(u32, a, s);
}

test "quote and unquote bytes and runes with optional rc characters" {
    const t = std.testing;
    const a = t.allocator;
    const cases = [_]struct { []const u8, []const u8, []const u8 }{
        .{ "", "''", "''" },
        .{ "Don't worry!", "'Don''t worry!'", "'Don''t worry!'" },
        .{ "λ", "λ", "'λ'" },
        .{ "$name", "$name", "'$name'" },
        .{ "a\x00b", "a", "a" },
    };
    for (cases) |case| {
        const basic = try quotestrdup(a, case[0], null);
        defer a.free(basic);
        try t.expectEqualStrings(case[1], basic);
        const rc = try quotestrdup(a, case[0], needsrcquote);
        defer a.free(rc);
        try t.expectEqualStrings(case[2], rc);
        const restored = try unquotestrdup(a, rc);
        defer a.free(restored);
        try t.expectEqualStrings(std.mem.sliceTo(case[0], 0), restored);
    }
    const mixed = try unquotestrdup(a, "a'b c' 'next word'");
    defer a.free(mixed);
    try t.expectEqualStrings("ab c 'next word'", mixed);
    const runes = [_]u32{ 'a', '\'', '界', ' ', 'λ' };
    const quoted = try quoterunestrdup(a, &runes, null);
    defer a.free(quoted);
    try t.expectEqualSlices(u32, &.{ '\'', 'a', '\'', '\'', '界', ' ', 'λ', '\'' }, quoted);
    const restored = try unquoterunestrdup(a, quoted);
    defer a.free(restored);
    try t.expectEqualSlices(u32, &runes, restored);
}
