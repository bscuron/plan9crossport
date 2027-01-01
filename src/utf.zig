// Plan 9 rune I/O. See LICENSE.utf for the upstream UTF notice.
const std = @import("std");
const Io = std.Io;
const properties = @import("runetype.zig");
pub const tolowerrune = properties.tolowerrune;
pub const toupperrune = properties.toupperrune;
pub const totitlerune = properties.totitlerune;
pub const isalpharune = properties.isalpharune;
pub const isspacerune = properties.isspacerune;
pub const isupperrune = properties.isupperrune;
pub const islowerrune = properties.islowerrune;
pub const istitlerune = properties.istitlerune;

pub const Rune = struct { value: u21, width: u3 };
pub const max = 0x10ffff;
const bad = Rune{ .value = 0xfffd, .width = 1 };

// fullrune waits for this many bytes even for an invalid lead byte.
pub fn required(first: u8) u3 {
    return switch (first) {
        0...0x7f => 1,
        0x80...0xdf => 2,
        0xe0...0xef => 3,
        else => 4,
    };
}
pub fn decode(bytes: []const u8) ?Rune {
    if (bytes.len == 0) return null;
    const n = std.unicode.utf8ByteSequenceLength(bytes[0]) catch return bad;
    if (n > bytes.len) return bad;
    // The Plan 9 library accepts surrogate values as individual runes.
    return .{ .value = std.unicode.wtf8Decode(bytes[0..n]) catch return bad, .width = n };
}
pub fn read(reader: *Io.Reader) !?Rune {
    const lead = reader.peekByte() catch |err| if (err == error.EndOfStream) return null else return err;
    const bytes = reader.peek(required(lead)) catch |err| if (err == error.EndOfStream) return null else return err;
    const rune = decode(bytes).?;
    reader.toss(rune.width);
    return rune;
}
pub fn write(out: *Io.Writer, value: u21) !void {
    var buf: [4]u8 = undefined;
    const n = runetochar(&buf, value);
    try out.writeAll(buf[0..n]);
}

/// Format a byte string with lib9 %s semantics inside a Zig format.
pub fn fmtString(bytes: []const u8) FormattedString {
    return .{ .bytes = bytes };
}

const FormattedString = struct {
    bytes: []const u8,

    pub fn format(self: @This(), out: *Io.Writer) Io.Writer.Error!void {
        try writeFmtString(out, self.bytes);
    }
};

// lib9's %s stops on NUL and runs each complete rune through
// chartorune and runetochar. Invalid bytes become Runeerror, but a
// truncated final rune (including an invalid lead) is omitted.
pub fn writeFmtString(out: *Io.Writer, bytes: []const u8) Io.Writer.Error!void {
    const s = std.mem.sliceTo(bytes, 0);
    if (std.unicode.utf8ValidateSlice(s)) return out.writeAll(s);
    var input = Io.Reader.fixed(s);
    // The fixed reader never performs I/O and read translates EOF to null.
    while (read(&input) catch unreachable) |r| try write(out, r.value);
}

test "lib9 string output stops at NUL and incomplete final runes" {
    var buf: [64]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    try writeFmtString(&out, "a\x00b");
    try writeFmtString(&out, "é\x80x\xffb");
    try writeFmtString(&out, "\xe2\x82");
    try std.testing.expectEqualStrings("aé�x", out.buffered());
}

test "invalid leads consume one byte and incomplete stream tails stop" {
    var input = Io.Reader.fixed("\x80a\xed\xa0\x80\xe2\x82");
    try std.testing.expectEqual(bad, (try read(&input)).?);
    try std.testing.expectEqual('a', (try read(&input)).?.value);
    try std.testing.expectEqual(0xd800, (try read(&input)).?.value);
    try std.testing.expect((try read(&input)) == null);
    try std.testing.expectEqual(bad, decode("\xe2\x82").?);
}

pub const UTFmax = 4;
pub const Runemax = max;
pub const Runeerror = 0xfffd;
pub const Runesync = 0x80;
pub const Runeself = 0x80;
pub const chartorune = decode;

pub fn fullrune(bytes: []const u8) bool {
    return bytes.len > 0 and bytes.len >= required(bytes[0]);
}
pub fn runetochar(dest: *[UTFmax]u8, value: u32) u3 {
    return std.unicode.wtf8Encode(if (value > max) Runeerror else @intCast(value), dest) catch unreachable;
}
pub fn runelen(value: u32) u3 {
    return switch (value) {
        0...0x7f => 1,
        0x80...0x7ff => 2,
        0x10000...max => 4,
        else => 3,
    };
}
/// Unlike string operations this counts embedded zero runes, too.
pub fn runenlen(runes: []const u32) usize {
    var n: usize = 0;
    for (runes) |value| n += runelen(value);
    return n;
}

fn count(bytes: []const u8, bounded: bool) usize {
    var rest = bytes;
    var n: usize = 0;
    while (rest.len != 0 and rest[0] != 0) {
        if (bounded and !fullrune(rest)) break;
        rest = rest[decode(rest).?.width..];
        n += 1;
    }
    return n;
}
pub fn utflen(bytes: []const u8) usize {
    return count(bytes, false);
}
/// A byte limit may split the final encoding. Ignore that partial rune.
pub fn utfnlen(bytes: []const u8, limit: usize) usize {
    return count(bytes[0..@min(limit, bytes.len)], true);
}
fn findRune(bytes: []const u8, value: u32, last: bool) ?usize {
    const s = std.mem.sliceTo(bytes, 0);
    if (value == 0) return s.len;
    var result: ?usize = null;
    var i: usize = 0;
    while (decode(s[i..])) |r| : (i += r.width) {
        if (r.value == value) {
            if (!last) return i;
            result = i;
        }
    }
    return result;
}
pub fn utfrune(bytes: []const u8, value: u32) ?usize {
    return findRune(bytes, value, false);
}
pub fn utfrrune(bytes: []const u8, value: u32) ?usize {
    return findRune(bytes, value, true);
}
/// Return a byte offset. Do not match a malformed lead inside another rune.
pub fn utfutf(bytes: []const u8, pattern: []const u8) ?usize {
    const s = std.mem.sliceTo(bytes, 0);
    const needle = std.mem.sliceTo(pattern, 0);
    const first = decode(needle) orelse return 0;
    if (first.value <= Runesync) return std.mem.indexOf(u8, s, needle);
    var i: usize = 0;
    while (i < s.len) {
        const r = decode(s[i..]).?;
        if (r.value == first.value) {
            if (std.mem.startsWith(u8, s[i..], needle)) return i;
            i += first.width;
        } else i += r.width;
    }
    return null;
}
/// Return the terminating zero's offset. Preserve the reference's extra
/// byte of headroom when truncation rolls back over the final encoding.
pub fn utfecpy(dest: []u8, source: []const u8) usize {
    if (dest.len == 0) return 0;
    const s = std.mem.sliceTo(source, 0);
    var n = @min(dest.len, s.len);
    @memcpy(dest[0..n], s[0..n]);
    if (n == dest.len) {
        n -= 1;
        while (n > 0) {
            n -= 1;
            if (dest[n] & 0xc0 != 0x80) break;
        }
    }
    dest[n] = 0;
    return n;
}

const Runes = []const u32;
fn text(s: Runes) Runes {
    return std.mem.sliceTo(s, 0);
}
pub fn runestrlen(s: Runes) usize {
    return text(s).len;
}
pub fn runestrchr(s: Runes, value: u32) ?usize {
    const str = text(s);
    return if (value == 0) str.len else std.mem.indexOfScalar(u32, str, value);
}
pub fn runestrrchr(s: Runes, value: u32) ?usize {
    const str = text(s);
    return if (value == 0) str.len else std.mem.lastIndexOfScalar(u32, str, value);
}
pub fn runestrstr(s: Runes, needle: Runes) ?usize {
    return std.mem.indexOf(u32, text(s), text(needle));
}
pub fn runestrcmp(a: Runes, b: Runes) i32 {
    return switch (std.mem.order(u32, text(a), text(b))) {
        .lt => -1,
        .gt => 1,
        .eq => 0,
    };
}
pub fn runestrncmp(a: Runes, b: Runes, limit: usize) i32 {
    return runestrcmp(a[0..@min(a.len, limit)], b[0..@min(b.len, limit)]);
}
pub fn runestrdup(a: std.mem.Allocator, s: Runes) ![:0]u32 {
    return a.dupeSentinel(u32, text(s), 0);
}
pub fn runestrcpy(dest: []u32, source: Runes) ![:0]u32 {
    const str = text(source);
    if (dest.len <= str.len) return error.NoSpaceLeft;
    @memcpy(dest[0..str.len], str);
    dest[str.len] = 0;
    return dest[0..str.len :0];
}
/// Pad shorter strings with zeros. A full buffer has no terminator.
pub fn runestrncpy(dest: []u32, source: Runes, n: usize) ![]u32 {
    if (n > dest.len) return error.NoSpaceLeft;
    const str = text(source[0..@min(source.len, n)]);
    @memcpy(dest[0..str.len], str);
    @memset(dest[str.len..n], 0);
    return dest[0..n];
}
/// The original runestrecpy returns one past the zero on a complete
/// copy and the offset of the zero itself after truncation.
pub fn runestrecpy(dest: []u32, source: Runes) usize {
    if (dest.len == 0) return 0;
    const str = text(source[0..@min(source.len, dest.len)]);
    const n = @min(str.len, dest.len - 1);
    @memcpy(dest[0..n], str[0..n]);
    dest[n] = 0;
    return if (str.len == dest.len) n else n + 1;
}
pub fn runestrncat(dest: []u32, source: Runes, n: usize) ![:0]u32 {
    const start = runestrlen(dest);
    const added = try runestrcpy(dest[start..], source[0..@min(source.len, n)]);
    return dest[0 .. start + added.len :0];
}
pub fn runestrcat(dest: []u32, source: Runes) ![:0]u32 {
    return runestrncat(dest, source, source.len);
}

test "full and truncated UTF, byte offsets and bounded copy" {
    const t = std.testing;
    var buf: [4]u8 = undefined;
    try t.expectEqual(3, runetochar(&buf, 0x110000));
    try t.expectEqualSlices(u8, "\xef\xbf\xbd", buf[0..3]);
    try t.expectEqual(10, runenlen(&.{ 0, 0x80, 0x800, 0x10000 }));
    try t.expectEqual(4, utflen("aλ𐀀λ\x00b"));
    try t.expectEqual(2, utfnlen("aλ𐀀λ", 5));
    try t.expectEqual(2, utflen("x\xff"));
    try t.expectEqual(1, utfnlen("x\xff", 2));
    try t.expectEqual(1, utfrune("aλ𐀀λ", 'λ').?);
    try t.expectEqual(7, utfrrune("aλ𐀀λ", 'λ').?);
    try t.expectEqual(3, utfutf("aλ𐀀λ", "𐀀λ").?);
    try t.expectEqual(null, utfutf("λ", "\xbb"));
    try t.expectEqual(null, utfutf("x\xff", "�"));
    try t.expectEqual(2, utfecpy(&buf, "abcd"));
    try t.expectEqual(1, utfecpy(&buf, "xλy"));
    try t.expectEqual(3, utfecpy(&buf, "xλ"));
    try t.expectEqualSlices(u8, "xλ\x00", &buf);
}
test "rune string offsets, bounded copies, concatenation and padding" {
    const t = std.testing;
    var buf: [7]u32 = undefined;
    const s = &[_]u32{ 'λ', 'a', 'λ', 0, 'b' };
    const copy = try runestrdup(t.allocator, s);
    defer t.allocator.free(copy);
    try t.expectEqual(3, copy.len);
    try t.expectEqual(0, runestrchr(s, 'λ').?);
    try t.expectEqual(2, runestrrchr(s, 'λ').?);
    try t.expectEqual(3, runestrchr(s, 0).?);
    try t.expectEqual(1, runestrstr(s, &.{ 'a', 'λ' }).?);
    try t.expectEqual(0, runestrncmp(s, &.{'λ'}, 1));
    try t.expectEqual(1, runestrcmp(s, &.{'λ'}));
    try t.expectEqual(4, runestrecpy(&buf, s));
    try t.expectEqual(2, runestrecpy(buf[0..3], s));
    try t.expectEqualSlices(u32, &.{ 'λ', 'a', 'λ' }, try runestrncat(&buf, s, 1));
    try t.expectEqual(6, (try runestrcat(&buf, s)).len);
    try t.expectError(error.NoSpaceLeft, runestrcat(&buf, s));
    try t.expectEqualSlices(u32, &.{ 'λ', 'a', 'λ', 0, 0 }, try runestrncpy(&buf, s, 5));
}

/// A formatting destination which accepts UTF-8 through Io.Writer and
/// stores explicit runes directly, including non-Unicode values.
pub const RuneWriter = struct {
    pub fn deinit(self: *RuneWriter) void {
        if (self.allocator) |a| self.list.deinit(a);
        self.* = undefined;
    }

    out: Io.Writer = .{ .buffer = &.{}, .vtable = &.{ .drain = drain } },
    list: std.ArrayList(u32),
    discard: bool = false,
    committed: usize = 0,
    allocator: ?std.mem.Allocator = null,

    pub fn fromWriter(out: *Io.Writer) ?*RuneWriter {
        return if (out.vtable.drain == drain) @fieldParentPtr("out", out) else null;
    }

    fn append(self: *RuneWriter, value: u32) Io.Writer.Error!void {
        if (self.allocator) |a| {
            self.list.append(a, value) catch return error.WriteFailed;
        } else {
            if (self.remaining() == 0) {
                // __fmtnullflush resets nfmt and returns zero. __fmtflush
                // then sets stop to the rewound cursor and stops formatting.
                if (self.discard) self.list = .empty;
                return error.WriteFailed;
            }
            self.list.appendAssumeCapacity(value);
        }
    }

    pub fn remaining(self: *const RuneWriter) usize {
        return if (self.allocator == null) self.list.capacity - self.list.items.len else std.math.maxInt(usize);
    }

    fn drain(out: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const self: *RuneWriter = @fieldParentPtr("out", out);
        var n: usize = 0;
        for (data, 0..) |bytes, i| {
            if (bytes.len == 0) continue;
            for (0..if (i + 1 == data.len) splat else 1) |_| {
                var input = bytes;
                while (decode(input)) |r| {
                    try self.append(r.value);
                    input = input[r.width..];
                }
                n += bytes.len;
            }
        }
        return n;
    }
};

pub fn fmtrune(out: *Io.Writer, rune: u32) !void {
    if (RuneWriter.fromWriter(out)) |rw| return rw.append(rune);
    var buf: [UTFmax]u8 = undefined;
    try out.writeAll(buf[0..runetochar(&buf, rune)]);
}

/// The field width and precision in Plan 9 %s and %S conversions count
/// runes. Padding uses the original count even when an incomplete final
/// sequence cannot be printed.
pub const StringFormat = struct {
    width: usize = 0,
    precision: ?usize = null,
    left: bool = false,

    pub fn fmtstrcpy(f: StringFormat, out: *Io.Writer, value: ?[]const u8) Io.Writer.Error!void {
        const s = std.mem.sliceTo(value orelse "<nil>", 0);
        var n: usize = 0;
        var end: usize = 0;
        while (end < s.len and n < (f.precision orelse s.len)) : (n += 1) {
            end += decode(s[end..]).?.width;
        }
        if (!f.left) try out.splatByteAll(' ', f.width -| n);
        try writeFmtString(out, s[0..end]);
        if (f.left) try out.splatByteAll(' ', f.width -| n);
    }

    pub fn fmtrunestrcpy(f: StringFormat, out: *Io.Writer, value: ?[]const u32) Io.Writer.Error!void {
        const runes = value orelse return f.fmtstrcpy(out, null);
        const s = std.mem.sliceTo(runes[0..@min(runes.len, f.precision orelse runes.len)], 0);
        if (!f.left) try out.splatByteAll(' ', f.width -| s.len);
        for (s) |r| try fmtrune(out, r);
        if (f.left) try out.splatByteAll(' ', f.width -| s.len);
    }
};

test "lib9 string conversions pad and truncate in runes" {
    var buf: [100]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    var field = StringFormat{ .width = 5, .precision = 2 };
    try field.fmtstrcpy(&out, "Aλ𐀀");
    try out.writeByte('|');
    field.left = true;
    try field.fmtrunestrcpy(&out, &.{ 'A', 'λ', 0x10000, 0, 'X' });
    try out.writeByte('|');
    field = .{ .width = 6, .precision = 3 };
    try field.fmtstrcpy(&out, null);
    try out.writeByte('|');
    field = .{ .precision = 0 };
    try field.fmtstrcpy(&out, "ab");
    try out.writeByte('|');
    field = .{ .width = 4 };
    try field.fmtstrcpy(&out, "x\xff");
    try out.writeByte('|');
    field.left = true;
    try field.fmtstrcpy(&out, "\x80xy");
    try out.writeByte('|');
    field = .{ .width = 6 };
    try field.fmtrunestrcpy(&out, null);
    try std.testing.expectEqualStrings("   Aλ|Aλ   |   <ni||  x|�xy | <nil>", out.buffered());
}

/// lib9 strecpy returns the position of the terminator and, unlike
/// utfecpy, can truncate in the middle of a multibyte sequence.
pub fn strecpy(dest: []u8, source: []const u8) usize {
    if (dest.len == 0) return 0;
    const n = std.mem.sliceTo(source[0..@min(source.len, dest.len - 1)], 0).len;
    @memcpy(dest[0..n], source[0..n]);
    dest[n] = 0;
    return n;
}

pub fn cistrcmp(a: []const u8, b: []const u8) i32 {
    return cistrncmp(a, b, std.math.maxInt(usize));
}

/// These functions fold only ASCII letters. lib9 returns the actual byte
/// difference, and reads the final byte as plain char when a ends first.
pub fn cistrncmp(a: []const u8, b: []const u8, limit: usize) i32 {
    var i: usize = 0;
    while (i < limit) : (i += 1) {
        const y = if (i < b.len) b[i] else 0;
        if (i == a.len or a[i] == 0) {
            if (@import("builtin").target.cCharSignedness() == .signed)
                return -@as(i32, @as(i8, @bitCast(y)));
            return -@as(i32, y);
        }
        const diff = @as(i32, std.ascii.toLower(a[i])) - std.ascii.toLower(y);
        if (diff != 0) return diff;
    }
    return 0;
}

pub fn cistrstr(haystack: []const u8, needle: []const u8) ?usize {
    return std.ascii.findIgnoreCase(std.mem.sliceTo(haystack, 0), std.mem.sliceTo(needle, 0));
}

test "case-insensitive byte operations and bounded byte copies" {
    const t = std.testing;
    try t.expectEqual(0, cistrncmp("ABC", "abce", 3));
    try t.expectEqual(-'E', cistrcmp("abc", "ABCE"));
    try t.expectEqual(2, cistrcmp("C", "a"));
    try t.expectEqual(0, cistrcmp("a\x00b", "A"));
    try t.expect(cistrcmp("É", "é") != 0);
    try t.expectEqual(2, cistrstr("αAbC", "aB").?);
    try t.expectEqual(0, cistrstr("x", "").?);
    try t.expect(cistrstr("abc\x00ABC", "cA") == null);
    var dest: [3]u8 = undefined;
    try t.expectEqual(2, strecpy(&dest, "aλ"));
    try t.expectEqualStrings("a\xce\x00", &dest);
}
