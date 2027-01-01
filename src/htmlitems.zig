// Structured HTML text, links and embedded images from libhtml/build.c.
const std = @import("std");
const html = @import("html.zig");
const Token = html.Item;
const Str = []const u8;
const white = " \t\r\n\x0c\x0b";

pub const Dimen = struct {
    kindspec: u32,
    pub const Kind = enum(u32) { none = 0, pixels = 1 << 29, percent = 2 << 29, relative = 3 << 29 };
    const mask = 3 << 29;

    fn make(kind: Kind, spec: u64) Dimen {
        return .{ .kindspec = @backingInt(kind) | @as(u32, if (spec >= 1 << 29) 0 else @intCast(spec)) };
    }

    pub fn parse(input: Str) Dimen {
        if (std.mem.eql(u8, input, "*")) return make(.relative, 1);
        var rest = input;
        const whole = digits(&rest) orelse return make(.none, 0);
        // libhtml converts thousandths of a unit at 100 dpi.
        var value: u64 = @as(u64, whole) * 1000;
        if (rest.len > 0 and rest[0] == '.') {
            rest = rest[1..];
            var multiplier: u64 = 100;
            while (rest.len > 0 and std.ascii.isDigit(rest[0])) : (rest = rest[1..]) {
                value += (rest[0] - '0') * multiplier;
                multiplier /= 10;
            }
        }
        if (rest.len >= 2) {
            const units = rest[0..2];
            rest = rest[2..];
            const conversions = [_]struct { Str, u64, u64 }{
                .{ "pt", 100, 72 },    .{ "pi", 1200, 72 },  .{ "in", 100, 1 },
                .{ "cm", 10000, 254 }, .{ "mm", 1000, 254 }, .{ "em", 15, 1 },
            };
            for (conversions) |conversion| {
                const unit, const num, const den = conversion;
                if (std.ascii.eqlIgnoreCase(units, unit)) {
                    value = value * num / den;
                    break;
                }
            }
        }
        return make(switch (if (rest.len > 0) rest[0] else 0) {
            '%' => .percent,
            '*' => .relative,
            else => .pixels,
        }, value / 1000);
    }
};

pub fn dimenkind(d: Dimen) Dimen.Kind {
    return @fromBackingInt(@intCast(d.kindspec & Dimen.mask));
}
pub fn dimenspec(d: Dimen) u32 {
    return d.kindspec & ~@as(u32, Dimen.mask);
}

fn digits(rest: *Str) ?u32 {
    if (rest.len == 0 or !std.ascii.isDigit(rest.*[0])) return null;
    var n: u32 = 0;
    while (rest.len > 0 and std.ascii.isDigit(rest.*[0])) : (rest.* = rest.*[1..])
        n = n *| 10 +| (rest.*[0] - '0');
    return n;
}

fn number(tok: Token, attr: Str, default: u32) u32 {
    var value = std.mem.trimStart(u8, tok.attribute(attr) orelse return default, white);
    if (value.len == 0) return default;
    if (value[0] == '+') value = value[1..];
    return digits(&value) orelse 0;
}

pub const Align = enum(u8) { none, left, center, right, justify, char, top, middle, bottom, baseline };

fn alignment(tok: Token, default: Align) Align {
    const value = tok.attribute("align") orelse return default;
    inline for (@typeInfo(Align).@"enum".field_names[1..]) |name| {
        if (std.ascii.eqlIgnoreCase(value, name)) return @field(Align, name);
    }
    return default;
}

pub const IFbrk = 0x80000000;
pub const IFbrksp = 0x40000000;
pub const IFnobrk = 0x20000000;
pub const IFcleft = 0x10000000;
pub const IFcright = 0x08000000;
pub const IFwrap = 0x04000000;
pub const IFsmap = 0x00400000;

pub const Anchor = struct { next: ?*Anchor, index: usize, name: ?Str, href: ?Str, target: usize };
pub const DestAnchor = struct { next: ?*DestAnchor, index: usize, name: Str, item: *Item };
pub const Itext = struct { s: Str, fnt: u8, fg: u32, ul: u8, voff: u8 = 128 };
pub const Irule = struct { alignment: Align, size: u32, noshade: bool, wspec: Dimen };
pub const Map = struct {
    next: ?*Map,
    name: Str,
    areas: ?*Area = null,

    fn finish(m: *Map) void {
        var current = m.areas;
        m.areas = null;
        while (current) |area| {
            current = area.next;
            area.next = m.areas;
            m.areas = area;
        }
    }
};

pub const Area = struct {
    next: ?*Area,
    shape: enum { rect, circle, poly },
    href: ?Str,
    target: usize,
    coords: []const Dimen,
};

pub const Iimage = struct {
    imsrc: Str,
    altrep: ?Str,
    alignment: Align,
    imwidth: u32,
    imheight: u32,
    hspace: u8,
    vspace: u8,
    border: u8,
    ctlid: i32 = -1,
    usemap: ?Str,
    map: ?*Map,
    ismap: bool,
    nextimage: ?*Iimage,
};
pub const Spacer = enum { none, vline, hspace, general };
pub const Item = struct {
    next: ?*Item = null,
    anchorid: usize,
    state: u32,
    data: Data,
    pub const Data = union(enum) {
        text: Itext,
        rule: Irule,
        image: *Iimage,
        float: *Iimage,
        spacer: Spacer,
    };
};

/// Owns all strings and linked lists, including images shared by floating items.
pub const Docinfo = struct {
    arena: std.heap.ArenaAllocator,
    src: Str,
    base: Str,
    doctitle: ?Str = null,
    chset: html.Encoding,
    target: usize = 1,
    items: ?*Item = null,
    anchors: ?*Anchor = null,
    dests: ?*DestAnchor = null,
    images: ?*Iimage = null,
    maps: ?*Map = null,

    pub fn deinit(doc: *Docinfo) void {
        doc.arena.deinit();
        doc.* = undefined;
    }
};

const Builder = struct {
    doc: *Docinfo,
    a: std.mem.Allocator,
    last: ?*Item = null,
    current_map: ?*Map = null,
    anchor: usize = 0,
    serial: usize = 0,
    state: u32 = IFwrap,
    fonts: std.ArrayList(u8) = .empty,
    lines: std.ArrayList(u8) = .empty,
    targets: std.ArrayList(Str) = .empty,

    fn add(b: *Builder, data: Item.Data) !*Item {
        const item = try b.a.create(Item);
        item.* = .{ .anchorid = b.anchor, .state = b.state, .data = data };
        if (b.last) |prev| prev.next = item else b.doc.items = item;
        b.last = item;
        b.state = IFwrap;
        return item;
    }

    fn lineBreak(b: *Builder, space: bool) void {
        b.state |= IFbrk;
        if (b.last) |item| {
            if (space) b.state |= IFbrksp;
            if (item.data == .text) item.data.text.s = std.mem.trimEnd(u8, item.data.text.s, " ");
        }
    }

    fn textItem(b: *Builder, s: Str) !void {
        if (s.len == 0) return;
        if (std.mem.eql(u8, s, " ")) {
            if (b.last) |item| {
                if (item.data == .text and std.mem.endsWith(u8, item.data.text.s, " ")) return;
            }
        }
        _ = try b.add(.{ .text = .{
            .s = s,
            .fnt = b.fonts.getLastOrNull() orelse 2,
            .fg = if (b.anchor != 0) 0xcc else 0,
            .ul = b.lines.getLastOrNull() orelse 0,
        } });
    }

    fn text(b: *Builder, raw: Str) !void {
        const s = try html.decode(b.a, raw, b.doc.chset);
        const buf = try b.a.alloc(u8, s.len);
        var i: usize = 0;
        var start: usize = 0;
        var end: usize = 0;
        var runes: usize = 0;
        var word: usize = 0;
        while (i < s.len) {
            if (std.mem.startsWith(u8, s[i..], "\xc2\xa0")) {
                try b.textItem(buf[start..end]);
                start = end;
                runes = 0;
                word = 0;
                if (b.state & IFbrk == 0) b.state |= IFnobrk;
                _ = try b.add(.{ .spacer = .hspace });
                b.state |= IFnobrk;
                i += 2;
            } else if (std.ascii.isWhitespace(s[i])) {
                if (end > start or (b.last != null and b.state & IFbrk == 0)) {
                    buf[end] = ' ';
                    end += 1;
                    runes += 1;
                }
                word = 0;
                while (i < s.len and std.ascii.isWhitespace(s[i])) i += 1;
            } else {
                const n = @import("utf.zig").decode(s[i..]).?.width;
                @memcpy(buf[end..][0..n], s[i..][0..n]);
                end += n;
                i += n;
                runes += 1;
                word += 1;
            }
            // addtext flushes after whitespace or 101 unbroken runes.
            if (runes >= 100 and (word == 0 or word == 101)) {
                try b.textItem(buf[start..end]);
                start = end;
                word = 0;
                runes = 0;
            }
        }
        try b.textItem(buf[start..end]);
    }

    fn attr(b: *Builder, tok: Token, key: Str) !?Str {
        const value = tok.attribute(key) orelse return null;
        if (value.len == 0) return null;
        return try html.decode(b.a, value, b.doc.chset);
    }

    fn url(b: *Builder, tok: Token, key: Str) !?Str {
        const value = try b.attr(tok, key) orelse return null;
        if (std.mem.findAny(u8, value, white) == null) return value;
        const buf = try b.a.alloc(u8, value.len);
        var n: usize = 0;
        for (value) |c| {
            if (std.ascii.isWhitespace(c)) continue;
            buf[n] = c;
            n += 1;
        }
        return buf[0..n];
    }

    fn target(b: *Builder, tok: Token) !usize {
        const value = try b.attr(tok, "target") orelse return b.doc.target;
        for ([_]Str{ "_top", "_self", "_parent", "_blank" }, 0..) |name, i| if (std.mem.eql(u8, value, name)) return i;
        for (b.targets.items, 4..) |name, i| if (std.mem.eql(u8, value, name)) return i;
        try b.targets.append(b.a, value);
        return b.targets.items.len + 3;
    }

    fn link(b: *Builder, name: ?Str, href: ?Str, frame: usize) !void {
        const a = try b.a.create(Anchor);
        b.serial += 1;
        a.* = .{ .next = b.doc.anchors, .index = b.serial, .name = name, .href = href, .target = frame };
        b.doc.anchors = a;
        b.anchor = b.serial;
    }

    fn getMap(b: *Builder, name: Str) !*Map {
        var m = b.doc.maps;
        while (m) |entry| : (m = entry.next) {
            if (std.mem.eql(u8, name, entry.name)) return entry;
        }
        const entry = try b.a.create(Map);
        entry.* = .{ .name = name, .next = b.doc.maps };
        b.doc.maps = entry;
        return entry;
    }

    fn area(b: *Builder, tok: Token) !void {
        // build.c prepends to the head map, even for a reopened older map.
        const map = b.doc.maps orelse return;
        const shape = try b.attr(tok, "shape") orelse "";
        const eq = std.ascii.eqlIgnoreCase;
        var dims: [240]Dimen = undefined; // SMALLBUFSIZE in setdimarray
        var count: usize = 0;
        var coords = std.mem.tokenizeAny(u8, try b.attr(tok, "coords") orelse "", "," ++ white);
        while (count < dims.len) : (count += 1) {
            dims[count] = Dimen.parse(coords.next() orelse break);
        }
        const entry = try b.a.create(Area);
        entry.* = .{
            .next = map.areas,
            .shape = if (eq(shape, "circ") or eq(shape, "circle")) .circle else if (eq(shape, "poly") or eq(shape, "polygon")) .poly else .rect,
            .href = try b.url(tok, "href"),
            .target = try b.target(tok),
            .coords = try b.a.dupe(Dimen, dims[0..count]),
        };
        map.areas = entry;
    }

    fn image(b: *Builder, tok: Token) !void {
        const old = b.anchor;
        defer b.anchor = old;
        var map: ?*Map = null;
        if (try b.attr(tok, "usemap")) |value| {
            if (value[0] == '#') {
                map = try b.getMap(value[1..]);
                if (old == 0) try b.link(null, null, b.doc.target);
            }
        }
        const src = try b.url(tok, "src") orelse return;
        const side = alignment(tok, .bottom);
        const floating = side == .left or side == .right;
        const img = try b.a.create(Iimage);
        img.* = .{
            .imsrc = src,
            .altrep = try b.attr(tok, "alt"),
            .alignment = side,
            .imwidth = number(tok, "width", 0),
            .imheight = number(tok, "height", 0),
            .hspace = @truncate(number(tok, "hspace", if (floating) 2 else 0)),
            .vspace = @truncate(number(tok, "vspace", 0)),
            .border = @truncate(number(tok, "border", if (b.anchor != 0) 2 else 0)),
            .usemap = if (map) |m| m.name else null,
            .map = map,
            .ismap = tok.attribute("ismap") != null,
            .nextimage = b.doc.images,
        };
        b.doc.images = img;
        if (floating) {
            _ = try b.add(.{ .float = img });
        } else {
            if (img.ismap) b.state |= IFsmap;
            _ = try b.add(.{ .image = img });
        }
    }
};

fn font(tok: Token) ?u8 {
    if (tok.is("b") or tok.is("strong")) return 12;
    if (tok.is("i") or tok.is("em") or tok.is("cite") or tok.is("var") or tok.is("dfn") or tok.is("address")) return 7;
    if (tok.is("tt") or tok.is("code") or tok.is("kbd") or tok.is("samp")) return 17;
    return null;
}

pub fn parsehtml(allocator: std.mem.Allocator, data: Str, src: Str, encoding: html.Encoding) !Docinfo {
    var doc = Docinfo{ .arena = .init(allocator), .src = undefined, .base = undefined, .chset = encoding };
    errdefer doc.deinit();
    const a = doc.arena.allocator();
    doc.src = try a.dupe(u8, src);
    doc.base = doc.src;
    var b = Builder{ .doc = &doc, .a = a };
    var scan = html.Scanner{ .rest = data };
    var skip: ?Str = null;
    while (scan.next()) |tok| {
        const open = tok.kind == .start;
        if (skip) |tag| {
            if (tok.kind == .end and tok.is(tag)) {
                skip = null;
            } else if (tok.kind == .text and std.ascii.eqlIgnoreCase(tag, "title")) {
                doc.doctitle = try html.decode(a, std.mem.trim(u8, tok.text, white), encoding);
            }
            continue;
        }
        if (tok.kind == .text) {
            try b.text(tok.text);
        } else if (tok.is("title") or tok.is("script") or tok.is("style")) {
            if (open and !tok.self_closing) skip = tok.text;
        } else if (open and tok.is("base")) {
            doc.base = try b.url(tok, "href") orelse doc.base;
            doc.target = try b.target(tok);
        } else if (tok.is("a")) {
            if (b.anchor != 0) _ = b.lines.pop();
            b.anchor = 0;
            if (!open) continue;
            const name = try b.attr(tok, "name");
            if (try b.url(tok, "href")) |href| {
                try b.link(name, href, try b.target(tok));
                try b.lines.append(a, 1);
            }
            if (name) |dest| {
                const d = try a.create(DestAnchor);
                b.serial += 1;
                d.* = .{ .next = doc.dests, .index = b.serial, .name = dest, .item = try b.add(.{ .spacer = .none }) };
                doc.dests = d;
            }
        } else if (tok.is("map")) {
            if (open) {
                if (try b.attr(tok, "name")) |name| b.current_map = try b.getMap(name);
            } else if (b.current_map) |map| map.finish();
        } else if (open and tok.is("area")) {
            try b.area(tok);
        } else if (open and tok.is("img")) {
            try b.image(tok);
        } else if (open and tok.is("hr")) {
            b.lineBreak(false);
            const width = Dimen.parse(tok.attribute("width") orelse "");
            _ = try b.add(.{ .rule = .{
                .alignment = alignment(tok, .center),
                .size = number(tok, "size", 2),
                .noshade = tok.attribute("noshade") != null,
                .wspec = if (dimenkind(width) == .none) Dimen.make(.percent, 100) else width,
            } });
            b.lineBreak(false);
        } else if (tok.is("p") or tok.is("div")) {
            b.lineBreak(tok.is("p"));
        } else if (open and tok.is("br")) {
            if (b.last == null or b.last.?.data == .spacer or b.last.?.data == .float) {
                const old = b.state & (IFbrk | IFbrksp);
                const again = b.last != null and b.last.?.data == .spacer and b.last.?.data.spacer == .vline;
                b.state = (b.state & ~@as(u32, IFbrk | IFbrksp)) | @as(u32, if (again) IFbrk else IFnobrk);
                _ = try b.add(.{ .spacer = .vline });
                b.state |= old;
            }
            b.lineBreak(false);
            const clear = tok.attribute("clear") orelse "";
            if (std.ascii.eqlIgnoreCase(clear, "all") or std.ascii.eqlIgnoreCase(clear, "left")) b.state |= IFcleft;
            if (std.ascii.eqlIgnoreCase(clear, "all") or std.ascii.eqlIgnoreCase(clear, "right")) b.state |= IFcright;
        } else if (font(tok)) |style| {
            if (open) try b.fonts.append(a, style) else _ = b.fonts.pop();
        } else if (tok.is("u") or tok.is("strike") or tok.is("s")) {
            if (open) try b.lines.append(a, if (tok.is("u")) 1 else 2) else _ = b.lines.pop();
        }
    }
    return doc;
}

// Expected fields from plan9port parsehtml(TextHtml, UTF_8).
test "libhtml document anchors, floating and inline images" {
    const t = std.testing;
    var doc = try parsehtml(t.allocator, "<base href='a b'><title>  my  &amp; text</title><script>ignored</script>" ++
        "<a href='a &amp; c' name=f>Hi<img src=x align=left ismap></a> x " ++
        "<hr> hello&nbsp;you<br><br>A<img src='foo' ismap><a name=d></a><a href='#'>q</a>", "source", .utf8);
    defer doc.deinit();
    try t.expectEqualStrings("ab", doc.base);
    try t.expectEqualStrings("my  & text", doc.doctitle.?);
    try t.expectEqual(4, doc.anchors.?.index);
    try t.expectEqualStrings("a&c", doc.anchors.?.next.?.href.?);
    try t.expectEqual(3, doc.dests.?.index);
    try t.expectEqual(2, doc.dests.?.next.?.index);
    var item = doc.items.?;
    try t.expect(item == doc.dests.?.next.?.item);
    try t.expectEqual(1, item.anchorid);
    try t.expectEqual(.none, item.data.spacer);
    item = item.next.?;
    try t.expectEqualStrings("Hi", item.data.text.s);
    try t.expectEqual(0xcc, item.data.text.fg);
    try t.expectEqual(1, item.data.text.ul);
    item = item.next.?;
    try t.expect(item.data.float == doc.images.?.nextimage.?);
    try t.expectEqual(2, item.data.float.border);
    try t.expectEqual(2, item.data.float.hspace);
    try t.expectEqual(.left, item.data.float.alignment);
    try t.expectEqual(IFwrap, item.state);
    item = item.next.?;
    try t.expectEqualStrings(" x", item.data.text.s);
    item = item.next.?;
    try t.expectEqual(0x40000064, item.data.rule.wspec.kindspec);
    try t.expectEqual(IFbrk | IFwrap, item.state);
    item = item.next.?;
    try t.expectEqualStrings("hello", item.data.text.s);
    item = item.next.?;
    try t.expectEqual(.hspace, item.data.spacer);
    try t.expectEqual(IFnobrk | IFwrap, item.state);
    item = item.next.?;
    try t.expectEqual(IFnobrk | IFwrap, item.state);
    try t.expectEqualStrings("you", item.data.text.s);
    item = item.next.?;
    try t.expectEqual(IFbrk | IFwrap, item.state);
    try t.expectEqualStrings("A", item.data.text.s);
    item = item.next.?;
    try t.expectEqual(IFsmap | IFwrap, item.state);
    try t.expect(item.data.image == doc.images.?);
    try t.expectEqualStrings("foo", item.data.image.imsrc);
    try t.expect(item.next.? == doc.dests.?.item);
    try t.expectEqual(4, item.next.?.next.?.anchorid);
    try t.expect(item.next.?.next.?.next == null);
}

test "libhtml rule dimensions, text styles and clear flags" {
    const t = std.testing;
    var doc = try parsehtml(t.allocator, "<p>x <b>bold <i>italic</i></b>   y </p><hr align=right width=2.54cm size=4 noshade>" ++
        "<hr width=3*><hr width=*><hr width=72pt><hr width=3em><p>z <br clear=all>q ", "", .utf8);
    defer doc.deinit();
    var item = doc.items.?;
    for ([_]u8{ 2, 12, 7, 2 }) |fnt| {
        try t.expectEqual(fnt, item.data.text.fnt);
        item = item.next.?;
    }
    try t.expectEqual(.right, item.data.rule.alignment);
    try t.expect(item.data.rule.noshade);
    try t.expectEqual(4, item.data.rule.size);
    try t.expectEqual(IFwrap | IFbrk | IFbrksp, item.state);
    for ([_]u32{ 0x20000064, 0x60000003, 0x60000001, 0x20000064, 0x2000002d }) |spec| {
        try t.expectEqual(spec, item.data.rule.wspec.kindspec);
        item = item.next.?;
    }
    try t.expectEqual(IFwrap | IFbrk | IFbrksp, item.state);
    try t.expectEqual(IFwrap | IFbrk | IFcleft | IFcright, item.next.?.state);
    try t.expectEqualStrings("q ", item.next.?.data.text.s);
}

test "libhtml local maps and image sizing" {
    const t = std.testing;
    var doc = try parsehtml(t.allocator, "<img src=''><img src><img src=d width=23% height=-1 border=5 align=middle>" ++
        "<img src=a usemap='#foo'><a href=''>e</a><a href=v target=_blank>B</a><a href=z target=_parent>Z</a>", "", .utf8);
    defer doc.deinit();
    const first = doc.items.?;
    try t.expectEqual(23, first.data.image.imwidth);
    try t.expectEqual(0, first.data.image.imheight);
    try t.expectEqual(.middle, first.data.image.alignment);
    try t.expectEqual(1, first.next.?.anchorid);
    try t.expectEqualStrings("foo", first.next.?.data.image.usemap.?);
    try t.expectEqual(0, first.next.?.next.?.anchorid);
    try t.expectEqual(2, doc.anchors.?.target);
    try t.expectEqual(3, doc.anchors.?.next.?.target);
    try t.expect(doc.anchors.?.next.?.next.?.href == null);
}

test "libhtml splits long words by rune and retains input independently" {
    var raw: [213]u8 = @splat(0xe9);
    var expected: [213][2]u8 = @splat("é".*);
    const bytes = std.mem.asBytes(&expected);
    var doc = try parsehtml(std.testing.allocator, &raw, "", .latin1);
    defer doc.deinit();
    @memset(&raw, 0);
    const first = doc.items.?;
    try std.testing.expectEqualStrings(bytes[0..202], first.data.text.s);
    try std.testing.expectEqualStrings(bytes[0..202], first.next.?.data.text.s);
    try std.testing.expectEqualStrings(bytes[0..22], first.next.?.next.?.data.text.s);
}

test "libhtml local images share maps before and after definition" {
    const t = std.testing;
    var doc = try parsehtml(t.allocator, "<base target=_parent><img src=X usemap=#a><map name=a>" ++
        "<area shape=circ href=' A B ' target=_blank coords='1, 2,30%'>" ++
        "<area shape=polygon coords='0 1 2 3'><area shape=rect coords='-1,12.3cm,,*'>" ++
        "<area nohref></map><img src=y usemap=#a>", "", .utf8);
    defer doc.deinit();
    const map = doc.maps.?;
    try t.expect(map.next == null);
    try t.expectEqualStrings("a", map.name);
    try t.expect(doc.images.?.map == map);
    try t.expect(doc.images.?.nextimage.?.map == map);
    const circle = map.areas.?;
    try t.expectEqual(.circle, circle.shape);
    try t.expectEqualStrings("AB", circle.href.?);
    try t.expectEqual(3, circle.target);
    try t.expectEqual(3, circle.coords.len);
    try t.expectEqual(0x4000001e, circle.coords[2].kindspec);
    const polygon = circle.next.?;
    try t.expectEqual(.poly, polygon.shape);
    try t.expectEqual(2, polygon.target);
    try t.expectEqual(4, polygon.coords.len);
    const rect = polygon.next.?;
    try t.expectEqual(.rect, rect.shape);
    try t.expectEqual(3, rect.coords.len);
    for ([_]u32{ 0, 0x200001e4, 0x60000001 }, rect.coords) |expected, d| try t.expectEqual(expected, d.kindspec);
    try t.expect(rect.next.?.href == null);
    try t.expectEqual(0, rect.next.?.coords.len);
}

test "libhtml area insertion when a map name is reused" {
    var doc = try parsehtml(std.testing.allocator, "<map name=first><area href=one></map><map name=second><area coords='1,2,3'></map>" ++
        "<map name=first><area href=three></map>", "", .utf8);
    defer doc.deinit();
    const second = doc.maps.?;
    try std.testing.expectEqualStrings("second", second.name);
    try std.testing.expectEqualStrings("three", second.areas.?.href.?);
    try std.testing.expectEqual(3, second.areas.?.next.?.coords.len);
    try std.testing.expectEqualStrings("one", second.next.?.areas.?.href.?);
}
