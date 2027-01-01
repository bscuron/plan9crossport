// Plan 9 quote(3). Supply the optional doquote callback per call.
const std = @import("std");
const utf = @import("utf.zig");
const Allocator = std.mem.Allocator;
pub const Predicate = *const fn (u32) bool;

pub fn needsrcquote(c: u32) bool {
    return c <= ' ' or c >= 0x80 or std.mem.findScalar(u8, "`^#*[]=|\\?${}()'<>&;", @intCast(c)) != null;
}

const Info = struct {
    necessary: bool,
    end: usize = 0,
    bytes: usize = 0,
    apostrophes: usize = 0,
};

fn inspect(comptime T: type, text: []const T, limit: usize, extra: ?Predicate) Info {
    var info = Info{ .necessary = text.len == 0 or limit == 0 };
    var n: usize = 0;
    while (info.end < text.len and n < limit) : (n += 1) {
        var c: u32 = text[info.end];
        if (T == u8) {
            const rune = utf.decode(text[info.end..]).?;
            c = rune.value;
            info.end += rune.width;
            info.bytes += rune.width;
        } else {
            info.end += 1;
            info.bytes += utf.runelen(c);
        }
        if (c == '\'') info.apostrophes += 1;
        if (c <= ' ' or c == '\'' or (extra != null and extra.?(c))) info.necessary = true;
    }
    return info;
}

pub const Format = struct {
    field: utf.StringFormat = .{},
    sharp: bool = false,
    extra: ?Predicate = null,

    pub fn quotestrfmt(f: Format, out: *std.Io.Writer, s: ?[]const u8) !void {
        return f.render(u8, out, s);
    }

    pub fn quoterunestrfmt(f: Format, out: *std.Io.Writer, s: ?[]const u32) !void {
        return f.render(u32, out, s);
    }

    fn render(f: Format, comptime T: type, out: *std.Io.Writer, value: ?[]const T) !void {
        const text = std.mem.sliceTo(value orelse return f.field.fmtstrcpy(out, null), 0);
        const info = inspect(T, text, f.field.precision orelse text.len, f.extra);
        if (!f.sharp and !info.necessary) {
            if (T == u8) return f.field.fmtstrcpy(out, text);
            return f.field.fmtrunestrcpy(out, text);
        }
        // qstrfmt pads a quoted string by its encoded size in bytes.
        const pad = f.field.width -| (info.bytes + info.apostrophes + 2);
        if (!f.field.left) try out.splatByteAll(' ', pad);
        try out.writeByte('\'');
        if (T == u8) {
            var r = std.Io.Reader.fixed(text[0..info.end]);
            while (try utf.read(&r)) |rune| {
                if (rune.value == '\'') try out.writeByte('\'');
                try utf.write(out, rune.value);
            }
        } else {
            // The pinned %Q uses *(uchar*)rm++ on the quoted path.
            for (text[0..info.end]) |rune| {
                const c = std.mem.asBytes(&rune)[0];
                if (c == '\'') try out.writeByte('\'');
                try utf.write(out, c);
            }
        }
        try out.writeByte('\'');
        if (f.field.left) try out.splatByteAll(' ', pad);
    }
};

fn quotedCopy(comptime T: type, a: Allocator, input: []const T, extra: ?Predicate) ![]T {
    const text = std.mem.sliceTo(input, 0);
    const info = inspect(T, text, text.len, extra);
    if (!info.necessary) return a.dupe(T, text);
    const out = try a.alloc(T, text.len + info.apostrophes + 2);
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

test "lib9 q precision, sharp quoting and byte padding" {
    var buf: [128]u8 = undefined;
    var out = std.Io.Writer.fixed(&buf);
    var f = Format{ .field = .{ .width = 6 } };
    try f.quotestrfmt(&out, "λ");
    f.field.width = 8;
    try f.quotestrfmt(&out, "λ a");
    f = .{ .sharp = true, .field = .{ .width = 6, .left = true } };
    try f.quotestrfmt(&out, "ab");
    f = .{ .field = .{ .precision = 1 } };
    try f.quotestrfmt(&out, "λ a");
    f.field.precision = 0;
    try f.quotestrfmt(&out, "abc");
    f = .{ .sharp = true };
    try f.quotestrfmt(&out, null);
    f = .{ .field = .{ .width = 6 }, .extra = needsrcquote };
    try f.quotestrfmt(&out, "λ");
    try f.quotestrfmt(&out, "a'b");
    try f.quotestrfmt(&out, "x\xff");
    try std.testing.expectEqualStrings("     λ  'λ a''ab'  λ''<nil>  'λ''a''b'  'x'", out.buffered());
    out.end = 0;
    f.field.width = 8;
    try f.quoterunestrfmt(&out, &.{ 'λ', ' ', '界' });
    if (@import("builtin").cpu.arch.endian() == .little)
        try std.testing.expectEqualStrings("'» L'", out.buffered());
}
