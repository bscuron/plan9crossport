// Plain TeX patterns from the pinned Plan 9 distribution. Only indices and
// exceptions need dynamic storage. Pattern strings point into the table.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Str = []const u8;
const Patterns = @This();
const data = @import("hydata.zig");
const Bucket = std.ArrayList(Str);
buckets: []Bucket = &.{},
tex: bool = true,
threshold: i64 = 160,
exceptions: std.StringHashMapUnmanaged(Str) = .empty,

fn key(a: u8, b: u8) usize {
    const i: usize = if (a == '.') 26 else a - 'a';
    const j: usize = if (b == '.') 26 else b - 'a';
    return i * 27 + j;
}

fn load(p: *Patterns, a: Allocator) !void {
    p.buckets = try a.alloc(Bucket, 27 * 27);
    @memset(p.buckets, .empty);
    var lines = std.mem.tokenizeScalar(u8, @embedFile("hyphen.tex"), '\n');
    while (lines.next()) |line| if (std.mem.startsWith(u8, line, "\\patterns{")) break;
    while (lines.next()) |line| {
        if (line[0] == '}') break;
        var first: ?u8 = null;
        for (line) |c| {
            if (std.ascii.isDigit(c)) continue;
            if (first) |x| {
                try p.buckets[key(x, c)].append(a, line);
                break;
            }
            first = c;
        }
    }
}

pub fn add(p: *Patterns, a: Allocator, input: Str) !void {
    var words = std.mem.tokenizeAny(u8, input, " \t");
    while (words.next()) |word| {
        const bare = try a.alloc(u8, word.len);
        var n: usize = 0;
        for (word) |c| {
            if (c == '-') continue;
            bare[n] = std.ascii.toLower(c);
            n += 1;
        }
        try p.exceptions.put(a, bare[0..n], word);
    }
}

// out[i] marks a possible break before word[i].
pub fn breaks(p: *Patterns, a: Allocator, word: Str, out: []bool) !void {
    if (word.len < 5 or word.len > 498) return;
    if (p.exception(word, out)) return;
    if (p.tex) {
        try p.texBreaks(a, word, out);
        if (std.mem.findScalar(bool, out, true) != null) return;
    }
    const end = p.suffix(word, out) orelse return;
    p.digrams(word, end, out);
}

fn exception(p: *Patterns, word: Str, out: []bool) bool {
    const plural = if (word[word.len - 1] == 's') p.exceptions.get(word[0 .. word.len - 1]) else null;
    if (p.exceptions.get(word) orelse plural) |entry| {
        var i: usize = 0;
        for (entry) |c| {
            if (c != '-') i += 1 else if (i < word.len) {
                out[i] = true;
            }
        }
        return true;
    }
    return false;
}

fn texBreaks(p: *Patterns, a: Allocator, word: Str, out: []bool) !void {
    if (p.buckets.len == 0) try p.load(a);
    var spaced: [500]u8 = undefined;
    const s = spaced[0 .. word.len + 2];
    s[0] = '.';
    @memcpy(s[1..][0..word.len], word);
    s[s.len - 1] = '.';
    var score: [501]u8 = @splat(0);
    for (0..s.len - 1) |i| {
        next: for (p.buckets[key(s[i], s[i + 1])].items) |pattern| {
            var j = i;
            for (pattern) |c| {
                if (std.ascii.isDigit(c)) continue;
                if (j == s.len or c != s[j]) continue :next;
                j += 1;
            }
            j = i;
            for (pattern) |c| {
                if (std.ascii.isDigit(c)) score[j] = @max(score[j], c - '0') else j += 1;
            }
        }
    }
    for (2..word.len - 2) |i| out[i] = score[i + 1] & 1 != 0;
}

test "patterns and explicit exceptions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var p: Patterns = .{};
    var flags: [9]bool = @splat(false);
    try p.breaks(a, "wonderful", &flags);
    try std.testing.expect(flags[6]);
    try p.add(a, "wond-erful");
    flags = @splat(false);
    try p.breaks(a, "wonderful", &flags);
    try std.testing.expect(flags[4] and !flags[6]);
}

fn lastVowel(s: Str) ?usize {
    return std.mem.findLastAny(u8, s, "aeiouy");
}

// Remove suffixes from right to left. A high bit marks a division,
// 0x40 removes a suffix without a break, 0x20 stops further stripping.
fn suffix(p: *Patterns, word: Str, out: []bool) ?usize {
    var end = word.len;
    while (end > 0) {
        var records = data.suffixes[word[end - 1] - 'a'];
        const before = end;
        next: while (records[0] != 0) {
            const flags = records[0];
            const n: usize = flags & 15;
            const rec = records[0..n];
            records = records[n..];
            if (n > end) continue;
            const base = end - n;
            for (rec[1..], 0..) |ch, i| {
                if (word[base + i] != ch & 0x7f) continue :next;
            }
            var i = n;
            while (i != 0) {
                i -= 1;
                const code = if (i == n - 1) flags else rec[i + 1];
                if (code & 0x80 == 0) continue;
                end = base + i;
                if (flags & 0x40 != 0) continue;
                if (lastVowel(word[0..end]) == null) return end;
                out[end] = true;
            }
            if (flags & 0x20 != 0 or end == 0) return end;
            if (p.exception(word[0..end], out[0..end])) return null;
            break;
        }
        if (end == before) break;
    }
    return end;
}

fn scorePair(table: Str, first: u8, second: u8) i64 {
    const row: usize = first - 'a';
    const col: usize = second - 'a';
    const byte = table[row * 13 + col / 2];
    return if (col & 1 == 0) byte >> 4 else byte & 15;
}

// Evaluate adjacent letter pairs around each potential break between vowels.
fn digrams(p: *Patterns, word: Str, end: usize, out: []bool) void {
    var right = lastVowel(word[0..end]) orelse return;
    while (lastVowel(word[0..right])) |left| {
        var best: i64 = 0;
        var cut: usize = 0;
        for (left..right) |i| {
            if (i + 2 >= word.len) break;
            const first = if (i == 0) scorePair(&data.bxh, 'a', word[0]) else scorePair(if (i == 1) &data.bxxh else &data.xxh, word[i - 1], word[i]);
            const score = first * scorePair(&data.xhx, word[i], word[i + 1]) * scorePair(&data.hxx, word[i + 1], word[i + 2]);
            if (score > best) {
                best = score;
                cut = i + 1;
            }
        }
        if (cut > 0 and best > p.threshold) out[cut] = true;
        right = left;
    }
}
