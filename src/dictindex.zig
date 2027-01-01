// Search the folded, two-field index as in plan9port src/cmd/dict/dict.c.
const std = @import("std");
const utf = @import("utf.zig");
const Biobuf = @import("bio.zig").Biobuf;
const Matcher = @import("regexp.zig").Matcher;
const Str = []const u8;
const Runes = []const u21;
const field_len = 200;
const pattern_len = 300;

fn foldRunes(text: []u21) void {
    const latin = "aaaaaaaceeeeiiiidnooooo\x00ouuuuy\x00\x00" ++ "aaaaaaaceeeeiiiidnooooo\x00ouuuuy\x00y";
    for (text) |*c| {
        if (c.* >= 0xc0 and c.* <= 0xff and latin[c.* - 0xc0] != 0) c.* = latin[c.* - 0xc0];
        if (c.* >= 'A' and c.* <= 'Z') c.* += 32;
    }
}

// Byte-oriented regexp and debug output use canonicalized index runes,
// including Runeerror for each malformed byte returned by Bgetrune.
fn encode(buf: []u8, text: Runes) Str {
    var w = std.Io.Writer.fixed(buf);
    for (text) |r| utf.write(&w, r) catch unreachable;
    return w.buffered();
}

fn field(input: *Biobuf, buf: *[field_len]u21) ?[]u21 {
    for (buf, 0..) |*slot, i| {
        const c = (input.getrune() catch unreachable) orelse return null;
        if (c == '\t' or c == '\n') return std.mem.sliceTo(buf[0..i], 0);
        slot.* = c;
    }
    std.debug.print("dict: word too long\n", .{});
    return null;
}

fn nextLine(input: *Biobuf, offset: usize) usize {
    input.reader.seek = offset;
    while (input.getrune() catch unreachable) |c| {
        if (c == '\n') break;
    }
    return input.reader.seek;
}

fn locate(input: *Biobuf, prefix: Runes, trace: bool) ?usize {
    if (prefix.len == 0) return 0;
    var buf: [field_len]u21 = undefined;
    var debug: [pattern_len * utf.UTFmax]u8 = undefined;
    var bot: usize = 0;
    var top = input.reader.end;
    if (trace) std.debug.print("locate looking for prefix {s}\n", .{encode(&debug, prefix)});
    while (true) {
        const estimate = bot + (top - bot) / 2;
        const mid = nextLine(input, estimate);
        if (trace) std.debug.print("bot={d}, mid={d}->{d}, top={d}\n", .{ bot, estimate, mid, top });
        if (mid == top) break;
        const key = field(input, &buf) orelse break;
        if (trace) std.debug.print("key={s}\n", .{encode(&debug, key)});
        foldRunes(key);
        if (std.mem.order(u21, prefix, key) == .gt) bot = mid else top = mid;
    }
    // seeknextline advances even when bot is zero. The first index row
    // is only examined for expressions without a literal prefix.
    while (bot < top) {
        bot = nextLine(input, bot);
        const key = field(input, &buf) orelse break;
        if (trace) std.debug.print("key={s}\n", .{encode(&debug, key)});
        foldRunes(key);
        if (std.mem.startsWith(u21, key, prefix)) return bot;
        if (std.mem.order(u21, key, prefix) == .gt) break;
    }
    return null;
}

fn prefixLength(pattern: Runes) usize {
    var i: usize = 0;
    while (i < pattern.len) : (i += 1) switch (pattern[i]) {
        '.', '*', '+', '?', '[', ']', '(', ')', '|', '^', '$' => return i,
        '\\' => if (i + 1 < pattern.len) {
            i += 1;
        },
        else => {},
    };
    return i;
}

pub fn search(alloc: std.mem.Allocator, index: Str, pattern: Str, fold: bool, trace: bool, offsets: *std.ArrayList(usize)) !void {
    if (pattern.len >= pattern_len - 3) {
        std.debug.print("dict: pattern too big\n", .{});
        return error.PatternTooLong;
    }
    var pbuf: [pattern_len]u21 = undefined;
    var n: usize = 0;
    var rest = pattern;
    while (utf.decode(rest)) |r| {
        pbuf[n] = r.value;
        n += 1;
        rest = rest[r.width..];
    }
    const plen = prefixLength(pbuf[0..n]);
    const literal = plen == n or pbuf[plen] == '$';
    if (fold) foldRunes(pbuf[0..n]);
    var encoded: [pattern_len * utf.UTFmax]u8 = undefined;
    var matcher: ?Matcher = null;
    defer if (matcher) |*m| m.deinit();
    if (!literal) {
        var rebuf: [pattern_len * utf.UTFmax + 2]u8 = undefined;
        const re = try std.fmt.bufPrint(&rebuf, "^{s}$", .{encode(&encoded, pbuf[0..n])});
        var message: Str = undefined;
        matcher = Matcher.initDiagnostic(alloc, re, .{ .libregexp = true }, &message) catch |err| {
            if (err == error.InvalidPattern) std.debug.print("regerror: {s}\n", .{message});
            return err;
        };
    }
    const exact = pbuf[0..plen];
    var pre: [pattern_len]u21 = undefined;
    const prefix = pre[0..plen];
    @memcpy(prefix, exact);
    if (!fold) foldRunes(prefix);
    // A failed locate preserves the old address. A scan which found
    // the prefix but no complete matches clears it.
    var reader = std.Io.Reader.fixed(index);
    var input = Biobuf{ .reader = &reader };
    reader.seek = locate(&input, prefix, trace) orelse return error.NoMatch;
    offsets.clearRetainingCapacity();
    var buf: [field_len]u21 = undefined;
    while (field(&input, &buf)) |key| {
        if (fold) foldRunes(key);
        const hit = if (matcher) |*m| try m.matches(encode(&encoded, key)) else std.mem.eql(u21, exact, key);
        if (!hit and prefix.len != 0) {
            if (!fold) foldRunes(key);
            if (std.mem.order(u21, prefix, key) == .lt and
                (literal or !std.mem.startsWith(u21, key, prefix))) break;
        }
        const value = field(&input, &buf) orelse break;
        if (hit) {
            var pos: usize = 0;
            for (value) |b| {
                if (b < '0' or b > '9') break;
                pos = pos *% 10 +% (b - '0');
            }
            try offsets.append(alloc, pos);
        }
    }
    if (offsets.items.len == 0) return error.NoMatch;
    std.mem.sort(usize, offsets.items, {}, std.sort.asc(usize));
    var used: usize = 0;
    for (offsets.items) |pos| {
        if (used > 0 and offsets.items[used - 1] == pos) continue;
        offsets.items[used] = pos;
        used += 1;
    }
    offsets.items.len = used;
}

test "dictionary exact searches compare decoded runes and preserve case" {
    const index = "a\t0\nCafé\t3\ncafe\x00tail\t4\n\x80\t7\n\xff\t5\n";
    const a = std.testing.allocator;
    var offsets: std.ArrayList(usize) = .empty;
    defer offsets.deinit(a);
    try search(a, index, "Café", false, false, &offsets);
    try std.testing.expectEqualSlices(usize, &.{3}, offsets.items);
    try search(a, index, "cafe", true, false, &offsets);
    try std.testing.expectEqualSlices(usize, &.{ 3, 4 }, offsets.items);
    try search(a, index, "�", false, false, &offsets);
    try std.testing.expectEqualSlices(usize, &.{ 5, 7 }, offsets.items);
    try search(a, index, "\xff", false, false, &offsets);
    try std.testing.expectEqualSlices(usize, &.{ 5, 7 }, offsets.items);
}
