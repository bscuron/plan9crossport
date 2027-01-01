// Search the folded, two-field index as in plan9port src/cmd/dict/dict.c.
const std = @import("std");
const utf = @import("utf.zig");
const Matcher = @import("regexp.zig").Matcher;
const Str = []const u8;

fn folded(buf: []u8, s: Str) !Str {
    const latin = "aaaaaaaceeeeiiiidnooooo\x00ouuuuy\x00\x00" ++ "aaaaaaaceeeeiiiidnooooo\x00ouuuuy\x00y";
    var w = std.Io.Writer.fixed(buf);
    var text = s;
    while (utf.decode(text)) |r| {
        var c = r.value;
        if (c >= 0xc0 and c <= 0xff and latin[c - 0xc0] != 0) c = latin[c - 0xc0];
        if (c >= 'A' and c <= 'Z') c += 32;
        try utf.write(&w, c);
        text = text[r.width..];
    }
    return w.buffered();
}

fn field(text: *Str) ?Str {
    var i: usize = 0;
    for (0..200) |_| {
        const r = utf.decode(text.*[i..]) orelse return null;
        if (r.value == '\t' or r.value == '\n') {
            const value = std.mem.sliceTo(text.*[0..i], 0);
            text.* = text.*[i + 1 ..];
            return value;
        }
        i += r.width;
    }
    std.debug.print("dict: word too long\n", .{});
    return null;
}

fn nextLine(index: Str, offset: usize) usize {
    const n = std.mem.findScalar(u8, index[offset..], '\n') orelse return index.len;
    return offset + n + 1;
}

fn locate(index: Str, prefix: Str, trace: bool) !?usize {
    if (prefix.len == 0) return 0;
    var buf: [800]u8 = undefined;
    var bot: usize = 0;
    var top = index.len;
    if (trace) std.debug.print("locate looking for prefix {s}\n", .{prefix});
    while (true) {
        const estimate = bot + (top - bot) / 2;
        const mid = nextLine(index, estimate);
        if (trace) std.debug.print("bot={d}, mid={d}->{d}, top={d}\n", .{ bot, estimate, mid, top });
        if (mid == top) break;
        var rest = index[mid..];
        const key = field(&rest) orelse break;
        if (trace) std.debug.print("key={f}\n", .{utf.fmtString(key)});
        if (std.mem.order(u8, prefix, try folded(&buf, key)) == .gt) bot = mid else top = mid;
    }
    // seeknextline advances even when bot is zero. The first index row
    // is only examined for expressions without a literal prefix.
    while (bot < top) {
        bot = nextLine(index, bot);
        var rest = index[bot..];
        const key = field(&rest) orelse break;
        if (trace) std.debug.print("key={f}\n", .{utf.fmtString(key)});
        const lower = try folded(&buf, key);
        if (std.mem.startsWith(u8, lower, prefix)) return bot;
        if (std.mem.order(u8, lower, prefix) == .gt) break;
    }
    return null;
}

fn prefixLength(pattern: Str) usize {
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
    if (pattern.len > 296) {
        std.debug.print("dict: pattern too big\n", .{});
        return error.PatternTooLong;
    }
    var pbuf: [900]u8 = undefined;
    var rebuf: [902]u8 = undefined;
    const plen = prefixLength(pattern);
    const literal = plen == pattern.len or pattern[plen] == '$';
    var matcher: ?Matcher = null;
    defer if (matcher) |*m| m.deinit();
    if (!literal) {
        const re = try std.fmt.bufPrint(&rebuf, "^{s}$", .{if (fold) try folded(&pbuf, pattern) else pattern});
        var message: Str = undefined;
        matcher = Matcher.initDiagnostic(alloc, re, .{ .libregexp = true }, &message) catch |err| {
            if (err == error.InvalidPattern) std.debug.print("regerror: {s}\n", .{message});
            return err;
        };
    }
    const prefix = try folded(&pbuf, pattern[0..plen]);
    const exact = if (fold) prefix else pattern[0..plen];
    // A failed locate preserves the old address. A scan which found
    // the prefix but no complete matches clears it.
    const start = try locate(index, prefix, trace) orelse return error.NoMatch;
    offsets.clearRetainingCapacity();
    var text = index[start..];
    var buf: [800]u8 = undefined;
    while (field(&text)) |key| {
        const lower = try folded(&buf, key);
        const candidate = if (fold) lower else key;
        const hit = if (matcher) |*m| try m.matches(candidate) else std.mem.eql(u8, exact, candidate);
        if (!hit and prefix.len != 0 and std.mem.order(u8, prefix, lower) == .lt and
            (literal or !std.mem.startsWith(u8, lower, prefix))) break;
        const value = field(&text) orelse break;
        if (hit) {
            var pos: usize = 0;
            for (value) |b| {
                if (!std.ascii.isDigit(b)) break;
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
