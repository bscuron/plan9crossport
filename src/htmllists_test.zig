// Text and packed item states from plan9port libhtml's parsehtml.
const std = @import("std");
const t = std.testing;
const h = @import("htmlitems.zig");
const Str = []const u8;

fn check(input: Str, expected: []const Str, states: []const u32) !void {
    var doc = try h.parsehtml(t.allocator, input, "", .utf8);
    defer doc.deinit();
    var it = doc.items;
    for (expected, 0..) |s, i| {
        const item = it orelse return error.MissingListItem;
        try t.expectEqualStrings(s, item.data.text.s);
        try t.expectEqual(states[if (states.len == 1) 0 else i], item.state);
        it = item.next;
    }
    try t.expect(it == null);
}

test "libhtml original nested list counter and indent stacks" {
    try check("<ol start=3><li>A<li>B<ol type=a><li>nested<li>next</ol>here<li>C</ol>done", &.{ "3.", "A", "4.", "B", "a.", "nested", "a.", "next", "here", "2.", "C", "done" }, &.{ 0x84000109, 0x04000100, 0x84000109, 0x04000100, 0xc4000209, 0x04000200, 0x84000209, 0x04000200, 0xc4000100, 0x84000109, 0x04000100, 0xc4000000 });
}

test "libhtml list marker overrides and numeric boundaries" {
    try check("<ol type=A><li><li><li value=26><li><li><li value=53><li type=a value=1><li></ol>", &.{ "A.", "a.", "a.", "Aa.", "aa.", "Aa.", "a.", "a." }, &.{0x84000109});
    try check("<ol start=-2><li><li><li><li><li value=0004><li type=I><li type=i value=14><li><li></ol>", &.{ "-2.", "-1.", "0.", "1.", "4.", "V.", "xiv.", "xv.", "xv." }, &.{0x84000109});
}

test "libhtml bullet glyphs, blockquote indentation and whitespace" {
    try check("<blockquote><ul type=circle><li> hi <li type=square><b> bold </b><li>text</ul></blockquote>tail", &.{ "∘", "hi", "∎", "bold", "∎", "text", "tail" }, &.{ 0x84000207, 0x04000200, 0x84000207, 0x04000200, 0x84000207, 0x04000200, 0xc4000000 });
    try check("<menu><li>test</menu><dir><li>dir</dir>", &.{ "•", "test", "•", "dir" }, &.{ 0x84000107, 0x04000100, 0xc4000107, 0x04000100 });
}

test "libhtml definition terms hang across multiple items" {
    try check("<dl><dt>A<i>i</i><dd>B<dl><dt>C<dd>D</dl><dt>E<dd>F</dl>", &.{ "A", "i", "B", "C", "D", "E", "F" }, &.{ 0x8400010a, 0x0400010a, 0x84000100, 0xc400020a, 0x84000200, 0xc400010a, 0x84000100 });
}

test "libhtml list counter stack stops at Nestmax" {
    var tags: [42][4]u8 = @splat("<li>".*);
    const input = try std.mem.concat(t.allocator, u8, &.{ "<ol>", std.mem.asBytes(&tags), "</ol>" });
    defer t.allocator.free(input);
    var doc = try h.parsehtml(t.allocator, input, "", .utf8);
    defer doc.deinit();
    var last = doc.items.?;
    while (last.next) |next| last = next;
    try t.expectEqualStrings("40.", last.data.text.s);
}
