const std = @import("std");
const utf = @import("utf.zig");
const Str = []const u8;
const Alloc = std.mem.Allocator;
const Paths = std.ArrayList(Str);

// Mark only unquoted metacharacters. Literal stars in a variable value
// must survive expansion even when concatenated with a wildcard.
const marker = 1;
pub fn mark(a: Alloc, s: Str) !Str {
    if (std.mem.findAny(u8, s, "*?[") == null) return s;
    var buf: std.ArrayList(u8) = .empty;
    var quoted = false;
    for (s, 0..) |c, i| {
        if (c == '\'') quoted = !quoted;
        if (!quoted and std.mem.findScalar(u8, "*?[", c) != null and !(c == '*' and (std.mem.endsWith(u8, s[0..i], "$") or std.mem.endsWith(u8, s[0..i], "$#") or std.mem.endsWith(u8, s[0..i], "$\"")))) try buf.append(a, marker);
        try buf.append(a, c);
    }
    return buf.items;
}
fn rune(s: Str, at: *usize) u21 {
    const r = utf.decode(s[at.*..]).?;
    at.* += r.width;
    return r.value;
}
fn atom(pat: Str, at: *usize, ch: u21) bool {
    if (at.* >= pat.len) return false;
    if (pat[at.*] != marker) return rune(pat, at) == ch;
    at.* += 1;
    if (at.* == pat.len) return false;
    const op = pat[at.*];
    at.* += 1;
    if (op == '?') return true;
    if (op != '[') return false;
    const invert = at.* < pat.len and pat[at.*] == '~';
    if (invert) at.* += 1;
    var hit = false;
    while (at.* < pat.len and pat[at.*] != ']') {
        if (pat[at.*] == marker and at.* + 1 < pat.len) at.* += 1;
        const lo = rune(pat, at);
        var hi = lo;
        if (at.* + 1 < pat.len and pat[at.*] == '-') {
            at.* += 1;
            hi = rune(pat, at);
        }
        if (ch >= @min(lo, hi) and ch <= @max(lo, hi)) hit = true;
    }
    if (at.* == pat.len) return false;
    at.* += 1;
    return hit != invert;
}
pub fn matches(pat: Str, s: Str) bool {
    var p: usize = 0;
    var i: usize = 0;
    var restart: ?usize = null;
    var mark_at: usize = 0;
    while (i < s.len) {
        if (std.mem.startsWith(u8, pat[p..], "\x01*")) {
            p += 2;
            restart = p;
            mark_at = i;
        } else if (!atom(pat, &p, rune(s, &i))) {
            p = restart orelse return false;
            _ = rune(s, &mark_at);
            i = mark_at;
        }
    }
    while (std.mem.startsWith(u8, pat[p..], "\x01*")) p += 2;
    return p == pat.len;
}
fn less(_: void, a: Str, b: Str) bool {
    return std.mem.lessThan(u8, a, b);
}
const Walker = struct {
    a: Alloc,
    io: std.Io,
    cwd: Str,
    list: *Paths,
    fn walk(w: Walker, prefix: Str, pattern: Str, depth: usize) !void {
        if (depth > 256) return error.PatternTooDeep;
        const i = std.mem.findScalar(u8, pattern, marker) orelse {
            const name = try std.mem.concat(w.a, u8, &.{ prefix, pattern });
            const path = try std.fs.path.resolve(w.a, &.{ w.cwd, name });
            std.Io.Dir.cwd().access(w.io, path, .{}) catch return;
            try w.list.append(w.a, name);
            return;
        };
        const start = if (std.mem.findScalarLast(u8, pattern[0..i], '/')) |j| j + 1 else 0;
        const end = if (std.mem.findScalar(u8, pattern[i..], '/')) |j| i + j else pattern.len;
        const base = try std.mem.concat(w.a, u8, &.{ prefix, pattern[0..start] });
        const path = if (base.len == 0) w.cwd else try std.fs.path.resolve(w.a, &.{ w.cwd, base });
        var dir = std.Io.Dir.cwd().openDir(w.io, path, .{ .iterate = true }) catch return;
        defer dir.close(w.io);
        var it = dir.iterate();
        while (try it.next(w.io)) |entry| {
            if (!matches(pattern[start..end], entry.name)) continue;
            const name = try std.mem.concat(w.a, u8, &.{ base, entry.name });
            if (end == pattern.len) try w.list.append(w.a, name) else if (end + 1 != pattern.len or entry.kind == .directory) try w.walk(name, pattern[end..], depth + 1);
        }
    }
};
pub fn expand(a: Alloc, io: std.Io, cwd: Str, pattern: Str, list: *Paths) !void {
    if (std.mem.findScalar(u8, pattern, marker) == null) return list.append(a, pattern);
    const n = list.items.len;
    const walker = Walker{ .a = a, .io = io, .cwd = cwd, .list = list };
    try walker.walk("", pattern, 0);
    if (n == list.items.len) try list.append(a, try std.mem.replaceOwned(u8, a, pattern, "\x01", "")) else std.mem.sortUnstable(Str, list.items[n..], {}, less);
}
