// Plain-text attribute syntax from libauth/attr.c.
const std = @import("std");
const fields = @import("fields.zig");
const fmt = @import("format.zig");
const utf = @import("utf.zig");
const Str = []const u8;

pub const Attr = struct {
    pub const Kind = enum { nameval, query, default };
    kind: Kind = .nameval,
    name: ?Str,
    val: Str = "",
};

fn clone(arena: std.mem.Allocator, attr: Attr) !Attr {
    return .{
        .kind = attr.kind,
        .name = if (attr.name) |name| try arena.dupe(u8, std.mem.sliceTo(name, 0)) else null,
        .val = try arena.dupe(u8, std.mem.sliceTo(attr.val, 0)),
    };
}

/// Prepend one attribute, duplicating its name and value. The tail's
/// strings remain in their original arena, just as for a linked list.
pub fn mkattr(arena: std.mem.Allocator, kind: Attr.Kind, name: Str, val: Str, next: []const Attr) ![]Attr {
    const attrs = try arena.alloc(Attr, next.len + 1);
    attrs[0] = try clone(arena, .{ .kind = kind, .name = name, .val = val });
    @memcpy(attrs[1..], next);
    return attrs;
}

/// Copy the full list and all its strings into an independent arena.
pub fn copyattr(arena: std.mem.Allocator, attrs: []const Attr) ![]Attr {
    const copy = try arena.alloc(Attr, attrs.len);
    for (copy, attrs) |*dst, src| dst.* = try clone(arena, src);
    return copy;
}

fn named(attr: Attr, name: Str) bool {
    const key = attr.name orelse return false;
    return std.mem.eql(u8, std.mem.sliceTo(key, 0), std.mem.sliceTo(name, 0));
}

/// Remove every matching attribute in place, including unanswered queries.
/// Discarded strings are released with the caller's arena.
pub fn delattr(attrs: []Attr, name: Str) []Attr {
    var kept: usize = 0;
    for (attrs) |attr| {
        if (named(attr, name)) continue;
        attrs[kept] = attr;
        kept += 1;
    }
    return attrs[0..kept];
}

pub fn findattr(attrs: []const Attr, name: Str) ?*const Attr {
    for (attrs) |*attr| {
        if (attr.kind != .query and named(attr.*, name)) return attr;
    }
    return null;
}

pub fn strfindattr(attrs: []const Attr, name: Str) ?Str {
    const attr = findattr(attrs, name) orelse return null;
    return std.mem.sliceTo(attr.val, 0);
}

/// The result and its decoded strings live in the caller's arena.
/// Tokenization precedes splitting, so the first '=' wins even in quotes.
pub fn parseattr(arena: std.mem.Allocator, text: ?Str) ![]Attr {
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
    for (attrs) |attr| {
        if (attr.kind == .query and findattr(attrs, attr.name.?) != null) continue;
        attrs[kept] = attr;
        kept += 1;
    }
    return attrs[0..kept];
}

/// Render a %A field using the original bounded %q conversions. Its first
/// space and final NUL occupy two bytes of the 8192-byte scratch buffer.
pub fn attrfmt(out: *std.Io.Writer, field: utf.StringFormat, attrs: []const Attr) !void {
    try formatAttrs(out, field, attrs, null);
}

/// Registry handler for libauth's %A. Keep nested %q conversions local to the caller.
pub fn attrConversion(f: *fmt.Fmt) !c_int {
    const arg = try f.nextArg();
    if (arg != .attrs) return error.InvalidArgument;
    try formatAttrs(f.out, f.spec().field, arg.attrs, f.registry);
    return 0;
}

fn formatAttrs(out: *std.Io.Writer, field: utf.StringFormat, attrs: []const Attr, registry: ?*const fmt.Registry) !void {
    var buf: [8192]u8 = undefined;
    var used: usize = 0;
    for (attrs) |attr| {
        const name = attr.name orelse continue;
        const pattern = switch (attr.kind) {
            .query => " %q?",
            .nameval => " %q=%q",
            .default => " %q:=%q",
        };
        const args = [_]fmt.Arg{ .{ .str = name }, .{ .str = attr.val } };
        used += if (registry) |r|
            try r.printBounded(buf[used..], pattern, &args)
        else
            try fmt.snprint(buf[used..], pattern, &args);
        if (used == buf.len - 1) break;
    }
    try field.fmtstrcpy(out, buf[@min(used, 1)..used]);
}

pub const _mkattr = mkattr;
pub const _copyattr = copyattr;
pub const _delattr = delattr;
pub const _findattr = findattr;
pub const _strfindattr = strfindattr;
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

test "attribute construction and copy retain independent names and values" {
    const t = std.testing;
    var destination = std.heap.ArenaAllocator.init(t.allocator);
    defer destination.deinit();
    const copy = blk: {
        var source = std.heap.ArenaAllocator.init(t.allocator);
        defer source.deinit();
        const a = source.allocator();
        var name = "shade".*;
        var val = "ocean".*;
        var attrs = try parseattr(a, "shade=red size? label=first label=second Size=2 empty=");
        attrs = try mkattr(a, .default, &name, &val, attrs);
        attrs = try mkattr(a, .query, &name, "", attrs);
        name[0] = 'X';
        val[0] = 'Y';
        try t.expectEqualStrings("ocean", strfindattr(attrs, "shade").?);
        const result = try copyattr(destination.allocator(), attrs);
        for (attrs, result) |original, item| {
            try t.expect(original.name.?.ptr != item.name.?.ptr);
            if (item.val.len != 0) try t.expect(original.val.ptr != item.val.ptr);
        }
        break :blk result;
    };

    try t.expect(findattr(copy, "shade") == &copy[1]);
    try t.expectEqual(.default, copy[1].kind);
    try t.expectEqualStrings("ocean", strfindattr(copy, "shade").?);
    try t.expectEqualStrings("first", strfindattr(copy, "label").?);
    try t.expectEqualStrings("", strfindattr(copy, "empty").?);
    try t.expect(strfindattr(copy, "size") == null);
    try t.expectEqualStrings("2", strfindattr(copy, "Size").?);

    var attrs = delattr(copy, "shade");
    var buf: [128]u8 = undefined;
    var out = std.Io.Writer.fixed(&buf);
    try attrfmt(&out, .{}, attrs);
    try t.expectEqualStrings("size? label=first label=second Size=2 empty=''", out.buffered());
    attrs = delattr(attrs, "label");
    attrs = delattr(attrs, "size");
    attrs = delattr(attrs, "missing");
    out.end = 0;
    try attrfmt(&out, .{}, attrs);
    try t.expectEqualStrings("Size=2 empty=''", out.buffered());
    attrs = delattr(attrs, "Size");
    attrs = delattr(attrs, "empty");
    try t.expectEqual(0, attrs.len);
    try t.expect(findattr(attrs, "size") == null);
}
