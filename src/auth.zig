// Plain-text attribute syntax from libauth/attr.c.
const std = @import("std");
const fields = @import("fields.zig");
const fmt = @import("format.zig");
const utf = @import("utf.zig");
const Str = []const u8;

pub const Attr = struct {
    kind: enum { nameval, query, default } = .nameval,
    name: ?Str,
    val: Str = "",
};

/// The result and its decoded strings live in the caller's arena.
/// Tokenization precedes splitting, so the first '=' wins even in quotes.
pub fn parseattr(arena: std.mem.Allocator, text: ?Str) ![]const Attr {
    const input = std.mem.sliceTo(text orelse return &.{}, 0);
    const copy = try arena.dupe(u8, input);
    var tokens: [256]Str = undefined;
    const n = fields.tokenize(copy, &tokens);
    const attrs = try arena.alloc(Attr, n);
    for (attrs, tokens[0..n]) |*attr, word| {
        // The original parser leaves ':' in the name of a ':=' pair.
        attr.* = if (std.mem.cutScalar(u8, word, '=')) |pair|
            .{ .name = pair[0], .val = pair[1] }
        else if (std.mem.endsWith(u8, word, "?"))
            .{ .kind = .query, .name = word[0 .. word.len - 1] }
        else
            .{ .name = word };
    }

    // Discard only answered queries. Keep repeated values and repeated
    // unanswered questions in their original order.
    var kept: usize = 0;
    next: for (attrs) |attr| {
        if (attr.kind == .query) {
            for (attrs) |other| {
                if (other.kind != .query and std.mem.eql(u8, other.name.?, attr.name.?)) continue :next;
            }
        }
        attrs[kept] = attr;
        kept += 1;
    }
    return attrs[0..kept];
}

/// Render a %A field using the original bounded %q conversions. Its first
/// space and final NUL occupy two bytes of the 8192-byte scratch buffer.
pub fn attrfmt(out: *std.Io.Writer, field: utf.StringFormat, attrs: []const Attr) !void {
    var buf: [8192]u8 = undefined;
    var used: usize = 0;
    for (attrs) |attr| {
        const name = attr.name orelse continue;
        const pattern = switch (attr.kind) {
            .query => " %q?",
            .nameval => " %q=%q",
            .default => " %q:=%q",
        };
        used += try fmt.snprint(buf[used..], pattern, &.{ .{ .str = name }, .{ .str = attr.val } });
        if (used == buf.len - 1) break;
    }
    try field.fmtstrcpy(out, buf[@min(used, 1)..used]);
}

pub const _parseattr = parseattr;
pub const _attrfmt = attrfmt;

test "attribute query cleanup and rc quoting match libauth" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]struct { ?Str, Str }{
        .{ null, "" },
        .{ "", "" },
        .{ "color? size? color=blue color=red color? size?", "size? color=blue color=red size?" },
        .{ "flag empty= =blank ? tag:=paper tag?", "flag='' empty='' ''=blank tag:=paper tag?" },
        .{ "word? word", "word=''" },
        .{ "a='with spaces' 'a b'=x 'long name'? author='O''Neil' a=b=c?", "a='with spaces' 'a b'=x 'long name'? author='O''Neil' a=b=c?" },
        .{ "tag='unterminated text", "tag='unterminated text'" },
        .{ "x=λ\tword?\ny=two\x00ignored", "x=λ word? y=two" },
    };
    for (cases) |case| {
        const attrs = try parseattr(a, case[0]);
        var buf: [256]u8 = undefined;
        var out = std.Io.Writer.fixed(&buf);
        try attrfmt(&out, .{}, attrs);
        try t.expectEqualStrings(case[1], out.buffered());
    }
    const attrs = try parseattr(a, "tag:=paper tag?");
    try t.expectEqual(.nameval, attrs[0].kind);
    try t.expectEqualStrings("tag:", attrs[0].name.?);
    try t.expectEqual(.query, attrs[1].kind);
}

test "explicit default attributes and outer field widths" {
    const t = std.testing;
    const attrs = [_]Attr{
        .{ .name = null },
        .{ .kind = .default, .name = "color shade", .val = "red fox" },
    };
    var buf: [80]u8 = undefined;
    var out = std.Io.Writer.fixed(&buf);
    try attrfmt(&out, .{}, &attrs);
    try t.expectEqualStrings("'color shade':='red fox'", out.buffered());
    out.end = 0;
    try attrfmt(&out, .{ .width = 18, .precision = 6 }, &attrs);
    try t.expectEqualStrings("            'color", out.buffered());
}

test "attribute token and formatted output limits" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var input = std.Io.Writer.Allocating.init(a);
    for (0..257) |i| try input.writer.print("label{d} ", .{i});
    const attrs = try parseattr(a, input.written());
    try t.expectEqual(256, attrs.len);
    try t.expectEqualStrings("label255", attrs[255].name.?);

    var value: [8500]u8 = @splat('y');
    value[1] = ' ';
    var buf: [8192]u8 = undefined;
    var out = std.Io.Writer.fixed(&buf);
    try attrfmt(&out, .{}, &.{.{ .name = "x", .val = &value }});
    try t.expectEqual(8190, out.end);
    try t.expectEqualStrings("x='y ", buf[0..5]);
    try t.expectEqual('\'', buf[out.end - 1]);
}
