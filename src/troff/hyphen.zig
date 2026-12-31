// Plain TeX patterns from the pinned Plan 9 distribution. Only indices and
// exceptions need dynamic storage. Pattern strings point into the table.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Str = []const u8;
const Patterns = @This();
const Bucket = std.ArrayList(Str);
buckets: []Bucket = &.{},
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
    const plural = if (word[word.len - 1] == 's') p.exceptions.get(word[0 .. word.len - 1]) else null;
    if (p.exceptions.get(word) orelse plural) |exception| {
        var i: usize = 0;
        for (exception) |c| {
            if (c != '-') i += 1 else if (i < word.len) {
                out[i] = true;
            }
        }
        return;
    }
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
