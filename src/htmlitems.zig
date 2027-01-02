// Structured HTML text, links and embedded images from libhtml/build.c.
const std = @import("std");
const draw = @import("draw.zig");
const html = @import("html.zig");
const Warnings = ?*std.Io.Writer;
const Token = html.Item;
const Str = []const u8;
const white = " \t\r\n\x0c\x0b";

pub const Dimen = struct {
    kindspec: u32,
    pub const Kind = enum(u32) { none = 0, pixels = 1 << 29, percent = 2 << 29, relative = 3 << 29 };

    fn make(kind: Kind, spec: u64) Dimen {
        return .{ .kindspec = @backingInt(kind) | @as(u32, if (spec >= 1 << 29) 0 else @intCast(spec)) };
    }

    pub fn parse(input: Str) Dimen {
        return parseWithWarnings(null, input) catch unreachable;
    }

    fn parseWithWarnings(warnings: Warnings, input: Str) std.Io.Writer.Error!Dimen {
        if (std.mem.eql(u8, input, "*")) return make(.relative, 1);
        var rest = input;
        while (rest.len > 0 and std.ascii.isDigit(rest[0])) rest = rest[1..];
        if (rest.len == input.len) return make(.none, 0);
        // parsedim stores thousandths in a C int, including the intermediate
        // multiplications for the 100 dpi conversion.
        var value = signedDecimal(input[0 .. input.len - rest.len]) *% 1000;
        if (rest.len > 0 and rest[0] == '.') {
            rest = rest[1..];
            var multiplier: i32 = 100;
            while (rest.len > 0 and std.ascii.isDigit(rest[0])) : (rest = rest[1..]) {
                value +%= (rest[0] - '0') * multiplier;
                multiplier = @divTrunc(multiplier, 10);
            }
        }
        // Even unknown units consume two runes before a trailing % or *.
        const decode = @import("utf.zig").decode;
        const first = if (decode(rest)) |r| r.width else 0;
        if (decode(rest[first..])) |second| {
            const units = rest[0 .. @as(usize, first) + second.width];
            rest = rest[units.len..];
            const conversions = [_]struct { Str, i32, i32 }{
                .{ "pt", 100, 72 },    .{ "pi", 1200, 72 },  .{ "in", 100, 1 },
                .{ "cm", 10000, 254 }, .{ "mm", 1000, 254 }, .{ "em", 15, 1 },
            };
            for (conversions) |conversion| {
                const unit, const num, const den = conversion;
                if (std.ascii.eqlIgnoreCase(units, unit)) {
                    value = @divTrunc(value *% num, den);
                    break;
                }
            } else if (warnings) |out| try out.print("warning: unknown units {s}s\n", .{units});
        }
        const spec = @divTrunc(value, 1000);
        if (spec < 0) {
            if (warnings) |out| try out.print("warning: dimension spec too big: {d}\n", .{spec});
        }
        return make(switch (if (rest.len > 0) rest[0] else 0) {
            '%' => .percent,
            '*' => .relative,
            else => .pixels,
        }, @intCast(@max(0, spec)));
    }
};

pub const Dkindmask: u32 = 3 << 29;
pub const Dspecmask: u32 = ~Dkindmask;

pub fn dimenkind(d: Dimen) Dimen.Kind {
    return @fromBackingInt(@intCast(d.kindspec & Dkindmask));
}
pub fn dimenspec(d: Dimen) u32 {
    return d.kindspec & Dspecmask;
}

fn digits(rest: *Str) ?u32 {
    if (rest.len == 0 or !std.ascii.isDigit(rest.*[0])) return null;
    var n: u32 = 0;
    while (rest.len > 0 and std.ascii.isDigit(rest.*[0])) : (rest.* = rest.*[1..])
        n = n *| 10 +| (rest.*[0] - '0');
    return n;
}

fn checkedDecimal(warnings: Warnings, input: Str) !i32 {
    const out = warnings orelse return signedDecimal(input);
    var suffix: Str = undefined;
    const value = integer(input, 10, &suffix) orelse 0;
    if (std.mem.trimStart(u8, suffix, " \t\n\r").len != 0)
        try out.print("warning: expected integer, got {s}\n", .{input});
    return value;
}

fn number(warnings: Warnings, tok: Token, attr: Str, default: u32) !u32 {
    const value = tok.value(attr) orelse return default;
    return @intCast(@max(0, try checkedDecimal(warnings, value)));
}

// Keep the grid allocation guard effective even when a large positive
// column count would wrap to a small or negative C int.
fn columnSpan(warnings: Warnings, tok: Token) !u32 {
    const input = tok.value("colspan") orelse return 1;
    if (warnings != null) _ = try checkedDecimal(warnings, input);
    var value = std.mem.trimStart(u8, input, white);
    if (std.mem.startsWith(u8, value, "+")) value = value[1..];
    return digits(&value) orelse 0;
}

// A bare flag is 1. With an explicit value libhtml uses decimal conversion.
fn flag(warnings: Warnings, tok: Token, key: Str) !i64 {
    const entry = tok.attributeEntry(key) orelse return 0;
    return try checkedDecimal(warnings, entry.string() orelse return 1);
}

// utils.c _Strtol accumulates a signed long and checks each step for
// overflow. build.c then narrows to int before testing sign or range.
fn integer(input: Str, comptime base: u8, suffix: ?*Str) ?i32 {
    var value = std.mem.trimStart(u8, input, white);
    const neg = std.mem.startsWith(u8, value, "-");
    if (neg or std.mem.startsWith(u8, value, "+")) value = value[1..];
    if (base == 16 and std.ascii.startsWithIgnoreCase(value, "0x")) value = value[2..];
    var n: i64 = 0;
    var overflow = false;
    var count: usize = 0;
    for (value) |c| {
        const digit = std.fmt.charToDigit(c, base) catch break;
        const next = n *% base +% digit;
        if (next < n) overflow = true;
        n = next;
        count += 1;
    }
    if (suffix) |tail| tail.* = if (count == 0) input else value[count..];
    // Only color() checks that the full suffix was consumed.
    if (base == 16 and count != value.len) return null;
    if (count == 0 and input.len != 0) return null;
    if (overflow) return if (neg) 0 else -1;
    return @truncate(if (neg) -%n else n);
}

fn signedDecimal(input: Str) i32 {
    return integer(input, 10, null) orelse 0;
}

fn inputType(tok: Token) ?FieldType {
    const value = tok.attribute("type") orelse return .text;
    inline for (@typeInfo(FieldType).@"enum".field_names[0..10]) |name| {
        if (std.ascii.eqlIgnoreCase(value, name)) return @field(FieldType, name);
    }
    return null;
}

pub const Align = enum(u8) { none, left, center, right, justify, char, top, middle, bottom, baseline };

fn alignment(tok: Token, default: Align) Align {
    return alignAttr(tok, "align", default);
}

fn alignAttr(tok: Token, key: Str, default: Align) Align {
    const value = tok.attribute(key) orelse return default;
    inline for (@typeInfo(Align).@"enum".field_names[1..]) |name| {
        if (std.ascii.eqlIgnoreCase(value, name)) return @field(Align, name);
    }
    return default;
}

const table_types = @import("htmltable.zig");
pub const Table = table_types.Table;
pub const Tablerow = table_types.Tablerow;
pub const Tablecol = table_types.Tablecol;
pub const Tablecell = table_types.Tablecell;
pub const Background = table_types.Background;
pub const TFparsing = table_types.TFparsing;
pub const TFnowrap = table_types.TFnowrap;
pub const TFisth = table_types.TFisth;

pub const IFbrk = 0x80000000;
pub const IFbrksp = 0x40000000;
pub const IFnobrk = 0x20000000;
pub const IFcleft = 0x10000000;
pub const IFcright = 0x08000000;
pub const IFwrap = 0x04000000;
pub const IFhang = 0x02000000;
pub const IFindentshift = 8;
pub const IFindentmask = 255 << IFindentshift;
pub const IFhangmask = 255;
pub const IFrjust = 0x01000000;
pub const IFcjust = 0x00800000;
pub const IFsmap = 0x00400000;

pub const Anchor = struct { next: ?*Anchor, index: usize, name: ?Str, href: ?Str, target: usize };
pub const DestAnchor = struct { next: ?*DestAnchor, index: usize, name: Str, item: *Item };
// html.h packs the style and size into Itext.fnt as style*NumSize + size.
// The offset is biased so that the baseline fits in an unsigned byte.
pub const FntR = 0;
pub const FntI = 1;
pub const FntB = 2;
pub const FntT = 3;
pub const NumStyle = 4;
pub const Tiny = 0;
pub const Small = 1;
pub const Normal = 2;
pub const Large = 3;
pub const Verylarge = 4;
pub const NumSize = 5;
pub const NumFnt = NumStyle * NumSize;
pub const DefFnt = FntR * NumSize + Normal;
pub const Voffbias = 128;
pub const ULnone = 0;
pub const ULunder = 1;
pub const ULmid = 2;

pub const Itext = struct { s: Str, fnt: u8, fg: u32, ul: u8, voff: u8 = Voffbias };
pub const Irule = struct { alignment: Align, size: u32, noshade: bool, wspec: Dimen };
pub const Map = struct {
    next: ?*Map,
    name: Str,
    areas: ?*Area = null,
};

fn reverseList(head: anytype) void {
    var current = head.*;
    head.* = null;
    while (current) |entry| {
        current = entry.next;
        entry.next = head.*;
        head.* = entry;
    }
}

pub const FFchecked = 1 << 7;
pub const FFmultiple = 1 << 6;
pub const FieldType = enum { text, password, checkbox, radio, submit, hidden, image, reset, file, button, select, textarea };

pub const Option = struct {
    next: ?*Option,
    selected: i64,
    value: ?Str,
    display: ?Str,
};

pub const Formfield = struct {
    next: ?*Formfield,
    ftype: FieldType,
    fieldid: usize,
    form: *Form,
    name: ?Str,
    value: ?Str = null,
    size: u32 = 0,
    maxlength: u32 = 0,
    rows: u32 = 0,
    cols: u32 = 0,
    flags: u8 = 0,
    options: ?*Option = null,
    image: ?*Iimage = null,
    events: ?*SEvent = null,
    ctlid: i32 = -1,
};

pub const Form = struct {
    pub const Method = enum { get, post };

    next: ?*Form,
    formid: usize,
    name: ?Str,
    action: Str,
    target: usize,
    method: Method,
    nfields: usize = 0,
    fields: ?*Formfield = null,

    // libhtml builds fields and options backwards and reverses them on
    // closing tags. An unfinished form retains the original prepend order.
    fn newField(f: *Form, a: std.mem.Allocator, kind: FieldType, name: ?Str) !*Formfield {
        const field = try a.create(Formfield);
        f.nfields += 1;
        field.* = .{ .next = f.fields, .ftype = kind, .fieldid = f.nfields, .form = f, .name = name };
        f.fields = field;
        return field;
    }
};

pub const Area = struct {
    pub const Shape = enum { rect, circle, poly };

    next: ?*Area,
    shape: Shape,
    href: ?Str,
    target: usize,
    coords: []const Dimen,
    ncoords: usize,
};

pub const Iimage = struct {
    /// The Item embedded in C's Iimage. Floats refer to their child,
    /// and background and form images have their own unlinked item.
    item: ?*Item = null,
    aux: ?*anyopaque = null,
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
/// Inert event metadata, in attribute order. No scripts are evaluated.
pub const SEvent = struct {
    next: ?*SEvent = null,
    type: Kind,
    script: ?Str,
    pub const Kind = enum {
        onblur,
        onchange,
        onclick,
        ondblclick,
        onfocus,
        onkeypress,
        onkeyup,
        onload,
        onmousedown,
        onmousemove,
        onmouseout,
        onmouseover,
        onmouseup,
        onreset,
        onselect,
        onsubmit,
        onunload,
    };

    fn lookup(name: Str) ?Kind {
        if (name.len < 2 or !std.ascii.eqlIgnoreCase(name[0..2], "on")) return null;
        inline for (@typeInfo(Kind).@"enum".field_names) |key| {
            if (std.ascii.eqlIgnoreCase(name, key)) return @field(Kind, key);
        }
        return null;
    }
};

pub const Genattr = struct {
    id: ?Str = null,
    class: ?Str = null,
    style: ?Str = null,
    title: ?Str = null,
    events: ?*SEvent = null,
};

// The content of a float has independent layout dimensions and state.
// Only the wrapper participates in the enclosing paragraph and anchor.
pub const Ifloat = struct {
    item: Item,
    side: Align,
    infloats: bool = false,
    nextfloat: ?*Ifloat = null,
};

pub const Item = struct {
    next: ?*Item = null,
    width: usize = 0,
    height: usize = 0,
    ascent: i32 = 0,
    r: draw.Rectangle = draw.ZR,
    /// Iformfield.aux belongs to the layout item. An image button's
    /// Iimage.aux and Formfield.ctlid are independent of this pointer.
    form_aux: ?*anyopaque = null,
    floating: ?*Ifloat = null,
    float_x: i32 = 0,
    float_y: i32 = 0,
    anchorid: usize,
    genattr: ?*Genattr = null,
    state: u32,
    data: Data,
    /// html.h uses the same Ifloattag for both kinds of floating item.
    pub const Tag = enum(u8) { text, rule, image, formfield, table, float, spacer };

    pub fn tag(item: *const Item) Tag {
        return switch (item.data) {
            .text => .text,
            .rule => .rule,
            .image => .image,
            .formfield => .formfield,
            .table => .table,
            .float, .float_table => .float,
            .spacer => .spacer,
        };
    }

    pub const Data = union(enum) {
        text: Itext,
        rule: Irule,
        image: *Iimage,
        formfield: *Formfield,
        table: *Table,
        float_table: *Table,
        float: *Iimage,
        spacer: Spacer,
    };
};

pub const FRnoresize = 1 << 0;
pub const FRnoscroll = 1 << 1;
pub const FRhscroll = 1 << 2;
pub const FRvscroll = 1 << 3;
pub const FRhscrollauto = 1 << 4;
pub const FRvscrollauto = 1 << 5;

pub const Kidinfo = struct {
    next: ?*Kidinfo = null,
    isframeset: bool = false,
    src: ?Str = null,
    name: ?Str = null,
    marginw: u32 = 6,
    marginh: u32 = 6,
    framebd: u32 = 1,
    flags: u8 = FRhscrollauto | FRvscrollauto,
    rows: []const Dimen = &.{},
    nrows: usize = 0,
    cols: []const Dimen = &.{},
    ncols: usize = 0,
    kidinfos: ?*Kidinfo = null,
    nextframeset: ?*Kidinfo = null,

    fn insert(parent: *Kidinfo, a: std.mem.Allocator) !*Kidinfo {
        const child = try a.create(Kidinfo);
        child.* = .{ .next = parent.kidinfos };
        parent.kidinfos = child;
        return child;
    }

    fn finish(parent: *Kidinfo, a: std.mem.Allocator) !void {
        var remaining = parent.nrows * parent.ncols;
        var kid = parent.kidinfos;
        while (kid) |child| : (kid = child.next) remaining -|= 1;
        while (remaining > 0) : (remaining -= 1) _ = try parent.insert(a);
        reverseList(&parent.kidinfos);
    }
};

/// Values follow the media type enumeration in plan9port's html.h.
pub const MediaType = enum(u8) {
    appl_msword,
    appl_octets,
    appl_pdf,
    appl_postscript,
    appl_rtf,
    appl_framemaker,
    appl_msexcel,
    appl_mspowerpoint,
    unknown,
    audio_32kadpcm,
    audio_basic,
    image_cgm,
    image_g3fax,
    image_gif,
    image_ief,
    image_jpeg,
    image_png,
    image_tiff,
    image_xbit,
    image_xbit2,
    image_xbitmulti,
    image_xxbitmap,
    model_vrml,
    multi_digest,
    multi_mixed,
    css,
    enriched,
    html,
    javascript,
    plain,
    richtext,
    sgml,
    tab_separated_values,
    xml,
    video_mpeg,
    video_quicktime,
};

pub const NMEDIATYPES = @typeInfo(MediaType).@"enum".field_names.len;
pub const Numscriptev = @typeInfo(SEvent.Kind).@"enum".field_names.len;

pub const FTtop = 0;
pub const FTself = 1;
pub const FTparent = 2;
pub const FTblank = 3;

const standard_targets = [_]Str{ "_top", "_self", "_parent", "_blank" };

/// Frame targets for a group of related documents. Names are copied into
/// the map so their IDs remain valid after any one document is released.
pub const TargetMap = struct {
    arena: std.heap.ArenaAllocator,
    names: std.ArrayList(Str) = .empty,

    pub fn init(allocator: std.mem.Allocator) TargetMap {
        return .{ .arena = .init(allocator) };
    }

    pub fn deinit(map: *TargetMap) void {
        map.arena.deinit();
        map.* = undefined;
    }

    pub fn targetid(map: *TargetMap, name: Str) !usize {
        if (name.len == 0) return FTself;
        for (standard_targets, 0..) |key, i| if (std.mem.eql(u8, name, key)) return i;
        for (map.names.items, standard_targets.len..) |key, i| if (std.mem.eql(u8, name, key)) return i;
        const a = map.arena.allocator();
        try map.names.append(a, try a.dupe(u8, name));
        return standard_targets.len + map.names.items.len - 1;
    }

    pub fn targetname(map: *const TargetMap, id: usize) Str {
        if (id < standard_targets.len) return standard_targets[id];
        const i = id - standard_targets.len;
        return if (i < map.names.items.len) map.names.items[i] else "?";
    }
};

/// Owns item strings and linked lists. Shared target names belong to their map.
pub const Docinfo = struct {
    arena: std.heap.ArenaAllocator,
    src: Str,
    base: Str,
    doctitle: ?Str = null,
    chset: html.Encoding,
    target: usize = FTself,
    targets: TargetMap,
    shared_targets: ?*TargetMap,
    mediatype: MediaType = .html,
    scripttype: MediaType = .javascript,
    hasscripts: bool = false,
    refresh: ?Str = null,
    kidinfo: ?*Kidinfo = null,
    frameid: i32 = -1,
    backgrounditem: ?*Iimage = null,
    text: u32 = 0,
    link: u32 = 0xcc,
    vlink: u32 = 0xcc,
    alink: u32 = 0xcc,
    items: ?*Item = null,
    anchors: ?*Anchor = null,
    dests: ?*DestAnchor = null,
    images: ?*Iimage = null,
    maps: ?*Map = null,
    forms: ?*Form = null,
    tables: ?*Table = null,
    background: Background = .{},

    pub fn targetid(doc: *Docinfo, name: Str) !usize {
        const map = doc.shared_targets orelse &doc.targets;
        return map.targetid(name);
    }

    pub fn targetname(doc: *const Docinfo, id: usize) Str {
        const map = doc.shared_targets orelse &doc.targets;
        return map.targetname(id);
    }

    pub fn deinit(doc: *Docinfo) void {
        doc.targets.deinit();
        doc.arena.deinit();
        doc.* = undefined;
    }
};

// build.c uses independent Nestmax stacks for lists and font state.
// A failed push still leaves the following close tag free to pop.
fn BuildStack(comptime T: type) type {
    return struct {
        entries: [40]T = undefined,
        len: usize = 0,

        fn top(s: *const @This()) ?T {
            return if (s.len == 0) null else s.entries[s.len - 1];
        }
        fn push(s: *@This(), value: T) void {
            if (s.len == s.entries.len) return;
            s.entries[s.len] = value;
            s.len += 1;
        }
        fn pop(s: *@This()) void {
            s.len -|= 1;
        }
    };
}

// For line decoration and offset, build.c keeps the new
// current value even if push() has no room. A pop restores the saved top.
fn CurrentStack(comptime T: type) type {
    return struct {
        saved: BuildStack(T) = .{},
        current: ?T = null,

        fn push(s: *@This(), value: T) void {
            s.saved.push(value);
            s.current = value;
        }

        fn pop(s: *@This()) ?T {
            const old = s.current;
            s.saved.pop();
            s.current = s.saved.top();
            return old;
        }
    };
}

const ListType = enum {
    disc,
    square,
    circle,
    decimal,
    lower,
    upper,
    roman,
    upper_roman,

    fn fromToken(warnings: Warnings, tok: Token, default: ListType) !ListType {
        const value = tok.attribute("type") orelse return default;
        if (value.len == 1) switch (value[0]) {
            '1' => return .decimal,
            'a' => return .lower,
            'A' => return .upper,
            'I' => return .upper_roman,
            else => {},
        };
        if (std.ascii.eqlIgnoreCase(value, "disc")) return .disc;
        if (std.ascii.eqlIgnoreCase(value, "square")) return .square;
        if (std.ascii.eqlIgnoreCase(value, "circle")) return .circle;
        // listtyval warns even for lowercase Roman numerals by fallthrough.
        if (warnings) |out| try out.print("warning: unknown list element type {s}\n", .{if (value.len == 0) "<nil>" else value});
        return if (std.mem.eql(u8, value, "i")) .roman else default;
    }

    fn marker(kind: ListType, a: std.mem.Allocator, value: i64) !Str {
        return switch (kind) {
            .disc => "•",
            .square => "∎",
            .circle => "∘",
            .decimal => try std.fmt.allocPrint(a, "{d}.", .{value}),
            .lower, .upper => blk: {
                // Preserve listmark's conditional precedence. In upper case
                // only a zero digit produces 'A', all other digits yield 'a'.
                const n = @max(value - 1, 0);
                if (n <= 25) break :blk if (kind == .upper and n == 0) "A." else "a.";
                break :blk if (kind == .upper and n % 26 == 0) "Aa." else "aa.";
            },
            .roman, .upper_roman => blk: {
                const numbers = [_]Str{ "I.", "II.", "III.", "IV.", "V.", "VI.", "VII.", "VIII.", "IX.", "X.", "XI.", "XII.", "XIII.", "XIV.", "XV." };
                // Bound nonpositive values too, avoiding the C table underflow.
                const numeral = numbers[@intCast(std.math.clamp(value, 1, numbers.len) - 1)];
                break :blk if (kind == .roman) try std.ascii.allocLowerString(a, numeral) else numeral;
            },
        };
    }
};

// The formatter and structured parser both follow build.c's unusual
// rule that each LI pushes its successor count and closing a list pops one counter.
pub const ListState = struct {
    types: BuildStack(ListType) = .{},
    counts: BuildStack(i32) = .{},

    pub fn enter(l: *ListState, tok: Token) void {
        l.enterWithWarnings(null, tok) catch unreachable;
    }

    fn enterWithWarnings(l: *ListState, warnings: Warnings, tok: Token) !void {
        l.types.push(try ListType.fromToken(warnings, tok, if (tok.is("ol")) .decimal else .disc));
        l.counts.push(if (tok.value("start")) |v| try checkedDecimal(warnings, v) else 1);
    }

    pub fn leave(l: *ListState) bool {
        if (l.types.len == 0) return false;
        l.types.pop();
        l.counts.pop();
        return true;
    }

    const Marker = struct { text: Str, hang: i32 };

    pub fn next(l: *ListState, a: std.mem.Allocator, tok: Token) !?Marker {
        return l.nextWithWarnings(null, a, tok);
    }

    fn nextWithWarnings(l: *ListState, warnings: Warnings, a: std.mem.Allocator, tok: Token) !?Marker {
        const previous = l.types.top() orelse return null;
        const kind = try ListType.fromToken(warnings, tok, previous);
        if (kind != previous) l.types.push(kind);
        const n = if (tok.value("value")) |v| try checkedDecimal(warnings, v) else l.counts.top() orelse 1;
        if ((kind == .roman or kind == .upper_roman) and n > 15) {
            if (warnings) |out| try out.writeAll("warning: unimplemented roman number > 15\n");
        }
        l.counts.push(n +% 1);
        return .{
            .text = try kind.marker(a, n),
            .hang = switch (kind) {
                .disc, .square, .circle => 7,
                else => 9,
            },
        };
    }
};

const Shared = struct {
    warnings: ?*std.Io.Writer = null,
    current_map: ?*Map = null,
    current_form: ?*Form = null,
    serial: usize = 0,
    frameset: ?*Kidinfo = null,
    unnamed_frames: usize = 0,
    table_count: usize = 0,
    table: ?*TableContext = null,
    // Like the Pstate stack, captions and cells nest independently of tables.
    states: std.ArrayList(Builder) = .empty,
};

const Builder = struct {
    shared: *Shared,
    first: ?*Item = null,
    background: Background = .{},
    header_bold: bool = false,
    doc: *Docinfo,
    a: std.mem.Allocator,
    last: ?*Item = null,
    before_last: ?*Item = null,
    can_unlink_last: bool = false,

    anchor: usize = 0,

    state: u32 = IFwrap,
    lists: ListState = .{},
    definitions: BuildStack(bool) = .{},
    skip_white: bool = false,
    skipping: bool = false,
    fonts: BuildStack(u8) = .{},
    sizes: BuildStack(i32) = .{},
    foreground: u32 = 0,
    colors: BuildStack(u32) = .{},
    offsets: CurrentStack(u8) = .{},
    justify: BuildStack(Align) = .{},
    size_adjust: i32 = 0,
    in_paragraph: bool = false,
    literal: bool = false,
    lines: CurrentStack(u8) = .{},

    fn warn(b: *Builder, comptime fmt: Str, args: anytype) !void {
        if (b.shared.warnings) |out| try out.print(fmt ++ "\n", args);
    }

    fn add(b: *Builder, data: Item.Data) !*Item {
        const item = try b.a.create(Item);
        // Constructor flags belong to this item alone. In particular, a
        // skipped image must never set IFsmap on the surrounding paragraph.
        item.* = .{ .anchorid = 0, .state = 0, .data = data };
        if (data == .image and data.image.ismap) item.state = IFsmap;
        if (data == .float or data == .float_table) {
            const floating = try b.a.create(Ifloat);
            floating.* = .{
                .side = if (data == .float) data.float.alignment else data.float_table.alignment.halign,
                .item = .{
                    .anchorid = 0,
                    .state = if (data == .float and data.float.ismap) IFsmap else 0,
                    .data = if (data == .float) .{ .image = data.float } else .{ .table = data.float_table },
                },
            };
            item.floating = floating;
            item.state |= IFwrap;
        }
        if (b.skipping) {
            if (b.shared.warnings) |out| {
                try out.writeAll("warning: skipping item: ");
                try @import("htmlinspect.zig").printItem(out, item);
                try out.writeByte('\n');
            }
            return item;
        }
        item.anchorid = b.anchor;
        item.state |= b.state;
        if (b.last) |prev| prev.next = item else b.first = item;
        b.before_last = b.last;
        b.can_unlink_last = true;
        b.last = item;
        b.state &= IFwrap | IFcjust | IFrjust | IFindentmask | IFhangmask;
        return item;
    }

    fn metadata(b: *Builder, tok: Token, consumed: bool) !?*Genattr {
        var attrs = tok.attributes();
        var gen: Genattr = .{};
        var tail = &gen.events;
        const fields = .{ "id", "class", "style", "title" };
        var seen: [fields.len]bool = @splat(false);
        attributes: while (attrs.next()) |entry| {
            const raw = if (consumed) null else entry.string();
            if (SEvent.lookup(entry.key)) |kind| {
                const e = try b.a.create(SEvent);
                e.* = .{ .type = kind, .script = raw };
                tail.* = e;
                tail = &e.next;
                continue;
            }
            // Repeated events survive, ordinary attributes keep the first
            // occurrence even when its value is empty.
            inline for (fields, 0..) |key, i| {
                if (std.ascii.eqlIgnoreCase(key, entry.key)) {
                    if (!seen[i]) @field(gen, key) = raw;
                    seen[i] = true;
                    continue :attributes;
                }
            }
        }
        if (gen.events == null and std.mem.findScalar(bool, &seen, true) == null) return null;
        const result = try b.a.create(Genattr);
        result.* = gen;
        return result;
    }

    fn tagged(b: *Builder, tok: Token, data: Item.Data) !*Item {
        const item = try b.add(data);
        if (b.skipping) return item;
        // ISINDEX first transfers attribute values to its prompt, then
        // builds the synthetic control from the same, now empty, attributes.
        item.genattr = try b.metadata(tok, tok.is("isindex"));
        if (data == .formfield and !tok.is("isindex")) {
            if (item.genattr) |attrs| data.formfield.events = attrs.events;
        }
        return item;
    }

    fn indent(b: *Builder, delta: i32) void {
        const old: i32 = @intCast((b.state & IFindentmask) >> IFindentshift);
        const next: u32 = @intCast(std.math.clamp(old + delta, 0, 255));
        b.state = (b.state & ~@as(u32, IFindentmask)) | (next << IFindentshift);
    }

    fn hang(b: *Builder, delta: i32) void {
        const old: i32 = @intCast(b.state & IFhangmask);
        const next: u32 = @intCast(std.math.clamp(old + delta, 0, 255));
        b.state = (b.state & ~@as(u32, IFhangmask)) | next;
    }

    fn list(b: *Builder, tok: Token) !void {
        b.block(true);
        if (tok.kind == .start) {
            b.indent(1);
            try b.lists.enterWithWarnings(b.shared.warnings, tok);
        } else if (b.lists.leave()) {
            b.indent(-1);
        }
    }

    fn listItem(b: *Builder, tok: Token) !void {
        b.block(false);
        if (tok.kind == .end) return;
        const marker = try b.lists.nextWithWarnings(b.shared.warnings, b.a, tok) orelse return b.warn("<LI> not in list", .{});
        b.hang(marker.hang);
        try b.textItem(marker.text);
        b.hang(-marker.hang);
        b.skip_white = true;
    }

    fn definition(b: *Builder, tok: Token) !void {
        b.block(tok.is("dl"));
        if (tok.is("dl")) {
            if (tok.kind == .start) {
                b.indent(1);
                b.definitions.push(false);
            } else if (b.definitions.top()) |hanging| {
                b.indent(-1);
                if (hanging) b.hang(-10);
                b.definitions.pop();
            } else try b.warn("warning: unexpected </DL>", .{});
        } else if (tok.kind == .start) {
            const hanging = b.definitions.top() orelse {
                if (tok.is("dt")) return b.warn("warning: <DT> not inside <DL>", .{});
                return b.warn("warning: <DD> not inside <DL", .{});
            };
            if (hanging) b.hang(-10);
            if (tok.is("dt")) {
                b.definitions.pop();
                b.hang(10);
            }
            b.definitions.push(tok.is("dt"));
        }
    }

    fn lineBreak(b: *Builder, space: bool) void {
        b.state |= IFbrk;
        if (b.last) |item| {
            if (space) b.state |= IFbrksp;
            if (!b.literal and item.data == .text) {
                const trimmed = std.mem.trimEnd(u8, item.data.text.s, " \t\n\r");
                if (trimmed.len == 0 and b.can_unlink_last) {
                    // addbrk only remembers one predecessor. A second
                    // break can trim it, but cannot unlink another node.
                    if (b.before_last) |prev| prev.next = null else b.first = null;
                    b.last = b.before_last;
                    b.before_last = null;
                    b.can_unlink_last = false;
                } else item.data.text.s = trimmed;
            }
        }
    }

    fn hardBreak(b: *Builder) !void {
        if (b.last == null or b.last.?.data == .spacer or b.last.?.data == .float or b.last.?.data == .float_table) {
            const old = b.state & (IFbrk | IFbrksp);
            const again = b.last != null and b.last.?.data == .spacer and b.last.?.data.spacer == .vline;
            b.state = (b.state & ~@as(u32, IFbrk | IFbrksp)) | @as(u32, if (again) IFbrk else IFnobrk);
            _ = try b.add(.{ .spacer = .vline });
            b.state |= old;
        }
        b.lineBreak(false);
    }

    fn block(b: *Builder, space: bool) void {
        b.lineBreak(space);
        b.endParagraph();
    }

    fn endParagraph(b: *Builder) void {
        if (b.in_paragraph) {
            b.justify.pop();
            b.in_paragraph = false;
            b.updateJustification();
        }
    }

    fn updateJustification(b: *Builder) void {
        b.state &= ~@as(u32, IFcjust | IFrjust);
        switch (b.justify.top() orelse .left) {
            .center => b.state |= IFcjust,
            .right => b.state |= IFrjust,
            else => {},
        }
    }

    fn formattedBlock(b: *Builder, tok: Token, level: ?u8) void {
        const open = tok.kind == .start;
        b.block(tok.is("p"));
        if (level) |h| {
            // build.c first applies the ordinary block break, then
            // adds the heading's spacing and float clearance.
            b.lineBreak(true);
            b.header_bold = false;
            b.state |= IFcleft | IFcright;
            if (open) {
                b.sizes.push(Verylarge -| (h - 1));
                b.fonts.push(if (h == 1) FntB else b.fonts.top() orelse FntR);
            } else {
                b.sizes.pop();
                b.fonts.pop();
            }
        }
        if (open) {
            const inherited = b.justify.top() orelse .left;
            b.justify.push(if (tok.is("center")) .center else alignment(tok, inherited));
            b.in_paragraph = tok.is("p");
            if (b.in_paragraph or level != null) b.skip_white = true;
        } else if (!tok.is("p")) b.justify.pop();
        b.updateJustification();
    }

    fn textItem(b: *Builder, s: Str) !void {
        if (s.len == 0) return;
        _ = try b.add(b.textData(s));
    }

    // A fresh caption starts black with an empty stack. The document
    // text color is a fallback on pop, not the initial stack entry.
    fn pushColor(b: *Builder, value: u32) void {
        b.colors.push(value);
        b.foreground = value;
    }

    fn popColor(b: *Builder) void {
        b.colors.pop();
        b.foreground = b.colors.top() orelse b.doc.text;
    }

    fn textData(b: *Builder, s: Str) Item.Data {
        const style: u8 = if (b.header_bold) FntB else b.fonts.top() orelse FntR;
        const size: u8 = @intCast(std.math.clamp(b.sizes.top() orelse Normal, Tiny, Verylarge));
        return .{ .text = .{
            .s = s,
            .fnt = style * NumSize + size,
            .fg = b.foreground,
            .voff = b.offsets.current orelse Voffbias,
            .ul = b.lines.current orelse ULnone,
        } };
    }

    fn nbsp(b: *Builder) !void {
        if (b.state & IFbrk == 0) b.state |= IFnobrk;
        _ = try b.add(.{ .spacer = .hspace });
        b.state |= IFnobrk;
    }

    fn literalText(b: *Builder, input: Str) !void {
        var col: usize = 0;
        var pos: usize = 0;
        var start: usize = 0;
        while (@import("utf.zig").decode(input[pos..])) |rune| : (pos += rune.width) {
            switch (rune.value) {
                '\n' => {
                    try b.textItem(std.mem.trimEnd(u8, input[start..pos], " "));
                    try b.hardBreak();
                    col = 0;
                },
                '\t' => {
                    const spaces = 8 - col % 8;
                    const chunk = try b.a.alloc(u8, pos - start + spaces);
                    @memcpy(chunk[0 .. pos - start], input[start..pos]);
                    @memset(chunk[pos - start ..], ' ');
                    try b.textItem(chunk);
                    col += spaces;
                },
                0xa0 => {
                    try b.textItem(input[start..pos]);
                    try b.nbsp();
                    col += 1;
                },
                else => {
                    col += 1;
                    continue;
                },
            }
            start = pos + rune.width;
        }
        try b.textItem(input[start..]);
    }

    // build.c applies SGML record-boundary rules to decoded text. The
    // token before/after a comment is adjacent because comments are omitted.
    fn addData(b: *Builder, tok: Token, previous: ?Token, scan: html.Scanner) !void {
        var s = try tok.decodeText(b.a, scan.rest.len != 0);
        if (!b.literal) {
            if (previous) |prev| {
                if (std.mem.startsWith(u8, s, "\n") and prev.kind != .text and !prev.is("img") and !isClosingTag(prev)) s = s[1..];
            }
            if (std.mem.endsWith(u8, s, "\n")) {
                var ahead = scan;
                if (ahead.next()) |next| {
                    if (isClosingTag(next)) s = s[0 .. s.len - 1];
                }
            }
        }
        try b.text(s);
    }

    fn text(b: *Builder, input: Str) !void {
        var s = input;
        if (b.skip_white) {
            const trimmed = std.mem.trimStart(u8, s, " \t\n\r");
            if (trimmed.len == 0) return;
            if (trimmed.len != s.len) s = std.mem.trimEnd(u8, trimmed, " \t\n\r");
            b.skip_white = false;
        }
        if (b.literal) return b.literalText(s);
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
                try b.nbsp();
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

    fn url(b: *Builder, tok: Token, key: Str) !?Str {
        const value = tok.value(key) orelse return null;
        if (value.len == 0) return null; // removeallwhite duplicates via _Strdup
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
        if (tok.attribute("target") == null) return b.doc.target;
        return b.doc.targetid(tok.value("target") orelse "");
    }

    fn dimensions(b: *Builder, tok: Token, key: Str, default: []const Dimen) ![]const Dimen {
        const value = tok.value(key) orelse return default;
        var dims: [240]Dimen = undefined; // SMALLBUFSIZE in setdimarray
        var count: usize = 0;
        var coords = std.mem.tokenizeAny(u8, value, ", ");
        while (count < dims.len) : (count += 1) {
            dims[count] = try Dimen.parseWithWarnings(b.shared.warnings, coords.next() orelse break);
        }
        if (count == 0) return default;
        return b.a.dupe(Dimen, dims[0..count]);
    }

    fn frameset(b: *Builder, tok: Token) !void {
        const parent = b.shared.frameset;
        const set = try b.a.create(Kidinfo);
        const full = &[_]Dimen{comptime Dimen.make(.percent, 100)};
        const rows = try b.dimensions(tok, "rows", full);
        const cols = try b.dimensions(tok, "cols", full);
        set.* = .{
            .isframeset = true,
            .marginw = 0,
            .marginh = 0,
            .framebd = 0,
            .flags = 0,
            .nextframeset = parent,
            .rows = rows,
            .nrows = rows.len,
            .cols = cols,
            .ncols = cols.len,
        };
        if (parent) |outer| {
            set.next = outer.kidinfos;
            outer.kidinfos = set;
        } else b.doc.kidinfo = set;
        b.shared.frameset = set;
    }

    fn frameChild(b: *Builder, tok: Token) !void {
        const set = b.shared.frameset orelse return b.warn("warning: <FRAME> not in <FRAMESET>", .{});
        const kid = try set.insert(b.a);
        kid.src = try b.url(tok, "src");
        kid.name = tok.value("name");
        if (kid.name == null) {
            b.shared.unnamed_frames += 1;
            kid.name = try std.fmt.allocPrint(b.a, "_fr{d}", .{b.shared.unnamed_frames});
        }
        kid.marginw = try number(b.shared.warnings, tok, "marginwidth", 0);
        kid.marginh = try number(b.shared.warnings, tok, "marginheight", 0);
        kid.framebd = try number(b.shared.warnings, tok, "frameborder", 1);
        const scrolling = tok.attribute("scrolling") orelse "";
        if (std.ascii.eqlIgnoreCase(scrolling, "yes")) kid.flags = FRhscroll | FRvscroll;
        if (std.ascii.eqlIgnoreCase(scrolling, "no")) kid.flags = FRnoscroll;
        if (try flag(b.shared.warnings, tok, "noresize") != 0) kid.flags |= FRnoresize;
    }

    fn meta(b: *Builder, tok: Token) !void {
        const equiv = tok.value("http-equiv") orelse return;
        const eq = std.ascii.eqlIgnoreCase;
        if (eq(equiv, "refresh")) {
            b.doc.refresh = tok.value("content");
        } else if (eq(equiv, "content-script-type")) {
            const content = tok.value("content") orelse "";
            b.doc.scripttype = if (eq(content, "javascript") or eq(content, "jscript1.1") or eq(content, "jscript")) .javascript else .unknown;
            if (b.doc.scripttype == .unknown) try b.warn("unimplemented script type {s}", .{tok.value("content") orelse "<nil>"});
        }
    }

    fn standaloneImage(b: *Builder, img: *Iimage) !void {
        const item = try b.a.create(Item);
        item.* = .{ .anchorid = 0, .state = 0, .data = .{ .image = img } };
        img.item = item;
        b.doc.images = img;
    }

    fn backgroundImage(b: *Builder, tok: Token) !void {
        const src = try b.url(tok, "background") orelse return;
        const image_item = try b.a.create(Iimage);
        image_item.* = .{
            .imsrc = src,
            .altrep = null,
            .alignment = .none,
            .imwidth = 0,
            .imheight = 0,
            .hspace = 0,
            .vspace = 0,
            .border = 0,
            .usemap = null,
            .map = null,
            .ismap = false,
            .nextimage = b.doc.images,
        };
        b.doc.backgrounditem = image_item;
        try b.standaloneImage(image_item);
    }

    fn link(b: *Builder, name: ?Str, href: ?Str, frame: usize) !void {
        const a = try b.a.create(Anchor);
        b.shared.serial += 1;
        a.* = .{ .next = b.doc.anchors, .index = b.shared.serial, .name = name, .href = href, .target = frame };
        b.doc.anchors = a;
        b.anchor = b.shared.serial;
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
        const map = b.doc.maps orelse return b.warn("warning: <AREA> not inside <MAP>", .{});
        const shape = tok.value("shape") orelse "";
        const eq = std.ascii.eqlIgnoreCase;
        const entry = try b.a.create(Area);
        const coords = try b.dimensions(tok, "coords", &.{});
        entry.* = .{
            .next = map.areas,
            .shape = if (eq(shape, "circ") or eq(shape, "circle")) .circle else if (eq(shape, "poly") or eq(shape, "polygon")) .poly else .rect,
            .href = try b.url(tok, "href"),
            .target = try b.target(tok),
            .coords = coords,
            .ncoords = coords.len,
        };
        map.areas = entry;
    }

    // Consume only adjacent character data. The next tag must remain
    // available to the normal parser even for an unterminated control.
    fn pcdata(b: *Builder, scan: *html.Scanner) !?Str {
        var result: std.ArrayList(u8) = .empty;
        var ahead = scan.*;
        while (ahead.next()) |tok| {
            if (tok.kind != .text) break;
            try result.appendSlice(b.a, try tok.decodeText(b.a, ahead.rest.len != 0));
            scan.* = ahead;
        }
        if (result.items.len == 0) return null;
        const trimmed = std.mem.trim(u8, result.items, " \t\n\r");
        return if (trimmed.len == 0) result.items else trimmed;
    }

    fn newForm(b: *Builder, tok: Token) !*Form {
        const index = tok.is("isindex");
        const f = try b.a.create(Form);
        const name = if (index) null else if (tok.attribute("name") != null) tok.value("name") else tok.value("id");
        f.* = .{
            .next = b.doc.forms,
            .formid = if (b.doc.forms) |last| last.formid + 1 else 1,
            .name = name,
            .action = if (index) b.doc.base else try b.url(tok, "action") orelse b.doc.base,
            .target = try b.target(tok),
            .method = if (!index and std.ascii.eqlIgnoreCase(tok.attribute("method") orelse "", "post")) .post else .get,
        };
        b.doc.forms = f;
        return f;
    }

    fn inputField(b: *Builder, tok: Token) !void {
        const f = b.shared.current_form orelse return b.warn("<INPUT> not inside <FORM>", .{});
        const kind = inputType(tok) orelse blk: {
            try b.warn("warning: name not found in table lookup: {s}", .{tok.value("type") orelse "<nil>"});
            break :blk FieldType.text;
        };
        const field = try f.newField(b.a, kind, tok.value("name"));
        field.value = tok.value("value");
        field.size = try number(b.shared.warnings, tok, "size", 0);
        field.maxlength = try number(b.shared.warnings, tok, "maxlength", 1000);
        if (try flag(b.shared.warnings, tok, "checked") != 0) field.flags = FFchecked;

        // Invalid fields still consume a field ID but have no layout item.
        switch (field.ftype) {
            .text, .password, .file => if (field.size == 0) {
                field.size = 20;
            },
            .checkbox => {
                if (field.name == null) return b.warn("warning: checkbox form field missing name", .{});
                if (field.value == null) field.value = "1";
            },
            .radio => if (field.name == null or field.value == null) return b.warn("warning: radio form field missing name or value", .{}),
            .submit => {
                if (field.value == null) field.value = "Submit";
                if (field.name == null) field.name = "_no_name_submit_";
            },
            .image => {
                const src = try b.url(tok, "src") orelse return b.warn("warning: image form field missing src", .{});
                const img = try b.a.create(Iimage);
                img.* = .{
                    .imsrc = src,
                    .altrep = if (tok.attribute("alt") != null) tok.value("alt") else "Submit",
                    .alignment = alignment(tok, .bottom),
                    .imwidth = try number(b.shared.warnings, tok, "width", 0),
                    .imheight = try number(b.shared.warnings, tok, "height", 0),
                    .hspace = 0,
                    .vspace = 0,
                    .border = 0,
                    .usemap = null,
                    .map = null,
                    .ismap = false,
                    .nextimage = b.doc.images,
                };
                try b.standaloneImage(img);
                field.image = img;
            },
            .reset => if (field.value == null) {
                field.value = "Reset";
            },
            .button => if (field.value == null) {
                field.value = " ";
            },
            .hidden => {},
            .select, .textarea => unreachable,
        }
        _ = try b.tagged(tok, .{ .formfield = field });
    }

    fn control(b: *Builder, tok: Token, scan: *html.Scanner) !void {
        if (tok.is("option") or tok.kind == .end) {
            const head = if (b.shared.current_form) |f| f.fields else null;
            if (head == null or head.?.ftype != .select) {
                if (tok.is("option")) return b.warn("warning: <OPTION> not in <SELECT>", .{});
                if (head == null) try b.warn("warning: unexpected </SELECT>", .{});
                return;
            }
            const field = head.?;
            if (tok.kind == .end) {
                if (tok.is("select")) reverseList(&field.options);
                return;
            }
            const option = try b.a.create(Option);
            const display = try b.pcdata(scan);
            option.* = .{
                .next = field.options,
                .selected = try flag(b.shared.warnings, tok, "selected"),
                .display = display,
                .value = tok.value("value") orelse display,
            };
            field.options = option;
            return;
        }
        const select = tok.is("select");
        const f = b.shared.current_form orelse return b.warn("<{s}> not inside <FORM>", .{if (select) "SELECT" else "TEXTAREA"});
        const field = try f.newField(b.a, if (select) .select else .textarea, tok.value("name"));
        if (select) {
            field.size = try number(b.shared.warnings, tok, "size", 0);
            if (try flag(b.shared.warnings, tok, "multiple") != 0) field.flags = FFmultiple;
            _ = try b.pcdata(scan);
        } else {
            field.rows = try number(b.shared.warnings, tok, "rows", 3);
            field.cols = try number(b.shared.warnings, tok, "cols", 50);
            field.value = try b.pcdata(scan);
        }
        _ = try b.tagged(tok, .{ .formfield = field });
    }

    fn image(b: *Builder, tok: Token) !void {
        const old = b.anchor;
        defer b.anchor = old;
        var map: ?*Map = null;
        if (tok.value("usemap")) |value| {
            if (std.mem.startsWith(u8, value, "#")) {
                map = try b.getMap(value[1..]);
                if (old == 0) try b.link(null, null, b.doc.target);
            } else try b.warn("warning: can't handle non-local map {s}", .{value});
        }
        const src = try b.url(tok, "src") orelse return b.warn("warning: <img> has no src attribute", .{});
        const side = alignment(tok, .bottom);
        const floating = side == .left or side == .right;
        const img = try b.a.create(Iimage);
        img.* = .{
            .imsrc = src,
            .altrep = tok.value("alt"),
            .alignment = side,
            .imwidth = try number(b.shared.warnings, tok, "width", 0),
            .imheight = try number(b.shared.warnings, tok, "height", 0),
            .hspace = @truncate(try number(b.shared.warnings, tok, "hspace", 0)),
            .vspace = @truncate(try number(b.shared.warnings, tok, "vspace", 0)),
            .border = @truncate(try number(b.shared.warnings, tok, "border", if (b.anchor != 0) 2 else 0)),
            .usemap = if (map) |m| m.name else null,
            .map = map,
            .ismap = try flag(b.shared.warnings, tok, "ismap") != 0,
            .nextimage = b.doc.images,
        };
        if (!b.skipping) b.doc.images = img;
        if (floating) {
            // build.c applies the float default only for an absent attribute.
            if (tok.attributeEntry("hspace") == null) img.hspace = 2;
            const wrapper = try b.tagged(tok, .{ .float = img });
            img.item = &wrapper.floating.?.item;
        } else {
            b.skip_white = false;
            img.item = try b.tagged(tok, .{ .image = img });
        }
    }
};

// Unknown closing names receive Notfound in lex.c, the same token as
// unknown opening names. Only the tags in its HTML vocabulary carry RBRA.
fn isClosingTag(tok: Token) bool {
    return tok.kind == .end and tagName(tok) != null;
}

pub fn tagName(tok: Token) ?Str {
    const names = "a abbr acronym address applet area b base basefont bdo big blink blockquote body bq br button " ++
        "caption center cite code col colgroup dd del dfn dir div dl dt em fieldset font form frame frameset " ++
        "h1 h2 h3 h4 h5 h6 head hr html i iframe img input ins isindex kbd label legend li link map menu meta " ++
        "nobr noframes noscript object ol optgroup option p param pre q s samp script select small span strike " ++
        "strong style sub sup table tbody td textarea tfoot th thead title tr tt u ul var";
    var tags = std.mem.tokenizeScalar(u8, names, ' ');
    while (tags.next()) |name| if (tok.is(name)) return name;
    return null;
}

fn heading(tok: Token) ?u8 {
    if (tok.text.len == 2 and std.ascii.toLower(tok.text[0]) == 'h' and tok.text[1] >= '1' and tok.text[1] <= '6') return tok.text[1] - '0';
    return null;
}

fn color(tok: Token, key: Str, default: u32) u32 {
    var value = tok.value(key) orelse return default;
    const names = [_]struct { Str, u32 }{
        .{ "aqua", 0x00ffff },   .{ "black", 0 },        .{ "blue", 0xcc },       .{ "fuchsia", 0xff00ff },
        .{ "gray", 0x808080 },   .{ "green", 0x008000 }, .{ "lime", 0x00ff00 },   .{ "maroon", 0x800000 },
        .{ "navy", 0x80 },       .{ "olive", 0x808000 }, .{ "purple", 0x800080 }, .{ "red", 0xff0000 },
        .{ "silver", 0xc0c0c0 }, .{ "teal", 0x008080 },  .{ "white", 0xffffff },  .{ "yellow", 0xffff00 },
    };
    for (names) |entry| if (std.ascii.eqlIgnoreCase(value, entry[0])) return entry[1];
    if (std.mem.startsWith(u8, value, "#")) value = value[1..];
    // color() accepts _Strtol(..., 16) only when it consumes the whole
    // suffix. A bare '#' leaves an empty suffix and therefore gives zero.
    return @bitCast(integer(value, 16, null) orelse return default);
}

fn font(tok: Token) ?u8 {
    if (tok.is("b") or tok.is("strong")) return FntB;
    if (tok.is("i") or tok.is("em") or tok.is("cite") or tok.is("var") or tok.is("dfn") or tok.is("address")) return FntI;
    if (tok.is("tt") or tok.is("code") or tok.is("kbd") or tok.is("samp")) return FntT;
    return null;
}

// Keep document-wide maps, anchor IDs and forms shared while a caption
// or a cell collects its own item list and formatting state.
const TableContext = struct {
    parent: ?*TableContext,
    table: *Table,
    rows: std.ArrayList(Tablerow) = .empty,
    active: ?*Tablecell = null,

    fn start(b: *Builder, tok: Token) !void {
        b.skip_white = false;
        const table = try b.a.create(Table);
        b.shared.table_count += 1;
        table.* = .{
            .tableid = b.shared.table_count,
            .alignment = .{ .halign = alignment(tok, .none), .valign = alignAttr(tok, "valign", .none) },
            .width = try Dimen.parseWithWarnings(b.shared.warnings, tok.attribute("width") orelse ""),
            .border = try flag(b.shared.warnings, tok, "border"),
            .cellspacing = try number(b.shared.warnings, tok, "cellspacing", 5),
            .cellpadding = try number(b.shared.warnings, tok, "cellpadding", 1),
            .background = .{ .color = color(tok, "bgcolor", b.background.color) },
        };
        const ctx = try b.a.create(TableContext);
        ctx.* = .{ .parent = b.shared.table, .table = table };
        b.shared.table = ctx;
    }

    fn finishCell(ctx: *TableContext, b: *Builder) !void {
        const cell = ctx.active orelse return;
        const outer = b.shared.states.pop() orelse return b.warn("warning: parse state stack is wrong", .{});
        if (b.last) |last| {
            if (last.data == .text and last.state & IFnobrk == 0) {
                const trimmed = std.mem.trimEnd(u8, last.data.text.s, white);
                if (trimmed.len != 0) last.data.text.s = trimmed;
            }
        }
        cell.content = b.first;
        cell.flags &= ~@as(u8, TFparsing);
        b.* = outer;
        ctx.active = null;
    }

    fn handle(ctx: *TableContext, b: *Builder, tok: Token) !void {
        const open = tok.kind == .start;
        if (tok.is("caption")) {
            if (open) {
                if (ctx.table.caption != null) return b.warn("warning: more than one <CAPTION> in <TABLE>", .{});
                ctx.table.caption_place = alignment(tok, .top);
                try b.shared.states.append(b.a, b.*);
                b.* = .{ .doc = b.doc, .a = b.a, .shared = b.shared };
            } else {
                const outer = b.shared.states.pop() orelse return b.warn("warning: unexpected </CAPTION>", .{});
                ctx.table.caption = b.first;
                b.* = outer;
            }
            return;
        }
        // TR, TD and TH end the current paragraph without a break
        // before finishcell restores the surrounding formatting state.
        if (open) b.endParagraph();
        try ctx.finishCell(b);
        if (tok.is("tr")) {
            if (open) {
                // The previous row stays closed even if this row is empty
                // and discarded before another cell starts.
                if (ctx.rows.items.len != 0) ctx.rows.items[ctx.rows.items.len - 1].flags = 0;
                try ctx.rows.append(b.a, .{
                    .alignment = .{ .halign = alignment(tok, .none), .valign = alignAttr(tok, "valign", .none) },
                    .background = .{ .color = color(tok, "bgcolor", ctx.table.background.color) },
                });
            } else if (ctx.rows.items.len != 0) {
                const row = &ctx.rows.items[ctx.rows.items.len - 1];
                if (row.cells == null) {
                    try b.warn("warning: empty row", .{});
                    _ = ctx.rows.pop();
                } else row.flags = 0;
            } else try b.warn("warning: unexpected </TR>", .{});
            return;
        }
        if (!open) return;
        if (ctx.rows.items.len == 0 or ctx.rows.items[ctx.rows.items.len - 1].flags == 0)
            try ctx.rows.append(b.a, .{ .background = ctx.table.background });
        const row = &ctx.rows.items[ctx.rows.items.len - 1];
        const header = tok.is("th");
        const nowrap = try flag(b.shared.warnings, tok, "nowrap") != 0;
        const cell = try b.a.create(Tablecell);
        const halign: Align = if (row.alignment.halign != .none) row.alignment.halign else if (header) .center else .left;
        const valign: Align = if (row.alignment.valign != .none) row.alignment.valign else .middle;
        cell.* = .{
            .next = ctx.table.cells,
            .nextinrow = row.cells,
            .cellid = if (ctx.table.cells) |prev| prev.cellid + 1 else 1,
            .rowspan = try number(b.shared.warnings, tok, "rowspan", 1),
            .colspan = try columnSpan(b.shared.warnings, tok),
            .alignment = .{ .halign = alignment(tok, halign), .valign = alignAttr(tok, "valign", valign) },
            .flags = TFparsing,
            .wspec = try Dimen.parseWithWarnings(b.shared.warnings, tok.attribute("width") orelse ""),
            .hspec = try number(b.shared.warnings, tok, "height", 0),
            .background = .{ .color = color(tok, "bgcolor", row.background.color) },
        };
        if (header) cell.flags |= TFisth;
        if (nowrap) cell.flags |= TFnowrap;
        ctx.table.cells = cell;
        row.cells = cell;
        ctx.active = cell;
        try b.shared.states.append(b.a, b.*);
        const outer = &b.shared.states.items[b.shared.states.items.len - 1];
        b.* = .{
            .doc = outer.doc,
            .shared = outer.shared,
            .a = outer.a,
            .anchor = outer.anchor,
            .background = cell.background,
            .skip_white = true,
            .state = if (nowrap) 0 else IFwrap,
            .fonts = outer.fonts,
            .sizes = outer.sizes,
            .foreground = outer.foreground,
            .colors = outer.colors,
            .size_adjust = outer.size_adjust,
            .header_bold = header or outer.header_bold,
        };
    }

    fn close(ctx: *TableContext, b: *Builder, closing: ?Token) !void {
        try ctx.finishCell(b);
        const table = ctx.table;
        b.shared.table = ctx.parent;
        table.next = b.doc.tables;
        b.doc.tables = table;
        if (closing != null or table.cells != null) b.skipping = false;
        if (table.cells == null) return;
        try table.finish(b.a, ctx.rows.items);
        const side = table.alignment.halign;
        if (closing == null) {
            _ = try b.add(.{ .table = table });
        } else if (side == .left or side == .right) {
            // The float wrapper receives the closing token. Ordinary
            // tables get no attributes because newtable clears tabletok.
            _ = try b.tagged(closing.?, .{ .float_table = table });
        } else {
            if (side == .center) {
                b.justify.push(.center);
                b.updateJustification();
            }
            b.block(false);
            _ = try b.add(.{ .table = table });
            if (side == .center) {
                b.justify.pop();
                b.updateJustification();
            }
        }
        b.lineBreak(false);
    }
};

pub fn parsehtml(allocator: std.mem.Allocator, data: Str, src: Str, encoding: html.Encoding) !Docinfo {
    return parsehtmlWithTargets(allocator, data, src, encoding, null);
}

/// Pass the same map to each parse to preserve libhtml target IDs across
/// documents. The caller must keep a supplied map alive until all documents
/// using it have been released. Null selects a private map.
pub fn parsehtmlWithTargets(allocator: std.mem.Allocator, data: Str, src: Str, encoding: html.Encoding, targets: ?*TargetMap) !Docinfo {
    return parseDocument(allocator, data, src, encoding, .{ .targets = targets });
}

/// TextPlain input uses the same literal line, tab and space handling as PRE,
/// without interpreting tags or character references.
pub fn parseplain(allocator: std.mem.Allocator, data: Str, src: Str, encoding: html.Encoding) !Docinfo {
    return parseDocument(allocator, data, src, encoding, .{ .media = .plain });
}

pub const ParseOptions = struct {
    media: MediaType = .html,
    targets: ?*TargetMap = null,
    /// Collect libhtml lexer and builder warnings without enabling traces.
    warnings: ?*std.Io.Writer = null,
    /// Send the level-one dbgbuild checks and item dump to this writer.
    debug_build: ?*std.Io.Writer = null,
    /// Send the lexer summary and backtracking diagnostics to this writer.
    debug_lex: ?*std.Io.Writer = null,
    /// Include tokens in the enabled diagnostics, like dbglex/dbgbuild = 2.
    trace_tokens: bool = false,
};

/// Like parsehtml in libhtml, keep the original media type in Docinfo and
/// use literal line handling for every type other than TextHtml.
pub fn parseDocument(allocator: std.mem.Allocator, data: Str, src: Str, encoding: html.Encoding, options: ParseOptions) !Docinfo {
    var doc = try buildDocument(allocator, data, src, encoding, options);
    errdefer doc.deinit();
    if (options.debug_build) |out| {
        if (!try html.validitems(out, doc.items)) return error.InvalidItems;
        if (doc.items != null) {
            try html.printitems(out, doc.items, "getitems returning:");
        } else try out.writeAll("getitems returning nil\n");
    }
    return doc;
}

fn buildDocument(allocator: std.mem.Allocator, data: Str, src: Str, encoding: html.Encoding, options: ParseOptions) !Docinfo {
    const trace = if (options.trace_tokens) options.debug_build else null;
    const media = options.media;
    var doc = Docinfo{ .arena = .init(allocator), .src = undefined, .base = undefined, .chset = encoding, .mediatype = media, .targets = .init(allocator), .shared_targets = options.targets };
    errdefer doc.deinit();
    const a = doc.arena.allocator();
    doc.src = try a.dupe(u8, src);
    doc.base = doc.src;
    var shared: Shared = .{ .warnings = options.warnings };
    var b = Builder{ .doc = &doc, .a = a, .shared = &shared };
    var lex: ?html.LexTrace = if (options.debug_lex != null or options.warnings != null) .{
        .out = options.debug_lex,
        .warnings = options.warnings,
        .verbose = options.trace_tokens,
    } else null;
    const normalized = if (lex) |*l| try l.run(a, data, encoding, media == .html) else if (media == .html) try html.sourceMarkup(a, data, encoding) else try html.sourceText(a, data, encoding);
    if (media != .html) {
        b.state = 0;
        b.literal = true;
        b.fonts.push(FntT);
        // getplaindata emits one token per line, including the newline.
        var rest = normalized;
        while (rest.len != 0) {
            const end = if (std.mem.findScalar(u8, rest, '\n')) |i| i + 1 else rest.len;
            const line = rest[0..end];
            if (trace) |out| try @import("htmlinspect.zig").traceToken(out, b.state, if (options.debug_lex != null) lex.?.offset(line) else null, a, .{ .kind = .text, .text = line, .raw = true }, false);
            try b.literalText(line);
            rest = rest[end..];
        }
        doc.items = b.first;
        return doc;
    }
    var scan = html.Scanner{ .rest = normalized };
    var previous: ?Token = null;
    while (scan.next()) |raw| {
        // C emits one script token, even across omitted declaration lines.
        const tok = try scan.joinScript(a, try raw.decodeAttributes(a));
        if (tok.raw) scan.script = null;
        if (trace) |out| {
            const offset = if (options.debug_lex != null) lex.?.tokenOffset(raw, scan) else null;
            try @import("htmlinspect.zig").traceToken(out, b.state, offset, a, tok, scan.rest.len != 0);
        }
        defer previous = raw;
        const open = tok.kind == .start;
        if (tok.kind == .text) {
            // Skipping suppresses insertion, not the whitespace and
            // nonbreaking-space transitions performed by addtext.
            try b.addData(tok, previous, scan);
        } else if (open and tok.is("title")) {
            doc.doctitle = try b.pcdata(&scan);
        } else if (tok.is("script") or tok.is("style") or tok.is("noframes")) {
            if (open) {
                if (tok.is("script")) try b.warn("warning: <SCRIPT> ignored", .{});
                if (tok.is("style")) try b.warn("warning: unimplemented <STYLE>", .{});
            }
            b.skipping = open;
        } else if (!open and tok.is("head")) {
            b.skipping = false;
        } else if (open and tok.is("meta")) {
            if (!b.skipping) try b.meta(tok);
        } else if (tok.is("frameset")) {
            if (open) {
                try b.frameset(tok);
            } else if (shared.frameset) |set| {
                try set.finish(a);
                shared.frameset = set.nextframeset;
                // The outer closing tag terminates parsing and suppresses
                // even items preceding the frameset (build.c return_ans).
                if (shared.frameset == null) return doc;
            } else try b.warn("warning: unexpected </FRAMESET>", .{});
        } else if (open and tok.is("frame")) {
            try b.frameChild(tok);
        } else if (tok.is("nobr")) {
            if (open) {
                b.skip_white = false;
                b.state &= ~@as(u32, IFwrap);
            } else b.state |= IFwrap;
        } else if (open and tok.is("base")) {
            doc.base = try b.url(tok, "href") orelse doc.base;
            doc.target = try b.target(tok);
        } else if (tok.is("a")) {
            // A nested opener clears the anchor ID without popping the
            // outer color and underline. Only a matching closer pops.
            if (!open and b.anchor != 0) {
                _ = b.lines.pop();
                b.popColor();
            }
            if (open and b.anchor != 0) try b.warn("warning: nested <A> or missing </A>", .{});
            b.anchor = 0;
            if (!open) continue;
            var name = tok.value("name");
            if (try b.url(tok, "href")) |href| {
                try b.link(name, href, try b.target(tok));
                // The link takes ownership of the original name. _Strdup
                // returns nil for a leading NUL when copying it for the dest.
                if (name != null and name.?.len == 0) name = null;
                b.lines.push(ULunder);
                b.pushColor(doc.link);
            }
            if (name) |dest| {
                const d = try a.create(DestAnchor);
                b.shared.serial += 1;
                const marker = try b.tagged(tok, .{ .spacer = .none });
                // build.c records lastit after insertion. Skipping leaves it
                // unchanged. Before the first item, keep a detached spacer in
                // place of the C parser's temporary list head.
                d.* = .{ .next = doc.dests, .index = b.shared.serial, .name = dest, .item = b.last orelse marker };
                doc.dests = d;
            }
        } else if (tok.is("table")) {
            if (open) {
                try TableContext.start(&b, tok);
            } else if (shared.table) |ctx| {
                if (ctx.table.cells == null) try b.warn("warning: <TABLE> has no cells", .{});
                try ctx.close(&b, tok);
            } else try b.warn("warning: unexpected </TABLE>", .{});
        } else if (tok.is("caption") or tok.is("tr") or tok.is("th") or tok.is("td")) {
            if (shared.table) |ctx| {
                try ctx.handle(&b, tok);
            } else if (tok.is("caption")) {
                if (open) try b.warn("warning: <CAPTION> outside <TABLE>", .{}) else try b.warn("warning: unexpected </CAPTION>", .{});
            }
        } else if (tok.is("blockquote")) {
            b.block(true);
            b.indent(if (open) 1 else -1);
        } else if (tok.is("ol") or tok.is("ul") or tok.is("dir") or tok.is("menu")) {
            try b.list(tok);
        } else if (tok.is("li")) {
            try b.listItem(tok);
        } else if (tok.is("dl") or tok.is("dt") or tok.is("dd")) {
            try b.definition(tok);
        } else if (tok.is("form")) {
            b.block(true);
            if (open) {
                if (b.shared.current_form != null) {
                    try b.warn("warning: <FORM> nested inside another", .{});
                    continue;
                }
                if (tok.value("enctype")) |enc| {
                    if (!std.mem.eql(u8, enc, "application/x-www-form-urlencoded"))
                        try b.warn("form enctype {s} not handled", .{enc});
                }
                b.shared.current_form = try b.newForm(tok);
            } else if (b.shared.current_form) |f| {
                reverseList(&f.fields);
                b.shared.current_form = null;
            } else try b.warn("warning: unexpected </FORM>", .{});
        } else if (open and tok.is("isindex")) {
            b.block(true);
            b.skip_white = false;
            // Keep an explicitly empty prompt distinct from the default.
            const value = tok.attribute("prompt") orelse "Index search terms:";
            const prompt = try b.add(b.textData(value));
            prompt.genattr = try b.metadata(tok, false);
            const f = try b.newForm(tok);
            const field = try f.newField(a, .text, "_ISINDEX_");
            field.size = 50;
            field.maxlength = 1000;
            _ = try b.tagged(tok, .{ .formfield = field });
            b.lineBreak(true);
        } else if (open and tok.is("input")) {
            b.skip_white = false;
            try b.inputField(tok);
        } else if (tok.is("select") or (open and (tok.is("option") or tok.is("textarea")))) {
            try b.control(tok, &scan);
        } else if (tok.is("map")) {
            if (open) {
                if (tok.value("name")) |name| b.shared.current_map = try b.getMap(name);
            } else if (b.shared.current_map) |map| reverseList(&map.areas) else try b.warn("warning: unexpected </MAP>", .{});
        } else if (open and tok.is("area")) {
            try b.area(tok);
        } else if (open and tok.is("img")) {
            try b.image(tok);
        } else if (tok.is("hr")) {
            b.block(false);
            if (!open) continue;
            const size = try number(b.shared.warnings, tok, "size", 2);
            const width = try Dimen.parseWithWarnings(b.shared.warnings, tok.attribute("width") orelse "");
            _ = try b.tagged(tok, .{
                .rule = .{
                    .alignment = alignment(tok, .center),
                    .size = size,
                    // Irule.noshade is an unsigned byte, even for numeric flags.
                    .noshade = (try flag(b.shared.warnings, tok, "noshade")) & 0xff != 0,
                    .wspec = if (dimenkind(width) == .none) Dimen.make(.percent, 100) else width,
                },
            });
            b.lineBreak(false);
        } else if (tok.is("p") or tok.is("div") or tok.is("center") or heading(tok) != null) {
            b.formattedBlock(tok, heading(tok));
        } else if (tok.is("pre")) {
            if (open or b.literal) b.header_bold = false;
            b.block(true);
            if (open) {
                b.skip_white = false;
                b.state &= ~@as(u32, IFwrap);
                b.fonts.push(FntT);
            } else {
                b.state |= IFwrap;
                if (b.literal) b.fonts.pop();
            }
            b.literal = open;
        } else if (open and tok.is("br")) {
            try b.hardBreak();
            const clear = tok.attribute("clear") orelse "";
            if (std.ascii.eqlIgnoreCase(clear, "all") or std.ascii.eqlIgnoreCase(clear, "left")) b.state |= IFcleft;
            if (std.ascii.eqlIgnoreCase(clear, "all") or std.ascii.eqlIgnoreCase(clear, "right")) b.state |= IFcright;
        } else if (open and tok.is("body")) {
            b.skipping = false;
            doc.background.color = color(tok, "bgcolor", doc.background.color);
            try b.backgroundImage(tok);
            b.background = doc.background;
            doc.text = color(tok, "text", doc.text);
            doc.link = color(tok, "link", doc.link);
            doc.vlink = color(tok, "vlink", doc.vlink);
            doc.alink = color(tok, "alink", doc.alink);
            if (doc.text != b.foreground) {
                b.foreground = doc.text;
                b.colors.len = 0;
            }
        } else if (open and tok.is("basefont")) {
            b.size_adjust = if (tok.value("size")) |v| try checkedDecimal(b.shared.warnings, v) -% 3 else 0;
        } else if (tok.is("font")) {
            if (!open and b.colors.len == 0) {
                try b.warn("warning: unexpected </FONT>", .{});
                continue;
            }
            b.header_bold = false;
            if (open) {
                var sz = b.sizes.top() orelse Normal;
                if (tok.value("size")) |input| {
                    sz = switch (if (input.len == 0) 0 else input[0]) {
                        '+' => Normal +% b.size_adjust +% signedDecimal(input[1..]),
                        '-' => Normal +% b.size_adjust -% signedDecimal(input[1..]),
                        else => signedDecimal(input) -% 1,
                    };
                }
                b.sizes.push(sz);
                b.pushColor(color(tok, "color", b.foreground));
            } else {
                b.popColor();
                b.sizes.pop();
            }
        } else if (tok.is("big") or tok.is("small")) {
            b.header_bold = false;
            if (open) b.sizes.push(b.size_adjust +% @as(i32, if (tok.is("big")) Large else Small)) else b.sizes.pop();
        } else if (tok.is("sup") or tok.is("sub")) {
            if (open or b.offsets.current != null) b.header_bold = false;
            if (open) {
                const offset = b.offsets.current orelse Voffbias;
                b.offsets.push(if (tok.is("sup")) offset -% 6 else offset +% 4);
                b.sizes.push((b.sizes.top() orelse Normal) -% 1);
            } else if (b.offsets.pop() != null) b.sizes.pop();
        } else if (font(tok)) |style| {
            b.header_bold = false;
            if (tok.is("address")) b.block(true);
            if (open) b.fonts.push(style) else b.fonts.pop();
        } else if (tok.is("u") or tok.is("strike")) {
            if (open) b.lines.push(if (tok.is("u")) ULunder else ULmid) else _ = b.lines.pop();
        } else if (options.warnings != null) {
            if (tok.is("applet")) {
                if (open) try b.warn("warning: <APPLET> ignored", .{});
            } else if (tagName(tok)) |name| {
                for ([_]Str{ "bdo", "button", "del", "fieldset", "iframe", "ins", "label", "legend", "object", "optgroup", "span" }) |key| {
                    if (tok.is(key)) try b.warn("warning: unimplemented HTML tag: {s}", .{name});
                }
                for ([_]Str{ "blink", "bq", "col", "colgroup", "q", "s", "tbody", "tfoot", "thead" }) |key| {
                    if (tok.is(key)) try b.warn("warning: unknown HTML tag: <nil>", .{});
                }
            } else try b.warn("warning: unknown HTML tag: {s}", .{tok.text[0..@min(2000, tok.text.len)]});
        }
    }
    while (shared.table) |ctx| {
        try b.warn("warning: <TABLE> not closed", .{});
        try ctx.close(&b, null);
    }
    // A missing </caption> leaves the following items in a nested state.
    // lastps returns only the outer document, including after </table>.
    doc.items = if (shared.states.items.len == 0) b.first else shared.states.items[0].first;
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

test "libhtml dimension units consume runes and convert using signed int intermediates" {
    const t = std.testing;
    var doc = try parsehtml(t.allocator, "<hr width=2.5499CM%><hr width=12.5pi*><hr width=300cm><hr width=500cm>" ++
        "<hr width=3000000><hr width=4294969><hr width=12αβ%><hr width=45π%><hr width=45000in*><hr width=4294967299>", "", .utf8);
    defer doc.deinit();
    var item = doc.items;
    for ([_]u32{ 0x40000064, 0x600000d0, 0x20000000, 0x20000ad7, 0x20000000, 0x20000001, 0x4000000c, 0x2000002d, 0x600320e8, 0x20000003 }) |expected| {
        try t.expectEqual(expected, item.?.data.rule.wspec.kindspec);
        item = item.?.next;
    }
}

test "libhtml dimension lists split on commas and literal spaces" {
    const t = std.testing;
    var doc = try parsehtml(t.allocator, "<frameset rows='12&#9;13,20&#10;30,40 50,60&#12;70,80&#13;90'></frameset>", "", .utf8);
    defer doc.deinit();
    const rows = doc.kidinfo.?.rows;
    try t.expectEqual(6, rows.len);
    for ([_]u32{ 12, 20, 40, 50, 60, 80 }, rows) |expected, row| try t.expectEqual(expected, dimenspec(row));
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

test "libhtml heading, center, div and paragraph states" {
    const t = std.testing;
    var doc = try parsehtml(t.allocator, "<h1 align=center>Big</h1><h2>Two</h2><h6>Six</h6>" ++
        "<center>X<div align=right>Y</div>Z</center><p align=center>par</p>tail", "", .utf8);
    defer doc.deinit();
    var it = doc.items;
    const states = [_]u32{ 0x9c800000, 0xdc000000, 0xdc000000, 0xdc800000, 0x85000000, 0x84800000, 0xc4800000, 0xc4000000 };
    for (states, [_]u8{ 14, 3, 0, 2, 2, 2, 2, 2 }) |state, fnt| {
        try t.expectEqual(state, it.?.state);
        try t.expectEqual(fnt, it.?.data.text.fnt);
        it = it.?.next;
    }
    try t.expect(it == null);
}

test "libhtml nested sizes and vertical offsets" {
    const t = std.testing;
    var doc = try parsehtml(t.allocator, "<basefont size=4><big>X</big><small>s</small><font color=red size=+1>r<sup>2<sub>x</sub></sup></font>" ++
        "<sub>3</sub><font color=#abc size=8>z</font>tail", "", .utf8);
    defer doc.deinit();
    var it = doc.items;
    const colors = [_]u32{ 0, 0, 0xff0000, 0xff0000, 0xff0000, 0, 0xabc, 0 };
    for (colors, [_]u8{ 4, 2, 4, 3, 2, 1, 4, 2 }, [_]u8{ 128, 128, 128, 122, 126, 132, 128, 128 }) |fg, fnt, voff| {
        try t.expectEqual(fg, it.?.data.text.fg);
        try t.expectEqual(fnt, it.?.data.text.fnt);
        try t.expectEqual(voff, it.?.data.text.voff);
        it = it.?.next;
    }
    try t.expect(it == null);
}

test "libhtml restores body and font colors around links" {
    var doc = try parsehtml(std.testing.allocator, "<body text=#123456 link=green><font color=blue>X<a href=d>t</a>z</font>" ++
        "<font color=bad>B</font><font color=orange>O</font>Q", "", .utf8);
    defer doc.deinit();
    var it = doc.items;
    for ([_]u32{ 0xcc, 0x8000, 0xcc, 0xbad, 0x123456, 0x123456 }) |fg| {
        try std.testing.expectEqual(fg, it.?.data.text.fg);
        it = it.?.next;
    }
}

test "libhtml preformatted tabs and breaks" {
    const t = std.testing;
    var doc = try parsehtml(t.allocator, "<pre>\nhello  \nabc\tdef\n\n123  </pre>text", "", .utf8);
    defer doc.deinit();
    try t.expectEqual(.vline, doc.items.?.data.spacer);
    try t.expectEqual(IFnobrk, doc.items.?.state);
    var it = doc.items.?.next;
    for ([_]Str{ "hello", "abc     ", "def", "123  ", "text" }, [_]u32{ IFbrk, IFbrk, 0, IFbrk, 0xc4000000 }) |s, state| {
        try t.expectEqualStrings(s, it.?.data.text.s);
        try t.expectEqual(state, it.?.state);
        try t.expectEqual(@as(u8, if (state & IFwrap == 0) 17 else 2), it.?.data.text.fnt);
        it = it.?.next;
    }
}

test {
    _ = @import("htmlforms_test.zig");
    _ = @import("htmllists_test.zig");
}

test "libhtml generic attributes remain on the originating item" {
    const t = std.testing;
    var doc = try parsehtml(t.allocator, "<hr id='' id=second title=first title=second class=bar class=baz>" ++
        "<a name=anchor id=go href=v title=link onclick=handler>text</a>" ++
        "<img src=x align=left style='s' onclick=one onclick=two>", "", .utf8);
    defer doc.deinit();
    const rule = doc.items.?;
    try t.expect(rule.genattr.?.id == null);
    try t.expectEqualStrings("bar", rule.genattr.?.class.?);
    try t.expectEqualStrings("first", rule.genattr.?.title.?);
    const dest = rule.next.?;
    try t.expectEqualStrings("go", dest.genattr.?.id.?);
    try t.expectEqualStrings("link", dest.genattr.?.title.?);
    try t.expectEqualStrings("handler", dest.genattr.?.events.?.script.?);
    try t.expect(dest.next.?.genattr == null);
    const float = dest.next.?.next.?;
    try t.expectEqualStrings("s", float.genattr.?.style.?);
    try t.expectEqualStrings("one", float.genattr.?.events.?.script.?);
    try t.expectEqualStrings("two", float.genattr.?.events.?.next.?.script.?);
}

test "libhtml passive events preserve source order and share formfield metadata" {
    const t = std.testing;
    var doc = try parsehtml(t.allocator, "<ul id=y><li class=foo>item</ul><img src=x class=c id=i style=t title='x &amp; y' " ++
        "onclick=one onchange=two onload=three><form><input id=z onclick=first onfocus=second></form>", "", .utf8);
    defer doc.deinit();
    const marker = doc.items.?;
    try t.expect(marker.genattr == null and marker.next.?.genattr == null);
    const img = marker.next.?.next.?;
    try t.expectEqualStrings("x & y", img.genattr.?.title.?);
    var events = img.genattr.?.events;
    for ([_]SEvent.Kind{ .onclick, .onchange, .onload }, [_]Str{ "one", "two", "three" }) |kind, value| {
        try t.expectEqual(kind, events.?.type);
        try t.expectEqualStrings(value, events.?.script.?);
        events = events.?.next;
    }
    try t.expect(events == null);
    const control = img.next.?;
    try t.expect(control.genattr.?.events == doc.forms.?.fields.?.events);
    try t.expectEqual(.onfocus, control.genattr.?.events.?.next.?.type);
}

test "libhtml isindex prompt consumes attribute values before creating field" {
    var doc = try parsehtml(std.testing.allocator, "<isindex title=q onclick=hi>", "", .utf8);
    defer doc.deinit();
    const prompt = doc.items.?;
    try std.testing.expectEqualStrings("q", prompt.genattr.?.title.?);
    try std.testing.expectEqualStrings("hi", prompt.genattr.?.events.?.script.?);
    const field = prompt.next.?;
    try std.testing.expect(field.genattr.?.title == null);
    try std.testing.expect(field.genattr.?.events.?.script == null);
    try std.testing.expect(field.data.formfield.events == null);
}

test "libhtml nested framesets fill slots and terminate parsing at the outer close" {
    const t = std.testing;
    var doc = try parsehtml(t.allocator, "<title>A &amp; B</title>before<frameset rows='20%,*' cols='100 2*'>" ++
        "<frame src=' a b ' scrolling=no noresize><frame src=c name=x scrolling=yes frameborder=0 marginwidth=3 marginheight=4>" ++
        "<frameset cols='*,*'><frame src=y></frameset></frameset><title>ignored</title>after", "source", .utf8);
    defer doc.deinit();
    try t.expect(doc.items == null);
    try t.expectEqualStrings("A & B", doc.doctitle.?);
    const set = doc.kidinfo.?;
    try t.expect(set.isframeset);
    try t.expectEqual(0x40000014, set.rows[0].kindspec);
    try t.expectEqual(0x60000002, set.cols[1].kindspec);
    const first = set.kidinfos.?;
    try t.expectEqualStrings("ab", first.src.?);
    try t.expectEqualStrings("_fr1", first.name.?);
    try t.expectEqual(FRnoscroll | FRnoresize, first.flags);
    const second = first.next.?;
    try t.expectEqual(FRhscroll | FRvscroll, second.flags);
    try t.expectEqual(0, second.framebd);
    try t.expectEqual(3, second.marginw);
    try t.expectEqual(4, second.marginh);
    const nested = second.next.?;
    try t.expect(nested.nextframeset == set);
    try t.expectEqualStrings("_fr2", nested.kidinfos.?.name.?);
    try t.expectEqual(0x40000064, nested.rows[0].kindspec);
    const dummy = nested.kidinfos.?.next.?;
    try t.expect(dummy.name == null and dummy.src == null);
    try t.expectEqual(6, dummy.marginw);
    try t.expectEqual(6, dummy.marginh);
    try t.expect(nested.next.?.next == null);
}

test "libhtml document metadata, background images and target names" {
    const t = std.testing;
    var doc = try parsehtml(t.allocator, "<base href=alt target=Panel><meta http-equiv=Refresh content='5; URL=next &amp; more'>" ++
        "<meta http-equiv=content-script-type content=text/javascript><script>unused</script>" ++
        "<body bgcolor=green background=' b g '><img src=x><a href=l target=panel>abc</a>", "source", .utf8);
    defer doc.deinit();
    try t.expectEqualStrings("5; URL=next & more", doc.refresh.?);
    try t.expectEqual(.unknown, doc.scripttype);
    try t.expect(!doc.hasscripts);
    try t.expectEqual(-1, doc.frameid);
    try t.expectEqual(0x8000, doc.background.color);
    try t.expect(doc.background.image == null);
    try t.expect(doc.images.?.nextimage == doc.backgrounditem);
    try t.expectEqualStrings("bg", doc.backgrounditem.?.imsrc);
    try t.expectEqualStrings("Panel", doc.targetname(doc.target));
    try t.expectEqualStrings("panel", doc.targetname(doc.anchors.?.target));
    try t.expectEqual(5, try doc.targetid("panel"));
    try t.expectEqual(6, try doc.targetid("next"));
    try t.expectEqualStrings("?", doc.targetname(7));
}

test "libhtml shared target map owns names across document lifetimes" {
    const t = std.testing;
    var targets = TargetMap.init(t.allocator);
    defer targets.deinit();
    {
        var doc = try parsehtmlWithTargets(t.allocator, "<base target=Panel><a href=x target=right>right</a>", "", .utf8, &targets);
        defer doc.deinit();
        try t.expectEqual(4, doc.target);
        try t.expectEqual(5, doc.anchors.?.target);
    }
    var next = try parsehtmlWithTargets(t.allocator, "<base target=right><form target=Panel></form><a href=x target=panel>x</a>", "", .utf8, &targets);
    defer next.deinit();
    try t.expectEqual(5, next.target);
    try t.expectEqual(4, next.forms.?.target);
    try t.expectEqual(6, next.anchors.?.target);
    try t.expectEqualStrings("Panel", next.targetname(4));
    try t.expectEqualStrings("right", targets.targetname(5));
    try t.expectEqual(1, try targets.targetid(""));
    try t.expectEqual(7, try targets.targetid("new"));
    try t.expectEqualStrings("new", next.targetname(7));
    var independent = try parsehtml(t.allocator, "<base target=new>", "", .utf8);
    defer independent.deinit();
    try t.expectEqual(4, independent.target);
}

test "libhtml body color conversion requires the full hexadecimal suffix" {
    const t = std.testing;
    var doc = try parsehtml(t.allocator, "<body bgcolor=# text=' 0xff' link='#-1' vlink='1_2' alink=100000002>x", "", .utf8);
    defer doc.deinit();
    try t.expectEqual(0, doc.background.color);
    try t.expectEqual(0xff, doc.text);
    try t.expectEqual(0xff, doc.items.?.data.text.fg);
    try t.expectEqual(0xffffffff, doc.link);
    try t.expectEqual(0xcc, doc.vlink);
    try t.expectEqual(2, doc.alink);
    var empty = try parsehtml(t.allocator, "<body bgcolor='' text=#0xFf link=' +ff' vlink='# 1' alink='1 '>", "", .utf8);
    defer empty.deinit();
    try t.expectEqual(0xffffff, empty.background.color);
    try t.expectEqual(0xff, empty.text);
    try t.expectEqual(0xff, empty.link);
    try t.expectEqual(1, empty.vlink);
    try t.expectEqual(0xcc, empty.alink);
    var limits = try parsehtml(t.allocator, "<body bgcolor=#8000000000000000 text='#-8000000000000000' link='#-ffffffffffffffff' vlink=' #ff' alink='#0x'>", "", .utf8);
    defer limits.deinit();
    try t.expectEqual(0xffffffff, limits.background.color);
    try t.expectEqual(0, limits.text);
    try t.expectEqual(0, limits.link);
    try t.expectEqual(0xcc, limits.vlink);
    try t.expectEqual(0xcc, limits.alink);
}

test "libhtml repeated body preserves the active font stack when its foreground matches" {
    const t = std.testing;
    var doc = try parsehtml(t.allocator, "<body text=red><font color=green size=4>x<font color=blue>y<body text=blue>z</font>a</font>b", "", .utf8);
    defer doc.deinit();
    var item = doc.items;
    for ([_]u32{ 0x8000, 0xcc, 0xcc, 0x8000, 0xcc }, "xyzab", 0..) |fg, letter, i| {
        const text = item.?.data.text;
        try t.expectEqualStrings(&.{letter}, text.s);
        try t.expectEqual(fg, text.fg);
        try t.expectEqual(@as(u8, if (i == 4) 2 else 3), text.fnt);
        item = item.?.next;
    }
    try t.expect(item == null);
}

test "libhtml signed base sizes and decimal font size prefixes" {
    const t = std.testing;
    var doc = try parsehtml(t.allocator, "<basefont size=-1><font size=+3>x</font><font size=' 5px'>a</font>" ++
        "<font size='4_2'>b</font><basefont size=4><font size='+ 1'>c</font><font size='-2pt'>d</font>", "", .utf8);
    defer doc.deinit();
    var item = doc.items;
    for ([_]u8{ 1, 4, 3, 4, 1 }) |fnt| {
        try t.expectEqual(fnt, item.?.data.text.fnt);
        item = item.?.next;
    }
    try t.expect(item == null);
}

test "libhtml font style and size stacks stop independently at Nestmax" {
    const t = std.testing;
    const italic: [39][3]u8 = @splat("<i>".*);
    const big: [39][5]u8 = @splat("<big>".*);
    const input = std.mem.asBytes(&italic) ++ "<b><tt>x</tt>y</b>z" ++ std.mem.asBytes(&big) ++ "<small><big>a</big>b</small>c";
    var doc = try parsehtml(t.allocator, input, "", .utf8);
    defer doc.deinit();
    var item = doc.items;
    for ([_]u8{ 12, 7, 7, 6, 8, 8 }) |fnt| {
        try t.expectEqual(fnt, item.?.data.text.fnt);
        item = item.?.next;
    }
    try t.expect(item == null);
}

test "libhtml decimal attributes narrow to int before range checks and font adjustments" {
    const t = std.testing;
    var doc = try parsehtml(t.allocator, "<img src=x width=2147483648 height=4294967299 hspace=-4294967297 vspace=-4294967295>" ++
        "<img src=y width=99999999999999999999 height=' '>" ++
        "<font size=2147483648>a</font><font size=2147483649>b</font><font size=4294967299>c</font><basefont size=4294967299><big>d</big>" ++
        "<ol start=2147483647><li><li><li value=4294967298><li></ol>", "", .utf8);
    defer doc.deinit();
    const img = doc.items.?.data.image;
    try t.expectEqual(0, img.imwidth);
    try t.expectEqual(3, img.imheight);
    try t.expectEqual(0, img.hspace);
    try t.expectEqual(1, img.vspace);
    const second = doc.items.?.next.?;
    try t.expectEqual(0, second.data.image.imwidth);
    try t.expectEqual(0, second.data.image.imheight);
    var item = second.next;
    for ([_]u8{ 4, 0, 2, 3 }) |fnt| {
        try t.expectEqual(fnt, item.?.data.text.fnt);
        item = item.?.next;
    }
    for ([_]Str{ "2147483647.", "-2147483648.", "2.", "3." }) |marker| {
        try t.expectEqualStrings(marker, item.?.data.text.s);
        item = item.?.next;
    }
}

test "libhtml current decoration, color and offset survive an overflowing push until the next pop" {
    const t = std.testing;
    const nest = "<font color=green><u><sup><center>";
    const layers: [39][nest.len]u8 = @splat(nest.*);
    const input = std.mem.asBytes(&layers) ++ "<font color=red><strike><sub><div align=right>" ++
        "<font color=blue><u><sup><div align=left>x</div></sup></u></font>y</div></sub></strike></font>z";
    var doc = try parsehtml(t.allocator, input, "", .utf8);
    defer doc.deinit();
    var item = doc.items;
    for ([_]u32{ 0xcc, 0x8000, 0x8000 }, [_]u8{ 148, 150, 156 }, [_]u32{ 0x85000000, 0x84800000, 0x84800000 }) |fg, offset, state| {
        const text = item.?.data.text;
        try t.expectEqual(fg, text.fg);
        try t.expectEqual(1, text.ul);
        try t.expectEqual(offset, text.voff);
        try t.expectEqual(state, item.?.state);
        item = item.?.next;
    }
    try t.expect(item == null);
}

test "libhtml record boundaries discard one decoded newline at inline tags" {
    const t = std.testing;
    for ([_]struct { Str, []const Str }{
        .{ "a<b>\nx\n</b>z", &.{ "a", "x", "z" } },
        .{ "a<b>\n</b>z", &.{ "a", "z" } },
        .{ "a<b>\n\nx\n\n</b>z", &.{ "a", " x ", "z" } },
        .{ "a<b><!--ignored-->\nx\n<!--ignored--></b>z", &.{ "a", "x", "z" } },
        .{ "a<b>&#10;hello&#10;</b>\ny", &.{ "a", "hello", " y" } },
        .{ "a<b>\nx\n<em>y</em></b>z", &.{ "a", "x ", "y", "z" } },
        .{ "a<zz>\nx\n</zz>\ny", &.{ "a", "x ", "y" } },
    }) |case| {
        var doc = try parsehtml(t.allocator, case[0], "", .utf8);
        defer doc.deinit();
        var it = doc.items;
        for (case[1]) |expected| {
            try t.expectEqualStrings(expected, it.?.data.text.s);
            it = it.?.next;
        }
        try t.expect(it == null);
    }
    var doc = try parsehtml(t.allocator, "a<img src=x>\ny\n</img>z", "", .utf8);
    defer doc.deinit();
    try t.expectEqualStrings(" y", doc.items.?.next.?.next.?.data.text.s);
}

test "libhtml only strike and u change line decoration" {
    const t = std.testing;
    var doc = try parsehtml(t.allocator, "a<s>b</s>c<strike>d</strike><u>e<s>f</s>g</u>", "", .utf8);
    defer doc.deinit();
    var it = doc.items;
    for ([_]u8{ 0, 0, 0, 2, 1, 1, 1 }) |style| {
        try t.expectEqual(style, it.?.data.text.ul);
        it = it.?.next;
    }
    try t.expect(it == null);
}

test "libhtml block breaks trim or unlink one trailing blank text item" {
    const t = std.testing;
    const paragraph = IFwrap | IFbrk | IFbrksp;
    const title = paragraph | IFcleft | IFcright;
    for ([_]struct { Str, []const Str, u32 }{
        .{ "x <b> </b>z", &.{ "x ", " ", "z" }, IFwrap },
        .{ "x <b> </b><p>y", &.{ "x ", "y" }, paragraph },
        .{ "x <b> </b><h1>y", &.{ "x", "y" }, title },
        .{ "x<b> </b><br>y", &.{ "x", "y" }, IFwrap | IFbrk },
        .{ "x<b> </b><b> </b><p>y", &.{ "x", " ", "y" }, paragraph },
        .{ "x <b> </b><b> </b><h1>y", &.{ "x ", "", "y" }, title },
        .{ "<pre>   </pre><p>foo", &.{"foo"}, paragraph },
    }) |case| {
        var doc = try parsehtml(t.allocator, case[0], "", .utf8);
        defer doc.deinit();
        var it = doc.items;
        for (case[1]) |expected| {
            try t.expectEqualStrings(expected, it.?.data.text.s);
            if (it.?.next == null) try t.expectEqual(case[2], it.?.state);
            it = it.?.next;
        }
        try t.expect(it == null);
    }
}

test "libhtml paragraphs and headings skip whitespace until the first inline content" {
    const t = std.testing;
    for ([_][2]Str{
        .{ "x<p>  y  <b>z", "y" },
        .{ "x<h2>  y  <b>z", "y" },
        .{ "x<p><b> </b>  y  <i>z", "y" },
        .{ "x<p>y   <b>z", "y " },
        .{ "x<p><img src=a> y <b>z", " y " },
        .{ "x<p><img align=left src=a> y <b>z", "y" },
    }) |case| {
        var doc = try parsehtml(t.allocator, case[0], "", .utf8);
        defer doc.deinit();
        var item = doc.items.?.next.?;
        if (item.data != .text) item = item.next.?;
        try t.expectEqualStrings(case[1], item.data.text.s);
        try t.expectEqualStrings("z", item.next.?.data.text.s);
    }
}

test "libhtml nested anchors reset the active ID while retaining stacked decoration" {
    const t = std.testing;
    var doc = try parsehtml(t.allocator, "<body text=red><a href=x>a<a href=y>b</a>c</a>d", "", .utf8);
    defer doc.deinit();
    var item = doc.items;
    for ([_]usize{ 1, 2, 0, 0 }) |id| {
        try t.expectEqual(id, item.?.anchorid);
        try t.expectEqual(0xcc, item.?.data.text.fg);
        try t.expectEqual(1, item.?.data.text.ul);
        item = item.?.next;
    }
    try t.expect(item == null);
}

test "libhtml skipped server-side maps leave following text and images unchanged" {
    const t = std.testing;
    var doc = try parsehtml(t.allocator, "<noframes><img src=x ismap></noframes>visible<img src=z ismap>after", "a", .utf8);
    defer doc.deinit();
    const first = doc.items.?;
    try t.expectEqualStrings("visible", first.data.text.s);
    try t.expectEqual(IFwrap, first.state);
    const img = first.next.?;
    try t.expectEqual(IFwrap | IFsmap, img.state);
    try t.expectEqual(IFwrap, img.next.?.state);
    try t.expect(doc.images == img.data.image and doc.images.?.nextimage == null);
}

test "libhtml only defaults floating image spacing when hspace is absent" {
    const t = std.testing;
    var doc = try parsehtml(t.allocator, "<img align=left src=default><img align=left src=bare hspace>" ++
        "<img align=right src=empty hspace=''><img align=left src=value hspace=3>", "a", .utf8);
    defer doc.deinit();
    var item = doc.items;
    for ([_]u8{ 2, 0, 0, 3 }) |expected| {
        try t.expectEqual(expected, item.?.data.float.hspace);
        item = item.?.next;
    }
    try t.expect(item == null);
}

test "libhtml packed font, decoration and baseline fields follow html.h" {
    const t = std.testing;
    var doc = try parsehtml(t.allocator, "base<u><b><sup>B</sup></b></u><strike><i><sub>I</sub></i></strike>" ++
        "<tt><big>T</big></tt><h1>H</h1><h6>h</h6>", "", .utf8);
    defer doc.deinit();
    try t.expectEqual(20, NumFnt);
    const expected = [_][3]u8{
        .{ DefFnt, Voffbias, ULnone },
        .{ FntB * NumSize + Small, Voffbias - 6, ULunder },
        .{ FntI * NumSize + Small, Voffbias + 4, ULmid },
        .{ FntT * NumSize + Large, Voffbias, ULnone },
        .{ FntB * NumSize + Verylarge, Voffbias, ULnone },
        .{ FntR * NumSize + Tiny, Voffbias, ULnone },
    };
    var item = doc.items;
    for (expected) |fields| {
        const text = item.?.data.text;
        try t.expectEqual(fields, [3]u8{ text.fnt, text.voff, text.ul });
        item = item.?.next;
    }
    try t.expect(item == null);
}

test "libhtml rule shading uses the low byte of the parsed flag" {
    const t = std.testing;
    var doc = try parsehtml(t.allocator, "<hr noshade=256><hr noshade=-256><hr noshade=257><hr noshade=-1><hr noshade>", "", .utf8);
    defer doc.deinit();
    var item = doc.items;
    for ([_]bool{ false, false, true, true, true }) |expected| {
        try t.expectEqual(expected, item.?.data.rule.noshade);
        item = item.?.next;
    }
}

test "libhtml skipped destinations refer to the previous item without adding spacers" {
    const t = std.testing;
    var doc = try parsehtml(t.allocator, "before<noframes><a name=a href=x>skip</a><a name=b></a></noframes><a name=c>after</a>", "", .utf8);
    defer doc.deinit();
    const first = doc.items.?;
    const c = doc.dests.?;
    const b = c.next.?;
    const a = b.next.?;
    try t.expectEqualStrings("before", first.data.text.s);
    try t.expectEqualStrings("after", first.next.?.next.?.data.text.s);
    try t.expectEqual(4, c.index);
    try t.expect(c.item == first.next.? and c.item.data.spacer == .none);
    try t.expect(a.item == first and b.item == first);
    try t.expectEqualStrings("a", doc.anchors.?.name.?);

    var early = try parsehtml(t.allocator, "<noframes><a name=x></a></noframes>visible", "", .utf8);
    defer early.deinit();
    try t.expectEqualStrings("visible", early.items.?.data.text.s);
    try t.expect(early.dests.?.item != early.items.?);
    try t.expectEqual(.none, early.dests.?.item.data.spacer);
}

test "libhtml destination names decoded from NUL depend on link ownership" {
    const t = std.testing;
    var doc = try parsehtml(t.allocator, "<a name='&#0;'>alone</a><a name='&#0;' href=u>both</a><a name=f href=v>end</a>", "", .utf8);
    defer doc.deinit();
    const dest = doc.dests.?;
    try t.expectEqual(4, dest.index);
    try t.expectEqual(1, dest.next.?.index);
    try t.expectEqualStrings("", dest.next.?.name);
    try t.expectEqualStrings("", doc.anchors.?.next.?.name.?);
    const both = doc.items.?.next.?.next.?;
    try t.expectEqualStrings("both", both.data.text.s);
    try t.expectEqual(2, both.anchorid);
    try t.expect(both.next.? == dest.item);
}

test "libhtml frame and map dimension counts and target IDs match html.h" {
    const t = std.testing;
    var doc = try parsehtml(t.allocator, "<base target=_blank><map name=m><area coords='1, ,2,3' shape=circ>" ++
        "<area target=_top><area coords='4,,5' shape=poly target=_parent></map>" ++
        "<frameset rows='1%,*,2*' cols='50,50'><frame><frameset></frameset></frameset>", "", .utf8);
    defer doc.deinit();
    try t.expectEqual(36, NMEDIATYPES);
    try t.expectEqual(17, Numscriptev);
    try t.expectEqual(FTself, try doc.targetid(""));
    var area = doc.maps.?.areas;
    for ([_]usize{ 3, 0, 2 }, [_]Area.Shape{ .circle, .rect, .poly }, [_]usize{ FTblank, FTtop, FTparent }) |n, shape, target_id| {
        try t.expectEqual(shape, area.?.shape);
        try t.expectEqual(target_id, area.?.target);
        try t.expectEqual(n, area.?.ncoords);
        try t.expectEqual(n, area.?.coords.len);
        area = area.?.next;
    }
    const set = doc.kidinfo.?;
    try t.expectEqual(3, set.nrows);
    try t.expectEqual(2, set.ncols);
    try t.expectEqual(@as(u32, @backingInt(Dimen.Kind.percent)), set.rows[0].kindspec & Dkindmask);
    try t.expectEqual(2, set.rows[2].kindspec & Dspecmask);
    var child = set.kidinfos;
    for ([_]usize{ 0, 1, 0, 0, 0, 0 }) |n| {
        try t.expectEqual(n, child.?.nrows);
        try t.expectEqual(n, child.?.ncols);
        child = child.?.next;
    }
    try t.expect(child == null);
}
