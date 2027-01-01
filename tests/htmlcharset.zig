const std = @import("std");
const html = @import("html");
const t = std.testing;

extern fn toStr([*]const u8, c_int, c_int) [*]u32;
extern fn fromStr([*]const u32, c_int, c_int) [*]u8;
const Item = opaque {};
const Doc = opaque {};
extern fn reference([*]const u8, c_int, c_int, c_int, **Doc) ?*Item;
extern fn successor(*Item) ?*Item;
extern fn itemtag(*Item) c_int;
extern fn itemstate(*Item) u32;
extern fn itemtext(*Item) [*:0]const u32;
extern fn fontid(*Item) c_int;
extern fn spacerkind(*Item) c_int;
extern fn freeitems(?*Item) void;
extern fn freedocinfo(*Doc) void;

test "libhtml counted string conversion" {
    const runes = [_]u32{ 'A', 0, 127, 128, 159, 160, 255, 256, 0x20ac, 0x1f600 };
    for ([_]html.Encoding{ .ascii, .latin1, .utf8 }) |encoding| {
        const charset = @backingInt(encoding);
        const bytes = try html.fromStr(t.allocator, &runes, encoding);
        defer t.allocator.free(bytes);
        const expected = fromStr(&runes, runes.len, charset);
        defer std.c.free(expected);
        try t.expectEqualSlices(u8, expected[0 .. bytes.len + 1], bytes[0 .. bytes.len + 1]);
        const decoded = try html.toStr(t.allocator, bytes, encoding);
        defer t.allocator.free(decoded);
        const original = toStr(bytes.ptr, @intCast(bytes.len), charset);
        defer std.c.free(original);
        try t.expectEqualSlices(u32, original[0 .. runes.len + 1], decoded[0 .. decoded.len + 1]);
    }
}

fn check(input: []const u8, encoding: html.Encoding, plain: bool) !void {
    var doc = if (plain) try html.parseplain(t.allocator, input, "s", encoding) else try html.parsehtml(t.allocator, input, "s", encoding);
    defer doc.deinit();
    const padded = try std.mem.concat(t.allocator, u8, &.{ input, "\x00\x00\x00\x00" });
    defer t.allocator.free(padded);
    var info: *Doc = undefined;
    const head = reference(padded.ptr, @intCast(input.len), @backingInt(encoding), @intFromBool(plain), &info);
    defer freedocinfo(info);
    defer freeitems(head);
    var expected = head;
    var current = doc.items;
    while (expected) |it| : (expected = successor(it)) {
        const actual = current orelse return error.MissingItem;
        try t.expectEqual(itemstate(it), actual.state);
        switch (itemtag(it)) {
            0 => {
                try t.expect(actual.data == .text);
                try t.expectEqual(fontid(it), actual.data.text.fnt);
                const text = try html.fromStr(t.allocator, std.mem.span(itemtext(it)), .utf8);
                defer t.allocator.free(text);
                try t.expectEqualStrings(text, actual.data.text.s);
            },
            6 => {
                try t.expect(actual.data == .spacer);
                try t.expectEqual(spacerkind(it), @backingInt(actual.data.spacer));
            },
            else => return error.UnexpectedItem,
        }
        current = actual.next;
    }
    try t.expect(current == null);
}

test "libhtml lexer character sets and literal input" {
    var high: [129]u8 = undefined;
    for (&high, 127..) |*c, i| c.* = @intCast(i);
    for ([_]bool{ true, false }) |plain| {
        try check(&high, .latin1, plain);
        try check(&high, .ascii, plain);
        try check("<b>&amp; λ</b>\r\nx\ty\x01\rz\x00end", .utf8, plain);
        try check("\x00<\x00b\x00>\x03\xbb\x00<\x00/\x00b\x00>\x00", .unicode, plain);
        try check("ab\xc2\xa0cd\nend\xe2\x82", .utf8, plain);
    }
    try check("\n   \nA  \nB\tZ  \n\nC\t\tend", .utf8, true);
}
