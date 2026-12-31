//! Expand delimited definitions, preserving quoted text and nested arguments.
const std = @import("std");
const Str = []const u8;
const Alloc = std.mem.Allocator;
const Lexer = @import("layout.zig").Lexer;
fn at(s: Str) u8 {
    return if (s.len == 0) 0 else s[0];
}
fn space(s: Str) Str {
    return std.mem.trimStart(u8, s, " \t\r");
}
pub fn body(l: *Lexer) !Str {
    const s = space(l.rest);
    if (s.len < 2) return error.MissingBody;
    const close = if (s[0] == '{') @as(u8, '}') else s[0];
    var level: usize = 0;
    var i: usize = 1;
    while (i < s.len) : (i += 1) {
        if (s[i] == close) {
            if (level == 0) {
                l.rest = s[i + 1 ..];
                return s[1..i];
            }
            level -= 1;
        } else if (s[i] == s[0]) level += 1;
    }
    return error.UnterminatedDefinition;
}
fn arguments(l: *Lexer, args: *[32]Str) !usize {
    if (!l.accept("(")) return 0;
    var n: usize = 0;
    var level: usize = 0;
    const s = l.rest;
    var start: usize = 0;
    var quote = false;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == '\\' and i + 1 < s.len) {
            i += 1;
            continue;
        }
        if (s[i] == '"') quote = !quote;
        if (quote) continue;
        if (level == 0 and (s[i] == ',' or s[i] == ')')) {
            if (n >= args.len) return error.TooManyArguments;
            args[n] = std.mem.trim(u8, s[start..i], " \t");
            n += 1;
            if (s[i] == ')') {
                l.rest = s[i + 1 ..];
                return n;
            }
            start = i + 1;
        } else if (s[i] == '(') level += 1 else if (s[i] == ')') level -= 1;
    }
    return error.UnterminatedArguments;
}
pub const Definitions = struct {
    map: std.StringHashMapUnmanaged(Str) = .empty,
    pub fn expand(self: *Definitions, io: std.Io, a: Alloc, input: Str, depth: usize) !Str {
        if (depth >= 40) return error.RecursionLimit;
        var l = Lexer{ .rest = input };
        var result: std.ArrayList(u8) = .empty;
        while (l.rest.len > 0) {
            const before = l.rest;
            const word = l.take();
            if (word.len == 0) break;
            if (word[0] == ';') {
                try result.appendSlice(a, before[0 .. before.len - l.rest.len]);
                continue;
            }
            const ws = before.len - l.rest.len - word.len;
            try result.appendSlice(a, before[0..ws]);
            if (std.mem.eql(u8, word, "define")) {
                const name = l.take();
                if (name.len == 0) return error.MissingName;
                const text = try body(&l);
                try self.map.put(a, name, text);
            } else if (std.mem.eql(u8, word, "undef")) {
                _ = self.map.remove(l.take());
            } else if (std.mem.eql(u8, word, "copy") and at(l.peek()) == '"') {
                const filename = l.take();
                if (filename.len < 2) return error.BadFilename;
                const content = try std.Io.Dir.cwd().readFileAlloc(io, filename[1 .. filename.len - 1], a, .unlimited);
                try result.appendSlice(a, try self.expand(io, a, content, depth + 1));
            } else if (self.map.get(word)) |text| {
                var args: [32]Str = undefined;
                const n = try arguments(&l, &args);
                var sub: std.ArrayList(u8) = .empty;
                var i: usize = 0;
                while (i < text.len) : (i += 1) {
                    if (text[i] != '$' or i + 1 == text.len or !std.ascii.isDigit(text[i + 1])) {
                        try sub.append(a, text[i]);
                        continue;
                    }
                    const start = i + 1;
                    while (i + 1 < text.len and std.ascii.isDigit(text[i + 1])) i += 1;
                    const index = try std.fmt.parseInt(usize, text[start .. i + 1], 10);
                    if (index > 0 and index <= n) try sub.appendSlice(a, args[index - 1]);
                }
                try result.appendSlice(a, try self.expand(io, a, sub.items, depth + 1));
            } else try result.appendSlice(a, word);
            if (result.items.len > 64 * 1024 * 1024) return error.ExpansionLimit;
        }
        return result.items;
    }
};
test "nested arguments in macro invocation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var defs = Definitions{};
    const result = try defs.expand(std.testing.io, arena.allocator(), "define sym @circle rad $1 at $2@\nsym(.1,(1,2))", 0);
    try std.testing.expectEqualStrings("\ncircle rad .1 at (1,2)", result);
}
