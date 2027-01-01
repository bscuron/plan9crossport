const std = @import("std");
const p9 = @import("plan9");
const t = std.testing;
const Cstr = [*:0]const u8;

extern fn getfields([*:0]u8, [*]Cstr, c_int, c_int, Cstr) c_int;
extern fn gettokens([*:0]u8, [*]Cstr, c_int, Cstr) c_int;
extern fn tokenize([*:0]u8, [*]Cstr, c_int) c_int;
extern fn quotestrdup(Cstr) [*:0]u8;
extern fn unquotestrdup(Cstr) [*:0]u8;
extern fn needsrcquote(c_int) c_int;

test "lib9 byte quoting and bounded splitting" {
    for (0..256) |c| try t.expectEqual(needsrcquote(@intCast(c)) != 0, p9.quote.needsrcquote(@intCast(c)));
    const subjects = [_][:0]const u8{
        "",                 " ",          "a",                      "ab''c", "don''t", "'don''t' 'next'", " 'xx", "a\t''\n", "a,b,,c,",
        "'x,y',abc",
        "α,β,γ",
        "λfooλλbar",
        "x'y z'foo\t\tbar", "one\r\ntwo", "#alice#bob##charles###",
    };
    for (subjects) |text| {
        const quoted = quotestrdup(text);
        defer std.c.free(quoted);
        const plain = unquotestrdup(text);
        defer std.c.free(plain);
        const q = try p9.quote.quotestrdup(t.allocator, text, null);
        defer t.allocator.free(q);
        const u = try p9.quote.unquotestrdup(t.allocator, text);
        defer t.allocator.free(u);
        try t.expectEqualStrings(std.mem.span(quoted), q);
        try t.expectEqualStrings(std.mem.span(plain), u);
        for ([_][:0]const u8{ " \t\r\n", ",", "#", "λ" }) |set| {
            var expected: [6]Cstr = undefined;
            var got: [6][]const u8 = undefined;
            for (0..7) |n| {
                for (0..4) |mode| {
                    const original = try t.allocator.dupeSentinel(u8, text, 0);
                    defer t.allocator.free(original);
                    const copy = try t.allocator.dupe(u8, text);
                    defer t.allocator.free(copy);
                    const len: usize = @intCast(switch (mode) {
                        0, 1 => getfields(original, &expected, @intCast(n), @intCast(mode), set),
                        2 => gettokens(original, &expected, @intCast(n), set),
                        else => tokenize(original, &expected, @intCast(n)),
                    });
                    const count = switch (mode) {
                        0, 1 => p9.fields.getfields(copy, got[0..n], mode == 1, set),
                        2 => p9.fields.gettokens(copy, got[0..n], set),
                        else => p9.fields.tokenize(copy, got[0..n]),
                    };
                    try t.expectEqual(len, count);
                    for (0..len) |i| try t.expectEqualStrings(std.mem.span(expected[i]), got[i]);
                    try t.expectEqualStrings(original, copy);
                }
            }
        }
    }
}
