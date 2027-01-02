// Shared line formatter for troff's UTF device, nroff and ASCII output.
const std = @import("std");
const Register = @import("troff/register.zig");
const utf = @import("utf.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Str = []const u8;
const printable_escape = 0o26; // PRESC in tdef.h
pub const Mode = enum { device, terminal, ascii };
const face_names = [_]Str{ "R", "I", "B", "BI", "CW", "H", "HI", "HB", "S1", "S" };
fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}
fn starts(a: Str, b: Str) bool {
    return std.mem.startsWith(u8, a, b);
}
fn trim(s: Str) Str {
    return std.mem.trimStart(u8, s, " \t");
}
fn takeWord(s: *Str) Str {
    s.* = trim(s.*);
    const end = std.mem.findAny(u8, s.*, " \t") orelse s.len;
    const word = s.*[0..end];
    s.* = trim(s.*[end..]);
    return word;
}
// Split the condition before expanding it so skipped branches have no side
// effects. A measured label can contain spaces, including in man macros.
fn conditionWord(s: *Str, escape: Str) Str {
    const input = trim(s.*);
    var i: usize = 0;
    while (i < input.len) {
        if (input[i] == ' ' or input[i] == '\t') break;
        if (escape.len != 0 and i + escape.len < input.len and starts(input[i..], escape)) {
            i += escape.len - 1;
            if (input[i + 1] == 'w' and i + 2 < input.len) {
                const body = input[i + 3 ..];
                const end = std.mem.findScalar(u8, body, input[i + 2]) orelse {
                    i = input.len;
                    break;
                };
                i += 4 + end;
            } else i += 2;
        } else i += 1;
    }
    s.* = trim(input[i..]);
    return input[0..i];
}
fn name(s: *Str) Str {
    if (s.len == 0) return "";
    var len: usize = 1;
    if (s.*[0] == '(') {
        s.* = s.*[1..];
        len = @min(s.len, 2);
    }
    const result = s.*[0..len];
    s.* = s.*[len..];
    return result;
}
fn repeat(w: *Io.Writer, c: u8, n: i64) !void {
    for (0..@as(usize, @intCast(std.math.clamp(n, 0, 100000)))) |_| try w.writeByte(c);
}
const Style = struct { face: usize = 1, size: i64 = 10 };
const Glyph = struct { style: Style, code: Str, width: i64, gap: i64 = 0, special: bool = false, word: bool = false, space_count: u8 = 1, markers: u8 = 0, optional: bool = false, control: bool = false, end_word: bool = false };
const Font = struct {
    name: Str = "",
    widths: std.StringHashMapUnmanaged(i64) = .empty,
    space: i64 = 25,
    fn load(f: *Font, a: Allocator, input: Str) !void {
        var lines = std.mem.tokenizeScalar(u8, input, '\n');
        var charset = false;
        var width: i64 = 0;
        while (lines.next()) |line| {
            var fields = std.mem.tokenizeAny(u8, line, " \t");
            const key = fields.next() orelse continue;
            if (eq(key, "charset")) {
                charset = true;
                continue;
            }
            const wid = fields.next() orelse continue;
            if (!charset) {
                if (eq(key, "name")) f.name = wid;
                if (eq(key, "spacewidth")) f.space = std.fmt.parseInt(i64, wid, 10) catch 25;
                continue;
            }
            if (eq(key, "---")) continue;
            if (!eq(wid, "\"")) width = std.fmt.parseInt(i64, wid, 10) catch continue;
            try f.widths.put(a, key, width);
        }
    }
};
const Raster = @import("raster.zig").Raster;
const Running = @import("msmacros.zig").Running;
const PageList = @import("troff/pagelist.zig");
const Device = struct {
    running: ?Running = null,
    raster: ?*Raster = null,
    a: Allocator,
    out: *Io.Writer,
    mode: Mode,
    fonts: [face_names.len]Font = @splat(.{}),
    labels: [face_names.len]Str = face_names,
    mounts: [face_names.len]Str = face_names,
    terminal_map: std.StringHashMapUnmanaged(Str) = .empty,
    page: i64 = 1,
    next_page: ?i64 = null,
    // A repeated page number must still count as an ejection for traps.
    ejections: usize = 0,
    selection: ?*PageList = null,
    // ptlead emits this motion on the next printed page or at trailer.
    last_bottom: i64 = 0,
    page_len: i64 = 7920,
    printed_y: ?i64 = null,
    offset: i64 = 720,
    y: i64 = 0,
    y_extra: i64 = 0,
    pre_page: bool = false,
    active: bool = false,
    current: Style = .{},
    initial_style: ?Style = null,
    ascii_space: bool = false,
    fn visible(d: *const Device) bool {
        return d.selection == null or d.selection.?.printing;
    }
    fn begin(d: *Device) !void {
        if (d.mode == .terminal) {
            d.page_len = 66;
            d.offset = 0;
            var lines = std.mem.tokenizeScalar(u8, @embedFile("troff/term/tab.utf"), '\n');
            var active = false;
            while (lines.next()) |line| {
                if (eq(line, "charset")) {
                    active = true;
                    continue;
                }
                if (!active) continue;
                var rest = line;
                const key = takeWord(&rest);
                _ = takeWord(&rest);
                if (rest.len != 0) try d.terminal_map.put(d.a, key, rest);
            }
        } else if (d.mode == .device) try d.out.writeAll("x T utf\nx res 720 1 1\nx init\n");
    }
    fn metrics(d: *Device, style: Style) !*Font {
        const f = &d.fonts[style.face - 1];
        if (f.widths.count() == 0) {
            inline for (face_names, 1..) |face, i| if (i == style.face) {
                try f.load(d.a, @embedFile("troff/font/devutf/" ++ face));
            };
        }
        return f;
    }
    fn width(d: *Device, style: Style, code: Str, special: bool) !i64 {
        if (d.mode == .terminal) {
            if (special) {
                const str = d.terminal_map.get(code) orelse return 1;
                return @intCast(std.unicode.utf8CountCodepoints(str) catch 1);
            }
            return 1;
        }
        const f = try d.metrics(style);
        const base = if (eq(code, " ")) f.space else f.widths.get(code) orelse (try d.metrics(.{})).widths.get(code) orelse 50;
        return @divTrunc(base * style.size + 5, 10);
    }
    fn atBottom(d: *const Device) bool {
        const scale: i64 = if (d.mode == .terminal) 40 else 1;
        return (d.page_len - d.y) * scale <= d.y_extra;
    }

    fn startPage(d: *Device, style: Style) !void {
        if (d.active) return;
        d.active = true;
        d.printed_y = null;
        if (d.selection) |list| list.start(d.page);
        if (!d.visible()) {
            d.initial_style = null;
            d.pre_page = false;
            if (d.running != null) d.y = 6;
            return;
        }
        if (d.running) |layout| {
            try d.out.writeAll("\n\n\n");
            if (d.page > 1) try Running.line(layout.header, d.a, d.page, d.out) else try d.out.writeByte('\n');
            try d.out.writeAll("\n\n");
            d.y = 6;
        }
        defer d.pre_page = false;
        if (d.mode != .device) return;
        if (d.selection != null) {
            try d.out.print("V{d}\n", .{d.last_bottom});
        } else if (d.ejections == 0 and !d.pre_page) try d.out.writeAll("V0\n");
        try d.out.print("p{d}\n", .{d.page});
        for (d.mounts, 1..) |face, i| try d.out.print("x font {d} {s}\n", .{ i, face });
        d.current = d.initial_style orelse style;
        d.initial_style = null;
        try d.out.print("s{d}\nf{d}\n", .{ d.current.size, d.current.face });
    }
    fn pageEnd(d: *Device, final: bool) !void {
        const printing = d.active and d.visible();
        const completed = !final and d.selection != null and d.selection.?.end(d.page);
        if (d.mode == .device) {
            const bottom = if (d.pre_page) @max(d.page_len + 1, d.y) else d.page_len;
            if (printing) d.last_bottom = bottom;
            if (final or completed) {
                try d.out.print("x trailer\nV{d}\nx stop\n", .{if (d.selection != null or printing) d.last_bottom else 0});
            } else if (d.selection == null) try d.out.print("V{d}\n", .{if (printing) bottom else @as(i64, 0)});
        } else if (printing and d.mode == .terminal) try repeat(d.out, '\n', @divFloor((d.page_len - d.y) * 40 - d.y_extra, 40)) else if (printing and d.mode == .ascii and (!d.atBottom() or d.ascii_space)) try d.out.writeByte('\n');
        if (printing) if (d.running) |layout| {
            try d.out.writeAll("\n\n");
            try Running.line(layout.footer, d.a, d.page, d.out);
            try d.out.writeAll("\n\n\n");
        };
        if (completed) return error.PageListComplete;
        if (printing) d.raster = null; // troff2png takes the first printed page only.
        d.active = false;
        d.ejections += 1;
        if (d.next_page) |n| {
            d.page = n;
            d.next_page = null;
        } else if (!d.pre_page) d.page += 1;
        d.y = 0;
        d.y_extra = 0;
        d.ascii_space = false;
    }
    fn space(d: *Device, n: i64, size: i64) !void {
        if (n <= 0) return;
        try d.startPage(.{ .size = size });
        if (!d.visible()) {
            d.y += n;
            return;
        }
        if (d.mode == .terminal) try repeat(d.out, '\n', @min(n, d.page_len - d.y));
        if (d.mode == .ascii and !d.ascii_space) {
            try d.out.writeByte('\n');
            d.ascii_space = true;
        }
        d.y += n;
    }
    fn plain(d: *Device, g: Glyph) !void {
        const w = d.out;
        if (d.mode == .ascii) {
            if (!g.special) try w.writeAll(g.code) else if (eq(g.code, "hy") or eq(g.code, "\\-")) try w.writeByte('-') else try w.print("\\({s}", .{g.code});
            return;
        }
        const text = if (g.special) d.terminal_map.get(g.code) orelse g.code else g.code;
        if (g.style.face == 2 or g.style.face == 4) try w.writeAll("_\x08");
        try w.writeAll(text);
        if (g.style.face == 3 or g.style.face == 4) for (0..3) |_| {
            try w.writeByte(8);
            try w.writeAll(text);
        };
    }
    fn outputLine(d: *Device, glyphs: []const Glyph, indent: i64, spacing: i64) !void {
        if (glyphs.len == 0) return;
        if (d.atBottom()) try d.pageEnd(false);
        try d.startPage(glyphs[0].style);
        if (!d.visible()) {
            d.y += spacing;
            return;
        }
        const w = d.out;
        const typeset = d.mode == .device;
        if (typeset) try w.print("H{d}\n", .{d.offset});
        d.y += spacing;
        if (d.mode == .terminal) try repeat(w, '\n', spacing - 1);
        d.ascii_space = false;
        var x = d.offset;
        var motion = indent;
        if (d.mode == .terminal) motion += d.offset;
        for (glyphs, 0..) |g, i| {
            motion += g.gap;
            if (!typeset) {
                if (g.control) continue;
                if (d.mode == .terminal) try repeat(w, ' ', motion) else if (motion != 0) try w.writeByte(' ');
                try d.plain(g);
                motion = 0;
                continue;
            }
            x += motion;
            // Tabs emit word markers without introducing a breakable gap.
            const spaces = if (g.word) g.space_count else 0;
            try w.splatByteAll('w', @max(g.markers, spaces));
            if (g.control) {
                try w.print("\nH{d}\ns{d}\nf{d}\nV{d}\nx X {s}\n", .{ x, g.style.size, g.style.face, d.y, g.code });
                d.current = g.style;
                motion = 0;
                continue;
            }
            if (d.raster) |r| {
                try r.glyph(g.code, face_names[g.style.face - 1], g.style.size, x, d.y);
            }
            if (g.style.face != d.current.face) try w.print("f{d}\n", .{g.style.face});
            if (g.style.size != d.current.size) try w.print("s{d}\n", .{g.style.size});
            d.current = g.style;
            // A reverse motion can leave two lines on the same baseline.
            if (i == 0 and d.printed_y != d.y) try w.print("V{d}\n", .{d.y});
            if (motion > 0 and motion < 100 and g.code.len == 1 and !g.special) {
                try w.print("{d:0>2}{s}", .{ @as(u8, @intCast(motion)), g.code });
            } else {
                if (motion != 0) try w.print("h{d}", .{motion});
                try w.print("{c}{s}\n", .{ if (g.special) @as(u8, 'C') else 'c', g.code });
            }
            if (g.end_word) try w.writeByte('w');
            motion = g.width;
        }
        if (typeset) d.printed_y = d.y;
        if (typeset) try w.print("n{d} 0\n", .{spacing}) else {
            try w.writeByte('\n');
        }
    }
};
const Adjust = enum { both, left, right, center };
const SavedLine = struct {
    extra: i64 = 0,
    glyphs: []const Glyph,
    indent: i64,
    spacing: i64,
};
const Diversion = struct {
    parent: ?*Diversion,
    parent_no_space: bool,
    mark: i64 = 0,
    trap: ?PageTrap = null,
    fired: bool = false,
    key: Str,
    lines: std.ArrayList(SavedLine) = .empty,
    height: i64 = 0,
    extra: i64 = 0,
    width: i64 = 0,

    fn distance(div: *const Diversion) ?i64 {
        const trap = div.trap orelse return null;
        return if (trap.location > div.height) trap.location - div.height else null;
    }

    fn due(div: *const Diversion, f: *const Formatter) bool {
        const trap = div.trap orelse return false;
        return !div.fired and trap.location != 0 and div.height >= trap.location and
            (f.macros.contains(trap.key) or f.saved.contains(trap.key));
    }
};

const PageTrap = struct {
    key: Str,
    location: i64,
    fn absolute(t: PageTrap, page_len: i64) i64 {
        return if (t.location < 0) page_len + t.location else t.location;
    }
};

const Formatter = struct {
    d: Device,
    io: Io,
    root: Str,
    style: Style = .{},
    prev: Style = .{},
    fill: bool = true,
    hy: u8 = 1,
    hyphen_char: ?u21 = null,
    translations: std.StringHashMapUnmanaged(Str) = .empty,
    no_break: bool = false,
    control_char: Str = ".",
    no_break_char: Str = "'",
    interrupted: ?*Word = null,
    inner_gap: i64 = 0,
    manual_pages: bool = false,
    manual_title: Str = "",
    manual_start: bool = true,
    manual_left: i64 = 50,
    patterns: @import("troff/hyphen.zig") = .{},
    adjust: Adjust = .both,
    spacing: i64 = 120,
    prior_spacing: i64 = 120,
    line_spacing: i64 = 1,
    prior_line_spacing: i64 = 1,
    trap_runs: usize = 0,
    numbering: struct {
        enabled: bool = false,
        step: i64 = 1,
        gap: i64 = 1,
        indent: i64 = 0,
        width: i64 = 3,
        suppress: i64 = 0,
        style: Style = .{},
    } = .{},
    margin: ?Glyph = null,
    margin_state: enum { fresh, used, once } = .fresh,
    margin_gap: i64 = 100,
    length: i64 = 4680,
    prior_length: i64 = 4680,
    line_length: i64 = 4680,
    title_length: i64 = 4680,
    justify_from_end: bool = false,
    indent: i64 = 0,
    prior_indent: i64 = 0,
    underline: i64 = 0,
    underline_face: usize = 2,
    no_space: bool = false,
    saved_space: i64 = 0,
    temp: ?i64 = null,
    center: i64 = 0,
    input_left: i64 = 0,
    input_macro: Str = "",
    end_macro: Str = "",
    traps: std.ArrayList(PageTrap) = .empty,
    before_first_page: bool = true,
    page_char: Str = "%",
    // eschar is global in ni.c, unlike the two control characters.
    escape_char: Str = "\\",
    trap_floor: i64 = -1,
    mark: i64 = 0,
    trap_depth: u8 = 0,
    pending: i64 = 0,
    input_x: i64 = 0,
    input_markers: u8 = 0,
    continued: bool = false,
    position: i64 = 0,
    line: std.ArrayList(Glyph) = .empty,
    word: std.ArrayList(Glyph) = .empty,
    regs: std.StringHashMapUnmanaged(Register) = .empty,
    strings: std.StringHashMapUnmanaged(Str) = .empty,
    macros: std.StringHashMapUnmanaged(Str) = .empty,
    diversion: ?*Diversion = null,
    table_block: bool = false,
    saved: std.StringHashMapUnmanaged([]const SavedLine) = .empty,
    params: []const Str = &.{},
    tabs: [32]i64 = @splat(0),
    last_condition: bool = false,
    stopped: bool = false,
    environments: ?*[3]Environment = null,
    environment: u8 = 0,
    env_stack: [10]u8 = undefined,
    env_depth: usize = 0,
    invalid_env: ?i64 = null,
    error_line: usize = 0,
    fuel: usize = 1000000,
    manual: bool = false,
    manuscript: bool = false,
    html: ?@import("htmlroff.zig").Renderer = null,
    fn terminal(f: *Formatter) bool {
        return f.d.mode == .terminal;
    }
    fn init(f: *Formatter) !void {
        if (f.html) |*html| {
            try html.initRequests();
            try f.macros.put(f.d.a, "font", @import("htmlroff.zig").default_font);
            try f.macros.put(f.d.a, "eof", ".sp 0.5i\n");
        }
        f.initEnvironment();
        try f.d.begin();
    }
    fn initEnvironment(f: *Formatter) void {
        if (f.terminal()) {
            f.hy = 0;
            f.spacing = 1;
            f.prior_spacing = 1;
            f.margin_gap = 2;
            f.length = 65;
            f.prior_length = 65;
            f.title_length = 65;
        }
        for (&f.tabs, 1..) |*tab, i| tab.* = @as(i64, @intCast(i)) * (if (f.terminal()) @as(i64, 8) else 360);
    }

    // tdef.h Env holds the line being filled as well as the settings
    // that affect its layout. Registers, definitions, page traps and
    // the output device are shared by all three environments.
    const Environment = struct {
        style: Style,
        prev: Style,
        fill: bool,
        hy: u8,
        hyphen_char: ?u21,
        no_break: bool,
        control_char: Str,
        no_break_char: Str,
        inner_gap: i64,
        adjust: Adjust,
        spacing: i64,
        prior_spacing: i64,
        line_spacing: i64,
        prior_line_spacing: i64,
        numbering: @FieldType(Formatter, "numbering"),
        margin: ?Glyph,
        margin_state: @FieldType(Formatter, "margin_state"),
        margin_gap: i64,
        length: i64,
        prior_length: i64,
        line_length: i64,
        title_length: i64,
        indent: i64,
        prior_indent: i64,
        underline: i64,
        temp: ?i64,
        center: i64,
        input_left: i64,
        input_macro: Str,
        pending: i64,
        input_x: i64,
        input_markers: u8,
        continued: bool,
        position: i64,
        line: std.ArrayList(Glyph),
        word: std.ArrayList(Glyph),
        tabs: [32]i64,
        tex: bool,

        fn save(e: *Environment, f: *const Formatter) void {
            inline for (comptime std.meta.fieldNames(Environment)) |field| {
                @field(e, field) = if (comptime eq(field, "tex")) f.patterns.tex else @field(f, field);
            }
        }

        fn restore(e: *const Environment, f: *Formatter) void {
            inline for (comptime std.meta.fieldNames(Environment)) |field| {
                if (comptime eq(field, "tex")) f.patterns.tex = e.tex else @field(f, field) = @field(e, field);
            }
        }
    };

    fn switchEnvironment(f: *Formatter, arg: Str) !void {
        const next: u8 = if (arg.len == 0 or std.mem.findScalar(u8, "+-.0123456789", arg[0]) == null) pop: {
            if (f.env_depth == 0) return;
            f.env_depth -= 1;
            break :pop f.env_stack[f.env_depth];
        } else push: {
            const id = f.value(arg, 'E');
            if (id < 0 or id >= 3 or f.env_depth == f.env_stack.len) {
                f.invalid_env = id;
                f.stopped = true;
                return;
            }
            f.env_stack[f.env_depth] = f.environment;
            f.env_depth += 1;
            break :push @intCast(id);
        };
        if (next == f.environment) return;
        if (f.environments == null) {
            var defaults = Formatter{ .d = f.d, .io = f.io, .root = f.root };
            defaults.initEnvironment();
            const slots = try f.d.a.create([3]Environment);
            for (slots) |*slot| slot.save(&defaults);
            f.environments = slots;
        }
        // ptpage chooses its initial font before the first glyph is
        // written, which can happen in a different environment.
        if (!f.d.active and f.d.initial_style == null) {
            f.d.initial_style = if (f.line.items.len != 0) f.line.items[0].style else f.style;
            if (f.underline > 0) f.d.initial_style.?.face = f.underline_face;
        }
        const slots = f.environments.?;
        slots[f.environment].save(f);
        f.environment = next;
        slots[next].restore(f);
    }

    fn unit(f: *Formatter, c: u8, vertical: bool) f64 {
        // tab.utf has 240 units per inch. Keep vertical expressions
        // in device units until quantizing the final result to lines.
        if (f.terminal() and vertical) return switch (c) {
            'i' => 240,
            'c' => 240.0 / 2.54,
            'P' => 40,
            'v' => @floatFromInt(f.spacing * 40),
            'p' => 240.0 / 72.0,
            'm', 'n' => 24,
            else => 1,
        };
        if (f.terminal()) return switch (c) {
            'i' => 10,
            'c' => 3.94,
            'P' => 1.67,
            else => 1,
        };
        return switch (c) {
            'i' => 720,
            'c' => if (f.html != null) 283 else 720.0 / 2.54,
            'x' => if (f.html != null) 10 else 1,
            'P' => 120,
            'p' => 10,
            'm' => @floatFromInt(f.style.size * 10),
            'n' => @floatFromInt(f.style.size * 5),
            'v' => @floatFromInt(f.spacing),
            else => 1,
        };
    }
    pub fn value(f: *Formatter, arg: Str, default: u8) i64 {
        var s = arg;
        return f.readValue(&s, default);
    }
    fn readValue(f: *Formatter, rest: *Str, default: u8) i64 {
        var s = rest.*;
        defer rest.* = s;
        var total: i64 = 0;
        var op: u8 = '+';
        while (s.len != 0) {
            const operators: Str = if (f.html != null) "+-*/%<>=&:" else "+-*/%";
            var equal = false;
            if (std.mem.findScalar(u8, operators, s[0]) != null) {
                op = s[0];
                s = s[1..];
                if ((op == '<' or op == '>' or op == '=') and starts(s, "=")) {
                    equal = true;
                    s = s[1..];
                }
            }
            const absolute = default == 'v' and f.html == null and starts(s, "|");
            if (absolute) s = s[1..];
            var n: usize = 0;
            while (n < s.len and (s[n] == '.' or std.ascii.isDigit(s[n]))) n += 1;
            if (n == 0) break;
            const amt = std.fmt.parseFloat(f64, s[0..n]) catch break;
            if (!std.math.isFinite(amt)) break;
            s = s[n..];
            var units = default;
            const suffixes: Str = if (f.html != null) "icPpmnvux" else "icPpmnvu";
            if (s.len != 0 and std.mem.findScalar(u8, suffixes, s[0]) != null) {
                units = s[0];
                s = s[1..];
            }
            // Vertical terminal measurements and htmlroff truncate
            // operands before applying the operator.
            const vertical = default == 'v' or default == 'p';
            const scale = if (default == 'E') 1 else f.unit(units, vertical);
            const scaled = std.math.clamp(amt * scale, -1e8, 1e8);
            var val: i64 = @intFromFloat(if (default == 'E' or f.html != null or (f.terminal() and vertical)) scaled else @round(scaled));
            if (absolute) val = std.math.clamp(val - f.positionUnits(), -100000000, 100000000);
            total = std.math.clamp(switch (op) {
                '-' => total - val,
                '*' => total * val,
                '/' => if (val == 0) 0 else @divTrunc(total, val),
                '%' => if (val == 0) 0 else @rem(total, val),
                '=' => @intFromBool(total == val),
                '<' => @intFromBool(total < val or (equal and total == val)),
                '>' => @intFromBool(total > val or (equal and total == val)),
                '&' => total & val,
                ':' => total | val,
                else => total + val,
            }, -100000000, 100000000);
        }
        // quant in n4.c rounds a half-step toward zero.
        if (f.terminal() and (default == 'v' or default == 'p')) return @divTrunc(total + @as(i64, 19) * std.math.sign(total), 40);
        return total;
    }
    fn verticalPosition(f: *Formatter) i64 {
        return if (f.diversion) |div| div.height else f.d.y;
    }
    fn positionUnits(f: *Formatter) i64 {
        const extra = if (f.diversion) |div| div.extra else f.d.y_extra;
        return f.verticalUnits(f.verticalPosition()) + extra;
    }
    fn horizontalUnits(f: *Formatter, distance: i64) i64 {
        // tab.utf uses 24 basic units per column. Width probes may
        // temporarily set the line length to a near-infinite value.
        return if (f.terminal()) distance *| 24 else distance;
    }
    fn verticalUnits(f: *Formatter, distance: i64) i64 {
        return if (f.terminal()) distance * 40 else distance;
    }
    fn indentation(f: *Formatter, arg: Str) i64 {
        // nroff quantizes the final position to terminal columns. A
        // half-column tie stays at the lower stop, even on a relative move.
        if (f.terminal() and std.mem.endsWith(u8, arg, "i")) {
            if (std.fmt.parseFloat(f64, arg[0 .. arg.len - 1])) |inches| {
                if (std.math.isFinite(inches)) {
                    const base: f64 = if (starts(arg, "+") or starts(arg, "-")) @floatFromInt(f.indent) else 0;
                    const units = @trunc(std.math.clamp(inches * 240, -1e8, 1e8));
                    return @intFromFloat(@ceil(base + units / 24 - 0.5));
                }
            } else |_| {}
        }
        return f.relative(arg, 'm', f.indent);
    }
    pub fn relative(f: *Formatter, arg: Str, units: u8, initial: i64) i64 {
        const n = f.value(arg, units);
        return if (starts(arg, "+") or starts(arg, "-")) initial +| n else n;
    }
    fn number(f: *Formatter, key: Str) !*Register {
        const result = try f.regs.getOrPut(f.d.a, key);
        if (!result.found_existing) result.value_ptr.* = .{};
        return result.value_ptr;
    }
    fn builtin(f: *Formatter, key: Str) ?i64 {
        if (f.html) |*html| {
            if (html.register(key)) |reg| return reg.*;
            if (html.fontRegister(f, key)) |val| return val;
        }
        if (eq(key, ".L")) return f.line_spacing;
        if (eq(key, ".d")) return f.positionUnits();
        if (eq(key, ".t") and f.html == null) {
            if (f.diversion) |div| return if (div.distance()) |n| f.verticalUnits(n) - div.extra else std.math.maxInt(i32);
            const limit = if (f.nextTrap()) |trap| trap.absolute(f.d.page_len) else f.d.page_len;
            return f.verticalUnits(limit - f.d.y) - f.d.y_extra;
        }
        const keys = [_]Str{ ".s", ".f", ".v", ".l", ".i", ".o", ".p", ".u", ".j", ".T", "%", "nl", ".$" };
        const vals = [_]i64{ f.style.size, @intCast(f.style.face), f.verticalUnits(f.spacing), f.horizontalUnits(f.length), f.horizontalUnits(f.indent), f.horizontalUnits(f.d.offset), f.verticalUnits(f.d.page_len), @intFromBool(f.fill), @intFromBool(f.adjust != .left), 1, f.currentPage(), f.verticalUnits(f.d.y) + f.d.y_extra, @intCast(f.params.len) };
        for (keys, vals) |k, v| if (eq(k, key)) return v;
        return null;
    }
    fn measure(f: *Formatter, input: Str) anyerror!i64 {
        // Process the same glyphs and font escapes without consuming the
        // current line or emitting the measured text.
        if (input.len == 0) return 0;
        var probe = f.*;
        probe.word = .empty;
        probe.interrupted = null;
        probe.line = .empty;
        probe.regs = .empty;
        probe.position = 0;
        probe.pending = 0;
        probe.inner_gap = 0;
        probe.continued = false;
        probe.fill = true;
        probe.center = 0;
        probe.length = std.math.maxInt(i64) / 2;
        probe.no_break = true;
        try probe.text(try std.mem.concat(f.d.a, u8, &.{ input, probe.escape_char, "c" }));
        return probe.input_x;
    }
    fn expand(f: *Formatter, input: Str, depth: u8, copy: bool) !Str {
        return f.expandLine(input, depth, copy, false);
    }
    fn escapeCode(f: *const Formatter, input: Str, code: u8) bool {
        const esc = f.escape_char;
        return esc.len != 0 and input.len > esc.len and input[esc.len] == code and starts(input, esc);
    }
    // A single trailing escape conceals a newline. Pairs print the
    // character instead, and a comment consumes the rest of its line.
    fn concealed(f: *Formatter, line: Str) bool {
        const esc = f.escape_char;
        if (esc.len == 0 or !std.mem.endsWith(u8, line, esc)) return false;
        var rest = line;
        while (std.mem.find(u8, rest, esc)) |i| {
            rest = rest[i + esc.len ..];
            if (rest.len == 0) return true;
            if (rest[0] == '"') return false;
            rest = rest[utf.decode(rest).?.width..];
        }
        return false;
    }
    fn controlWidth(f: *Formatter, input: Str) usize {
        if (f.html) |*html| return html.controlWidth(input);
        if (starts(input, f.no_break_char)) return f.no_break_char.len;
        if (starts(input, f.control_char)) return f.control_char.len;
        return 0;
    }
    pub fn expandLine(f: *Formatter, input: Str, depth: u8, copy: bool, html_text: bool) !Str {
        if (depth > 32) return error.StringRecursion;
        const control = f.controlWidth(input);
        const markup = f.html != null and depth == 0 and control != 0 and blk: {
            var rest = input[control..];
            const request_name = f.html.?.resolve(takeWord(&rest));
            break :blk eq(request_name, "html") or eq(request_name, "ihtml");
        };
        const escape: Str = if (f.html) |*html| html.escape else f.escape_char;
        if (escape.len == 0 or std.mem.find(u8, input, escape) == null) return input;
        var s = input;
        var result = Io.Writer.Allocating.init(f.d.a);
        const w = &result.writer;
        while (s.len > 0) {
            if (result.written().len > 1024 * 1024) return error.ExpansionTooLarge;
            if (s.len <= escape.len or !starts(s, escape)) {
                try w.writeByte(s[0]);
                s = s[1..];
                continue;
            }
            if (f.html == null and starts(s[escape.len..], escape)) {
                // In copy mode a doubled escape is read again when the
                // saved macro or string runs. Otherwise text prints it.
                try w.writeAll(escape);
                if (!copy) try w.writeAll(escape);
                s = s[2 * escape.len ..];
                continue;
            }
            const c = s[escape.len];
            s = s[escape.len + 1 ..];
            if (copy and f.html == null and c == 'e') {
                // PRESC is resolved at output, even when a macro was
                // defined under a different escape character.
                try w.writeByte(printable_escape);
                continue;
            }
            if (markup and c != 'n' and c != '*' and c != '$') {
                try w.writeByte(c);
                continue;
            }
            if (html_text and (c == '!' or c == 'X')) {
                // Transparent input uses copy mode. Device controls skip
                // all input up to their delimiter without expanding it.
                try w.writeAll(escape);
                try w.writeByte(c);
                const n = if (c == '!') s.len else @import("htmlroff.zig").Renderer.deviceLength(s) orelse s.len;
                try w.writeAll(s[0..n]);
                s = s[n..];
                continue;
            }
            if (f.html != null and copy and (c == 'a' or c == 't')) {
                try w.writeByte(if (c == 'a') 7 else '\t');
                continue;
            }
            // getqarg and bracketed names consume raw runes, before
            // register or string expansion. The renderer handles newlines.
            if (html_text and (c == 'w' or c == 'N' or c == 'h' or c == 'v' or c == 'f')) {
                try w.writeAll(escape);
                try w.writeByte(c);
                const bracket = c == 'f';
                if (s.len != 0 and s[0] == (if (bracket) @as(u8, '[') else 39)) {
                    const n = if (std.mem.findScalar(u8, s[1..], if (bracket) ']' else 39)) |end| end + 2 else s.len;
                    try w.writeAll(s[0..n]);
                    s = s[n..];
                }
                continue;
            }
            switch (c) {
                '"' => break,
                'w' => {
                    if (copy or s.len == 0) {
                        try w.writeAll(escape);
                        try w.writeByte('w');
                        continue;
                    }
                    const stop = std.mem.findScalar(u8, s[1..], s[0]) orelse break;
                    const content = try f.expandLine(s[1..][0..stop], depth + 1, false, false);
                    try w.print("{d}", .{try f.measure(content)});
                    s = s[stop + 2 ..];
                },
                'n' => {
                    var increment: i64 = 0;
                    if (s.len > 0 and (s[0] == '-' or s[0] == '+')) {
                        increment = if (s[0] == '+') 1 else -1;
                        s = s[1..];
                    }
                    const before = s;
                    const key = if (f.html != null) @import("htmlroff.zig").Renderer.takeName(&s) else name(&s);
                    if (key.len == 0) continue;
                    if (html_text and f.html.?.fontRegister(f, key) != null) {
                        try w.writeAll(escape);
                        try w.writeByte('n');
                        try w.writeAll(before[0 .. before.len - s.len]);
                        continue;
                    }
                    if (f.builtin(key)) |val| {
                        const reg = f.regs.get(key) orelse Register{};
                        try reg.write(w, val);
                    } else {
                        const reg = try f.number(key);
                        reg.value +|= increment *| reg.increment;
                        try reg.write(w, reg.value);
                    }
                },
                'g' => {
                    const key = name(&s);
                    if (f.regs.get(key)) |reg| {
                        try reg.writeFormat(w);
                    } else if (eq(key, "%") or eq(key, "nl")) try w.writeByte('0');
                },
                '*' => {
                    const before = s;
                    const key = if (f.html != null) @import("htmlroff.zig").Renderer.takeName(&s) else name(&s);
                    if (html_text and f.html.?.formatted.contains(key)) {
                        try w.writeAll(escape);
                        try w.writeByte('*');
                        try w.writeAll(before[0 .. before.len - s.len]);
                        continue;
                    }
                    const definitions = if (f.html != null) &f.macros else &f.strings;
                    if (definitions.get(key)) |v| {
                        // Preserve request boundaries inside a macro inserted
                        // with the string escape. process reads the new lines.
                        if (f.html != null and std.mem.findScalar(u8, v, '\n') != null) {
                            try w.writeAll(v);
                            try w.writeAll(s);
                            break;
                        }
                        try w.writeAll(try f.expandLine(v, depth + 1, copy, html_text));
                    }
                },
                '$' => {
                    if (s.len == 0) break;
                    const i = s[0] -| '0';
                    s = s[1..];
                    if (i != 0 and i <= f.params.len) try w.writeAll(f.params[i - 1]);
                },
                '\\' => {
                    try w.writeAll(escape);
                    if (!copy or f.html == null) try w.writeByte(c);
                },
                else => {
                    try w.writeAll(escape);
                    try w.writeByte(c);
                },
            }
        }
        return result.written();
    }
    fn mount(f: *Formatter, pos: usize, label: Str, file_name: Str) !void {
        if (f.terminal() or pos == 0 or pos > face_names.len or label.len == 0) return;
        const short = if (file_name.len == 0) label else file_name;
        const explicit = std.fs.path.dirname(short) != null;
        const path = if (explicit) short else try std.fs.path.join(f.d.a, &.{ f.root, "troff", "font", "devutf", short });
        const source = Io.Dir.cwd().readFileAlloc(f.io, path, f.d.a, .unlimited) catch |err| switch (err) {
            error.FileNotFound => {
                std.debug.print("Can't open font file {s}\n", .{path});
                return;
            },
            else => return err,
        };
        var metrics = Font{};
        try metrics.load(f.d.a, source);
        if (metrics.widths.count() == 0) return;
        const name_in_file = if (metrics.name.len != 0) metrics.name else short;
        const mount_name = if (explicit) try std.mem.concat(f.d.a, u8, &.{ name_in_file, " ", path }) else name_in_file;
        f.d.fonts[pos - 1] = metrics;
        f.d.mounts[pos - 1] = mount_name;
        f.d.labels[pos - 1] = label;
        if (f.d.mode == .device) try f.d.out.print("x font {d} {s}\nf{d}\n", .{ pos, mount_name, f.d.current.face });
    }
    pub fn font(f: *Formatter, face: Str) void {
        var next = f.prev.face;
        if (face.len != 0 and !eq(face, "P")) {
            next = std.fmt.parseInt(usize, face, 10) catch for (f.d.labels, 1..) |item, i| {
                if (eq(item, face)) break i;
            } else return;
            if (next == 0 or next > face_names.len) return;
        }
        f.prev.face = f.style.face;
        f.style.face = next;
        if (f.before_first_page and f.d.initial_style != null) f.d.initial_style = f.style;
    }
    pub fn size(f: *Formatter, sz: Str) void {
        if (f.terminal()) return;
        const next = if (sz.len == 0 or eq(sz, "0")) f.prev.size else f.relative(sz, 'u', f.style.size);
        f.prev.size = f.style.size;
        f.style.size = std.math.clamp(next, 4, 160);
        if (f.before_first_page and f.d.initial_style != null) f.d.initial_style = f.style;
    }
    fn divert(f: *Formatter, key: Str, append: bool) !void {
        if (key.len == 0) {
            const div = f.diversion orelse return;
            f.diversion = div.parent;
            f.no_space = div.parent_no_space;
            try f.saved.put(f.d.a, div.key, div.lines.items);
            _ = f.macros.remove(div.key);
            // tab.utf uses 240 basic units per inch (6 lines or 10 columns).
            (try f.number("dn")).value = f.verticalUnits(div.height) + div.extra;
            (try f.number("dl")).value = if (f.terminal()) 24 * div.width else div.width;
            return;
        }
        const div = try f.d.a.create(Diversion);
        div.* = .{ .parent = f.diversion, .parent_no_space = f.no_space, .key = key };
        f.no_space = false;
        if (append) if (f.saved.get(key)) |old| try div.lines.appendSlice(f.d.a, old);
        f.diversion = div;
    }

    fn nextTrap(f: *Formatter) ?PageTrap {
        var nearest: ?PageTrap = null;
        for (f.traps.items) |t| {
            const y = t.absolute(f.d.page_len);
            if (y <= f.trap_floor or y >= f.d.page_len) continue;
            if (nearest == null or y < nearest.?.absolute(f.d.page_len)) nearest = t;
        }
        return nearest;
    }

    fn fire(f: *Formatter, key: Str) anyerror!void {
        // tmac.an runs its header and footer in a separate environment.
        if (f.manual_title.len != 0 and (eq(key, "}H") or eq(key, "}F"))) {
            const style = f.style;
            const spacing = f.spacing;
            defer f.style = style;
            defer f.spacing = spacing;
            f.style = .{ .size = 9 };
            f.spacing = 110;
            if (eq(key, "}H")) {
                f.d.y = 3 * f.spacing;
                try f.title(f.manual_title);
                f.d.y += 3 * f.spacing;
                f.no_space = true;
            } else {
                f.d.y = f.d.page_len - 3 * f.spacing;
                try f.title("||%||");
                f.d.y = f.d.page_len;
            }
            return;
        }
        if (f.trap_depth >= 32) return error.MacroRecursion;
        f.trap_depth += 1;
        defer f.trap_depth -= 1;
        if (f.saved.get(key)) |lines| return f.replay(lines);
        const body = f.macros.get(key) orelse return;
        try f.invoke(body, "", 0);
    }

    const TrapMode = enum { input, output, finish };

    fn pageTraps(f: *Formatter, mode: TrapMode) anyerror!void {
        if (f.diversion != null or f.html != null) return;
        while (f.nextTrap()) |t| {
            if (f.trap_depth >= 32) return error.MacroRecursion;
            f.trap_depth += 1;
            defer f.trap_depth -= 1;
            const y = t.absolute(f.d.page_len);
            if (y > f.d.y and mode != .finish) break;
            if (y > f.d.y) try f.d.space(y - f.d.y, f.style.size);
            f.trap_floor = y;
            f.trap_runs +%= 1;
            // A trap encountered between input lines can continue filling
            // the current paragraph until the macro itself requests a break.
            if (mode != .output) {
                const page = f.d.ejections;
                try f.fire(t.key);
                if (f.d.ejections != page) return;
                continue;
            }
            // Traps can interrupt a line while its last word is still being
            // measured. Keep those buffers alive until the macro returns.
            const line = f.line;
            const line_length = f.line_length;
            const word = f.word;
            const pending = f.pending;
            const position = f.position;
            const temp = f.temp;
            f.line = .empty;
            f.word = .empty;
            f.pending = 0;
            f.position = 0;
            f.temp = null;
            try f.fire(t.key);
            try f.appendWord();
            try f.flush(false);
            f.line = line;
            f.line_length = line_length;
            f.word = word;
            f.pending = pending;
            f.position = position;
            f.temp = temp;
        }
        f.trap_floor = @max(f.trap_floor, f.d.y);
    }

    fn pageStart(f: *Formatter, mode: TrapMode) !void {
        if (f.diversion != null or f.html != null) return;
        f.before_first_page = false;
        if (f.d.atBottom()) {
            try f.d.pageEnd(false);
            f.trap_floor = -1;
        }
        if (f.trap_floor < 0) try f.pageTraps(mode);
    }

    fn savedSpace(f: *Formatter, amount: i64) !void {
        if (amount < 0) return;
        // sv accumulates in basic units across pages and diversions.
        // Its default is one unit, not a full line of vertical spacing.
        if (f.diversion == null and f.d.atBottom()) try f.pageStart(.input);
        f.saved_space +|= amount;
        const initial = f.before_first_page and f.diversion == null;
        const room = (f.builtin(".t") orelse return) + @as(i64, @intFromBool(initial));
        if (f.saved_space > room) return;
        const units = f.saved_space;
        f.saved_space = 0;
        if (f.diversion) |div| {
            const n = @divTrunc(units, f.verticalUnits(1));
            const extra = units - f.verticalUnits(n);
            div.extra += extra;
            try f.emit(&.{}, 0, n);
            div.lines.items[div.lines.items.len - 1].extra = extra;
            return f.diversionTrap();
        }
        if (units == 0) return;
        if (initial) {
            // casesv calls newline directly while nl still starts at -1.
            // The first device page remains unnumbered until ejection.
            f.before_first_page = false;
            f.d.pre_page = true;
            f.d.active = true;
            f.d.current = .{ .face = 0, .size = 0 };
            f.d.y_extra = -1;
            f.trap_floor = 0;
        } else try f.pageStart(.input);
        const n = @divTrunc(units, f.verticalUnits(1));
        f.d.y_extra += units - f.verticalUnits(n);
        try f.d.space(n, f.style.size);
        try f.pageTraps(.input);
        if (f.d.atBottom()) try f.pageStart(.input);
    }

    fn needSpace(f: *Formatter, need: i64) !void {
        if (f.html != null) return;
        if (f.diversion) |div| {
            const distance = div.distance() orelse return;
            if (need > distance) {
                f.no_space = false;
                try f.output(&.{}, 0, distance);
            }
            return;
        }
        // As in casene, the initial newline only starts the first page.
        if (f.before_first_page) return f.pageStart(.input);
        try f.pageStart(.input);
        const trap = f.nextTrap();
        const limit = if (trap) |t| t.absolute(f.d.page_len) else f.d.page_len;
        const remaining = limit - f.d.y;
        if (need <= remaining) return;
        f.no_space = false;
        if (trap != null) {
            try f.d.space(remaining, f.style.size);
        } else {
            try f.d.startPage(f.style);
            try f.d.pageEnd(false);
            f.trap_floor = -1;
        }
        try f.pageTraps(.input);
    }

    fn moveUp(f: *Formatter, target: i64) !void {
        const y = f.verticalPosition();
        if (f.no_space or target < 0 or target >= y) return;
        if (f.diversion != null) return f.output(&.{}, 0, target - y);
        if (f.terminal() and f.d.visible()) {
            for (0..@intCast(f.d.y - target)) |_| try f.d.out.writeAll("\x1b7");
        }
        f.d.y = target;
        // Traps below the new location become eligible again. The
        // page-top trap is special and fires on arrival at zero.
        f.trap_floor = if (target == 0) -1 else target;
        if (target == 0) try f.pageTraps(.output);
    }

    fn diversionTrap(f: *Formatter) anyerror!void {
        const div = f.diversion orelse return;
        if (!div.due(f)) return;
        const key = div.trap.?.key;
        div.fired = true;
        // A wrapped line may already have a word for the following line.
        const word = f.word;
        f.word = .empty;
        defer f.word = word;
        try f.fire(key);
        try f.appendWord();
    }

    fn output(f: *Formatter, glyphs: []const Glyph, left: i64, spacing: i64) !void {
        try f.emit(glyphs, left, spacing);
        if (f.diversion != null) return f.diversionTrap();
        try f.pageTraps(.output);
    }

    fn emit(f: *Formatter, glyphs: []const Glyph, left: i64, spacing: i64) !void {
        if (glyphs.len != 0) f.no_space = false;
        if (f.diversion) |div| {
            var width = left;
            for (glyphs) |g| width += g.gap + g.width;
            div.width = @max(div.width, width);
            div.height += spacing;
            try div.lines.append(f.d.a, .{ .glyphs = try f.d.a.dupe(Glyph, glyphs), .indent = left, .spacing = spacing });
            return;
        }
        if (f.manual_pages) {
            if (f.manual_start and glyphs.len == 0) return;
            f.manual_left -= spacing;
            f.manual_start = f.manual_left <= 0;
            if (f.manual_start) f.manual_left = 52;
        }
        try f.pageStart(.output);
        if (glyphs.len == 0) {
            const limit = if (f.nextTrap()) |t| t.absolute(f.d.page_len) else f.d.page_len;
            try f.d.space(@min(spacing, limit - f.d.y), f.style.size);
        } else {
            // Table cells are diversions replayed at the table position.
            // The surrounding manual applies its page offset at replay.
            const offset = if (f.table_block) f.d.offset else 0;
            try f.d.outputLine(glyphs, left - offset, spacing);
        }
    }

    fn replay(f: *Formatter, lines: []const SavedLine) !void {
        for (lines) |line| {
            if (f.fuel == 0) return error.ExpansionTooLarge;
            f.fuel -= 1;
            // FLSS followed by zero terminates the saved input stream.
            if (line.spacing == 0 and line.extra == 0) return;
            if (f.fill and line.glyphs.len == 0) {
                // getch ignores the saved FLSS in fill mode. Only the
                // newline survives, even for reverse or multi-line motion.
                try f.text("");
                continue;
            }
            if (!f.fill) {
                try f.appendWord();
                try f.flush(false);
                if (line.spacing < 0) {
                    try f.moveUp(@max(0, f.verticalPosition() + line.spacing));
                    continue;
                }
                if (line.extra != 0) {
                    if (f.diversion) |div| div.extra += line.extra else f.d.y_extra += line.extra;
                }
                try f.output(line.glyphs, if (line.glyphs.len == 0) 0 else line.indent + f.indent, line.spacing);
                continue;
            }
            // tbreak stored each space as WORDSP and horizontal motion.
            // Keep its device marker, but only the newline separating
            // saved lines is a new opportunity for adjustment or wrapping.
            const start = f.word.items.len;
            try f.word.appendSlice(f.d.a, line.glyphs);
            const saved = f.word.items[start..];
            saved[0].gap += line.indent;
            for (saved) |*g| {
                if (g.word) g.markers = @max(g.markers, g.space_count);
                g.word = false;
                if (g.gap != 0) f.no_break = true;
            }
            // A leading marker in the saved line follows the marker
            // introduced by joining it to a previous word, if any.
            saved[0].space_count = saved[0].markers +| 1;
            try f.appendWord();
            if (f.center > 0) {
                try f.flush(false);
                f.center -= 1;
                continue;
            }
            const space = try f.d.width(f.style, " ", false);
            f.pending = space;
            var tail = line.glyphs;
            while (tail.len > 0) : (tail = tail[0 .. tail.len - 1]) {
                const code = tail[tail.len - 1].code;
                if (code.len != 1) break;
                if (std.mem.findScalar(u8, "\")]*'", code[0]) != null) continue;
                if (std.mem.findScalar(u8, ".!?", code[0]) != null) f.pending += space;
                break;
            }
        }
    }

    // donum in n7.c reserves a fixed field outside the text measure.
    // .nn suppresses the number and freezes the counter. A non-multiple
    // of the .nm interval reserves the same field but advances the counter.
    fn numberLine(f: *Formatter, left: i64) !i64 {
        const opts = &f.numbering;
        const reg = try f.number("ln");
        const digit_width = try f.d.width(opts.style, "1", false);
        const n = reg.value;
        if (opts.suppress > 0) {
            opts.suppress -= 1;
        } else {
            reg.value +|= 1;
            if (@rem(n, opts.step) == 0) {
                const digits = try std.fmt.allocPrint(f.d.a, "{d}", .{n});
                f.line.items[0].gap += left + opts.gap * digit_width;
                const prefix = try f.line.addManyAt(f.d.a, 0, digits.len);
                for (prefix, 0..) |*g, i| {
                    const code = digits[i..][0..1];
                    g.* = .{ .style = opts.style, .code = code, .width = try f.d.width(opts.style, code, false) };
                }
                return (opts.indent + @max(0, opts.width - @as(i64, @intCast(digits.len)))) * digit_width;
            }
        }
        return left + (opts.indent + opts.width + opts.gap) * digit_width;
    }
    fn flush(f: *Formatter, justify: bool) !void {
        try f.flushLine(justify, false);
    }

    fn flushLine(f: *Formatter, justify: bool, ejecting: bool) !void {
        if (f.line.items.len == 0) {
            f.pending = 0;
            return;
        }
        var left = f.temp orelse f.indent;
        const extra = @max(0, f.line_length - left - f.position);
        f.justify_from_end = justify and !f.justify_from_end;
        if (f.center > 0 or f.adjust == .center) left += @divTrunc(extra, 2) else if (f.adjust == .right) left += extra else if (justify and f.adjust == .both) {
            var count: i64 = 0;
            for (f.line.items) |g| if (g.word) {
                count += 1;
            };
            if (count > 0) {
                var rem = @rem(extra, count);
                var remaining = count;
                for (f.line.items) |*g| if (g.word) {
                    // Plan 9 alternates the end receiving the leftover units.
                    const bonus = if (f.justify_from_end) rem >= remaining else rem > 0;
                    remaining -= 1;
                    g.gap += @divTrunc(extra, count) + @as(i64, @intFromBool(bonus));
                    if (bonus) rem -= 1;
                };
            }
        }
        if (f.margin) |glyph| {
            var mark = glyph;
            var extent = f.temp orelse f.indent;
            for (f.line.items) |g| extent += g.width + g.gap;
            mark.gap = @max(0, f.length - extent + f.margin_gap);
            try f.line.append(f.d.a, mark);
            if (f.margin_state == .once) f.margin = null else f.margin_state = .used;
        }
        if (f.numbering.enabled) left = try f.numberLine(left);
        const traps = f.trap_runs;
        try f.emit(f.line.items, left, f.spacing);
        // Extra newlines belong to tbreak, not .sp, empty lines or
        // titles. A trap during word wrapping or ejection runs after
        // clearing this line, so it can resume filling the next one.
        var lines = f.line_spacing;
        while (true) : (lines -= 1) {
            if (f.diversion) |div| {
                if (div.due(f)) break;
            } else if (ejecting or f.interrupted != null) {
                if (f.nextTrap()) |t| {
                    if (t.absolute(f.d.page_len) <= f.d.y) break;
                }
            } else try f.pageTraps(.output);
            if (lines <= 1 or traps != f.trap_runs) break;
            if (f.fuel == 0) return error.ExpansionTooLarge;
            f.fuel -= 1;
            try f.emit(&.{}, 0, f.spacing);
        }
        f.temp = null;
        f.position = 0;
        f.pending = 0;
        f.line.clearRetainingCapacity();
        if (f.diversion != null) {
            try f.diversionTrap();
        } else if (f.interrupted != null) try f.pageTraps(.input);
    }
    fn explicitBreak(g: Glyph, index: usize) bool {
        return g.optional or (index > 0 and (eq(g.code, "-") or eq(g.code, "em")));
    }

    // A false result defers the lookup until the word moves past
    // a trap or page boundary under .hy 2.
    fn hyphenate(f: *Formatter, glyphs: []const Glyph, points: *[498]bool) !bool {
        if (f.hy == 0 or glyphs.len < 5 or glyphs.len > 498) return true;
        if (f.hy & 2 != 0) {
            if (f.diversion) |div| {
                if (div.distance()) |n| if (n <= f.spacing) return false;
            } else {
                const until = if (f.nextTrap()) |t| t.absolute(f.d.page_len) else f.d.page_len;
                if (until - f.d.y <= f.spacing) return false;
            }
            if (f.manual_pages and f.manual_left == 1) return false;
        }
        var letters: [498]u8 = undefined;
        var start: usize = 0;
        var end: usize = 0;
        for (glyphs, 0..) |g, i| {
            if (g.code.len != 1 or !std.ascii.isAlphabetic(g.code[0])) {
                if (end == 0) start = i + 1;
                continue;
            }
            if (end != 0 and end != i) return true;
            letters[i] = std.ascii.toLower(g.code[0]);
            end = i + 1;
        }
        if (end < start + 5) return true;
        try f.patterns.breaks(f.d.a, letters[start..end], points[start..end]);
        points[start] = false;
        points[start + 1] = false;
        points[end - 1] = false;
        if (f.hy & 8 != 0) points[start + 2] = false;
        if (f.hy & 4 != 0) points[end - 2] = false;
        return true;
    }

    fn putWord(f: *Formatter, word: []Glyph) !void {
        // setnel in n7.c takes the current .ll only when starting a line.
        // A subsequent .ll changes the register immediately but leaves
        // the space available for this line and its adjustment unchanged.
        if (f.line.items.len == 0) f.line_length = f.length;
        word[0].word = (f.position > 0 or (word[0].control and f.line.items.len != 0)) and f.pending != 0;
        // Preserve word boundaries preceding a device control, even for
        // successive zero-width words separated by narrow spaces.
        if (f.fill and word[0].control and word[0].gap > 0 and f.pending > 0) {
            const space = try f.d.width(word[0].style, " ", false);
            if (space > 0) word[0].space_count = @intCast(std.math.clamp(@divTrunc(f.pending, space), 1, 255));
        }
        word[0].gap += f.pending;
        try f.line.appendSlice(f.d.a, word);
        for (word) |g| f.position += g.width + g.gap;
        f.pending = 0;
    }

    // Like wordp and wch in n7.c, a partially moved word remains
    // available while a trap reads control lines or starts new text.
    const Word = struct {
        glyphs: []Glyph,
        environment: u8,
        start: usize = 0,
        width: i64 = 0,
        explicit: bool = false,
        no_break: bool,
        points: [498]bool = undefined,
        computed: bool = false,
    };

    fn appendWord(f: *Formatter) !void {
        if (f.word.items.len == 0) return;
        var w = Word{ .glyphs = f.word.items, .environment = f.environment, .no_break = f.no_break };
        f.no_break = false;
        if (f.fill and f.center == 0) {
            for (w.glyphs, 0..) |g, i| {
                w.width += g.width + g.gap;
                w.explicit = w.explicit or explicitBreak(g, i);
            }
            try f.moveWord(&w, false);
        } else try f.putWord(w.glyphs);
        f.word.clearRetainingCapacity();
    }

    fn resumeWord(f: *Formatter, single: bool) anyerror!void {
        const w = f.interrupted orelse return;
        if (w.environment != f.environment) return;
        f.interrupted = null;
        try f.moveWord(w, single);
        if (w.start < w.glyphs.len) f.interrupted = w;
        if (!single and f.line.items.len != 0) f.pending = try f.d.width(f.style, " ", false);
    }

    fn moveWord(f: *Formatter, w: *Word, single: bool) anyerror!void {
        const word = w.glyphs;
        while (true) {
            const empty = f.line.items.len == 0;
            const length = if (empty) f.length else f.line_length;
            const left = length - (f.temp orelse f.indent) - f.position;
            if (w.width + f.pending <= left) break;
            var cut = w.start;
            var used: i64 = 0;
            if (!w.no_break and (w.explicit or w.computed or empty or left > 3 * try f.d.width(f.style, " ", false))) {
                if (!w.explicit and !w.computed) {
                    w.points = @splat(false);
                    w.computed = try f.hyphenate(word, &w.points);
                }
                var extent: i64 = 0;
                for (word[w.start .. word.len - 1], w.start..) |g, i| {
                    extent += g.width + g.gap;
                    const allowed = if (w.explicit) explicitBreak(g, i) else i + 1 < w.points.len and w.points[i + 1];
                    if (!allowed) continue;
                    // On an empty line the first available break is
                    // used even if that syllable exceeds the measure.
                    const fits = extent + try f.d.width(g.style, "hy", true) <= left - f.pending;
                    if (fits or (empty and cut == w.start)) {
                        cut = i + 1;
                        used = extent;
                    }
                    if (!fits) break;
                }
            }
            if (cut > w.start) {
                const last = word[cut - 1];
                try f.putWord(word[w.start..cut]);
                if (!eq(last.code, "-") and !eq(last.code, "em")) {
                    const hy = try f.d.width(last.style, "hy", true);
                    try f.line.append(f.d.a, .{ .style = last.style, .code = "hy", .width = hy, .special = true });
                    f.position += hy;
                }
                w.start = cut;
                w.width -= used;
            } else if (empty) break;
            if (single) return;
            {
                // The trap can take over this word. Its own input
                // must not overwrite the original glyph buffer.
                const saved_word = f.word;
                const previous = f.interrupted;
                f.word = .empty;
                f.interrupted = w;
                defer f.word = saved_word;
                defer f.interrupted = previous;
                try f.flush(true);
                if (f.d.atBottom()) try f.pageStart(.input);
            }
            if (w.start == word.len) {
                f.pending = 0;
                return;
            }
        }
        try f.putWord(word[w.start..]);
        w.start = word.len;
    }
    fn add(f: *Formatter, raw: Str, special: bool) !void {
        const code = if (special) raw else f.translations.get(raw) orelse raw;
        var style = f.style;
        if (f.underline > 0 and (!f.terminal() or (!special and (code.len > 1 or (code.len == 1 and std.ascii.isAlphanumeric(code[0])))))) style.face = f.underline_face;
        try f.word.append(f.d.a, .{ .style = style, .code = code, .special = special, .width = try f.d.width(style, code, special), .gap = f.inner_gap });
        f.word.items[f.word.items.len - 1].markers = f.input_markers;
        f.input_markers = 0;
        f.input_x += f.word.items[f.word.items.len - 1].width;
        f.inner_gap = 0;
    }
    fn text(f: *Formatter, input: Str) !void {
        defer if (f.underline > 0) {
            f.underline -= 1;
        };
        if (f.interrupted != null) {
            const single = !f.fill or f.center > 0;
            try f.resumeWord(single);
            if (single) try f.flush(false);
        }
        var s = input;
        if (s.len == 0 or (!f.fill and trim(s).len == 0)) {
            try f.appendWord();
            try f.flush(false);
            try f.output(&.{}, 0, f.spacing);
            f.pending = 0;
            return;
        }
        if (f.fill and !f.continued and s[0] == ' ') try f.flush(false);
        // Tabs measure positions on the input line, independent of the
        // text from preceding lines that fill mode has yet to flush.
        if (!f.continued) {
            f.input_x = 0;
            f.input_markers = 0;
        }
        f.continued = false;
        while (s.len != 0) {
            if (s[0] == ' ' or s[0] == '\t') {
                // A filled tab is horizontal motion within a word. Only a
                // literal space allows the line to break at that motion.
                const inside = f.fill and s[0] != ' ' and (s.len == 1 or s[1] != ' ');
                if (!inside) {
                    const had_word = f.word.items.len != 0;
                    try f.appendWord();
                    // A trap can finish the word and break the line.
                    if (had_word and f.line.items.len == 0 and s[0] == ' ') {
                        s = std.mem.trimStart(u8, s, " ");
                        continue;
                    }
                }
                if (s[0] == ' ') {
                    const space = try f.d.width(f.style, " ", false);
                    if (!f.fill and (s.len == 1 or s[1] != ' ')) f.input_markers +|= 1;
                    f.pending += space;
                    f.input_x += space;
                } else {
                    const here = f.input_x;
                    for (f.tabs) |t| if (t > here) {
                        if (here != 0) f.input_markers +|= 1;
                        if (inside) {
                            f.no_break = true;
                            f.inner_gap += t - here;
                        } else {
                            f.pending += t - here;
                        }
                        f.input_x = t;
                        break;
                    };
                }
                s = s[1..];
                continue;
            }
            const escape = f.escape_char;
            if (s[0] == printable_escape) {
                if (escape.len != 0) try f.add(escape, false);
                s = s[1..];
                continue;
            }
            if (escape.len != 0 and s.len > escape.len and starts(s, escape)) {
                s = s[escape.len..];
                if (starts(s, escape)) {
                    try f.add(escape, false);
                    s = s[escape.len..];
                    continue;
                }
                const literal = s[0..utf.decode(s).?.width];
                const c = s[0];
                s = s[literal.len..];
                switch (c) {
                    'f' => f.font(name(&s)),
                    'k' => {
                        var here = f.position + f.pending + f.inner_gap;
                        for (f.word.items) |g| here += g.width + g.gap;
                        (try f.number(name(&s))).value = here;
                    },
                    's' => {
                        var n: usize = if (s.len > 0 and (s[0] == '+' or s[0] == '-')) 1 else 0;
                        if (n < s.len and std.ascii.isDigit(s[n])) n += 1;
                        if (n == 1 and s[0] >= '1' and s[0] <= '3' and n < s.len and std.ascii.isDigit(s[n])) n += 1;
                        f.size(s[0..n]);
                        s = s[n..];
                    },
                    'X' => {
                        if (s.len < 2) continue;
                        const stop = std.mem.findScalar(u8, s[1..], s[0]) orelse continue;
                        const code = s[1 .. stop + 1];
                        if (f.d.mode == .device) {
                            try f.word.append(f.d.a, .{ .style = f.style, .code = code, .width = 0, .control = true, .gap = f.inner_gap });
                            f.inner_gap = 0;
                        } else if (f.d.mode == .ascii) {
                            try f.add(try std.mem.concat(f.d.a, u8, &.{ "\\X", code, " " }), false);
                        }
                        s = s[stop + 2 ..];
                    },
                    'C' => {
                        if (s.len < 2) continue;
                        const stop = std.mem.findScalar(u8, s[1..], s[0]) orelse continue;
                        const code = s[1 .. stop + 1];
                        if (code.len != 0) try f.add(code, code.len > 1);
                        s = s[stop + 2 ..];
                    },
                    '(' => {
                        const n = @min(2, s.len);
                        try f.add(s[0..n], true);
                        s = s[n..];
                    },
                    '-' => try f.add("\\-", true),
                    'e' => try f.add(escape, false),
                    'c' => {
                        f.continued = true;
                        return;
                    },
                    '%' => {
                        if (f.word.items.len == 0) f.no_break = true else f.word.items[f.word.items.len - 1].optional = true;
                    },
                    '&' => {
                        // A final zero-width character keeps preceding spaces
                        // in the line measure without printing trailing blanks.
                        if (f.terminal() and s.len == 0 and f.pending != 0 and f.word.items.len == 0 and f.line.items.len != 0)
                            try f.word.append(f.d.a, .{ .style = f.style, .code = "", .width = 0, .control = true });
                    },
                    '{', '}', '/', 'u', 'd' => {},
                    ' ', '0', '|', '^' => {
                        const motion = switch (c) {
                            ' ' => try f.d.width(f.style, " ", false),
                            '0' => try f.d.width(f.style, "0", false),
                            '|' => if (f.terminal()) @as(i64, 0) else @divTrunc(f.style.size * 10, 6),
                            else => if (f.terminal()) @as(i64, 0) else @divTrunc(f.style.size * 10, 12),
                        };
                        f.inner_gap += motion;
                        f.input_x += motion;
                    },
                    'h', 'v', 'x' => {
                        if (s.len == 0) break;
                        const stop = std.mem.findScalar(u8, s[1..], s[0]) orelse break;
                        if (c == 'h') {
                            if (stop > 0 and s[1] == '|') {
                                const target = f.value(s[2 .. stop + 1], 'm');
                                f.inner_gap += target - f.input_x;
                                f.input_x = target;
                                s = s[stop + 2 ..];
                                continue;
                            }
                            try f.appendWord();
                            var expr = s[1 .. stop + 1];
                            f.pending += f.readValue(&expr, 'm');
                            // The next character terminates the motion even
                            // when it differs from the opening delimiter.
                            s = s[stop + 2 - expr.len ..];
                            continue;
                        }
                        s = s[stop + 2 ..];
                    },
                    else => try f.add(literal, false),
                }
                continue;
            }
            const rune = utf.decode(s).?;
            if (f.hyphen_char == rune.value) {
                if (f.word.items.len == 0) f.no_break = true else f.word.items[f.word.items.len - 1].optional = true;
            } else try f.add(s[0..rune.width], false);
            s = s[rune.width..];
        }
        try f.appendWord();
        const tail_gap = f.inner_gap;
        f.inner_gap = 0;
        if (!f.fill or f.center > 0) {
            if (f.pending > 0 and f.line.items.len != 0) f.line.items[f.line.items.len - 1].end_word = true;
            try f.flush(false);
            if (f.center > 0) f.center -= 1;
        } else if (f.line.items.len != 0) {
            const sentence = std.mem.trimEnd(u8, input, "\")]*'");
            f.pending = tail_gap + (try f.d.width(f.style, " ", false)) * (if (sentence.len > 0 and std.mem.findScalar(u8, ".!?", sentence[sentence.len - 1]) != null) @as(i64, 2) else 1);
        }
    }
    fn setString(f: *Formatter, key: Str, v: Str, append: bool) !void {
        const str = if (starts(v, "\"")) v[1..] else v;
        // htmlroff/t7.c defines strings and macros in the same table.
        const definitions = if (f.html != null) &f.macros else &f.strings;
        const strval = if (append) try std.mem.concat(f.d.a, u8, &.{ definitions.get(key) orelse "", str }) else str;
        try definitions.put(f.d.a, key, strval);
    }
    fn condition(f: *Formatter, rest: *Str) bool {
        var key = takeWord(rest);
        const invert = starts(key, "!");
        if (invert) key = key[1..];
        const yes = if (eq(key, "n")) f.terminal() else if (eq(key, "t")) !f.terminal() else if (eq(key, "o")) @mod(f.currentPage(), 2) != 0 else if (eq(key, "e")) @mod(f.currentPage(), 2) == 0 else if (std.mem.findAny(u8, key, "=<>")) |i| blk: {
            const l = f.value(key[0..i], 'u');
            const op_len: usize = if (f.html != null and starts(key[i..], "==")) 2 else 1;
            const r = f.value(key[i + op_len ..], 'u');
            break :blk switch (key[i]) {
                '=' => l == r,
                '>' => l > r,
                else => l < r,
            };
        } else f.value(key, 'u') > 0;
        return yes != invert;
    }
    pub fn invoke(f: *Formatter, body: Str, arguments: Str, depth: u8) anyerror!void {
        var params: [9]Str = undefined;
        var count: usize = 0;
        var args = trim(arguments);
        while (args.len != 0 and count < params.len) : (count += 1) {
            if (args[0] == '"') {
                args = args[1..];
                const n = std.mem.findScalar(u8, args, '"') orelse args.len;
                params[count] = args[0..n];
                args = trim(args[@min(n + 1, args.len)..]);
            } else params[count] = takeWord(&args);
        }
        const old = f.params;
        defer f.params = old;
        f.params = params[0..count];
        try f.process(body, depth + 1);
    }
    fn currentPage(f: *Formatter) i64 {
        return if (f.html == null and (f.before_first_page or (f.d.active and f.d.pre_page))) 0 else f.d.page;
    }
    fn pageNumber(f: *Formatter, arg: Str, units: u8) ?i64 {
        const digits = if (starts(arg, "+") or starts(arg, "-")) arg[1..] else arg;
        if (digits.len == 0 or (!std.ascii.isDigit(digits[0]) and digits[0] != '.')) return null;
        return @max(0, f.relative(arg, units, f.currentPage()));
    }
    fn title(f: *Formatter, input: Str) !void {
        if (input.len == 0) return;
        var fields = std.mem.splitScalar(u8, input[1..], input[0]);
        var glyphs: std.ArrayList(Glyph) = .empty;
        defer glyphs.deinit(f.d.a);
        var page_buf: [24]u8 = undefined;
        var page_text = Io.Writer.fixed(&page_buf);
        const page_reg = f.regs.get("%") orelse Register{};
        try page_reg.write(&page_text, f.d.page);
        var pos: i64 = 0;
        for (0..3) |index| {
            const part = fields.next() orelse break;
            if (part.len == 0) continue;
            var s: Str = if (f.page_char.len == 0) part else try std.mem.replaceOwned(u8, f.d.a, part, f.page_char, page_text.buffered());
            var width: i64 = 0;
            var gap: i64 = 0;
            const begin = glyphs.items.len;
            while (s.len > 0) {
                if (f.escapeCode(s, '^') or f.escapeCode(s, '|') or f.escapeCode(s, '&')) {
                    const code = s[f.escape_char.len];
                    if (code != '&') {
                        if (!f.terminal()) gap += @divTrunc(f.style.size * 10, if (code == '^') @as(i64, 12) else 6);
                    }
                    s = s[f.escape_char.len + 1 ..];
                    continue;
                }
                const n = utf.decode(s).?.width;
                const code = s[0..n];
                const advance = try f.d.width(f.style, code, false);
                try glyphs.append(f.d.a, .{ .style = f.style, .code = code, .width = advance, .gap = gap, .word = index > 0 and s[0] == ' ' });
                width += gap + advance;
                gap = 0;
                s = s[n..];
            }
            if (glyphs.items.len == begin) continue;
            const start: i64 = switch (index) {
                0 => 0,
                1 => @divTrunc(f.title_length - width - gap, 2),
                else => f.title_length - width - gap,
            };
            glyphs.items[begin].gap += start - pos;
            glyphs.items[glyphs.items.len - 1].end_word = true;
            pos = start + width;
        }
        // nroff casetl emits an explicit horiz(po) even in a diversion.
        try f.output(glyphs.items, if (f.table_block) f.d.offset else 0, f.spacing);
    }
    fn request(f: *Formatter, line_input: Str, depth: u8) anyerror!void {
        const control = f.controlWidth(line_input);
        const request_text = trim(line_input[control..]);
        var line_text = request_text;
        const label = if (f.html == null and (starts(line_text, "cc") or starts(line_text, "c2") or starts(line_text, "ec"))) blk: {
            // getrq consumes two bytes, so the replacement can follow
            // the request name without an intervening space.
            line_text = trim(line_text[2..]);
            break :blk request_text[0..2];
        } else if (f.html == null and starts(line_text, "ti") and line_text.len > 2 and std.ascii.isDigit(line_text[2])) blk: {
            line_text = line_text[2..];
            break :blk "ti";
        } else takeWord(&line_text);
        if (label.len == 0) return;
        const cmd = if (f.html) |*html| html.resolve(label) else label;
        if (f.html == null or cmd.len == 0) {
            if (f.html) |*html| if (try html.replay(f, label, line_text)) return;
            if (f.saved.get(label)) |lines| return f.replay(lines);
            if (f.macros.get(label)) |body| return f.invoke(body, line_text, depth);
            if (cmd.len == 0) return;
        }
        if (eq(cmd, "if") or eq(cmd, "ie") or eq(cmd, "el")) {
            const yes = if (eq(cmd, "el")) !f.last_condition else blk: {
                var test_expr = try f.expand(conditionWord(&line_text, f.escape_char), 0, false);
                break :blk f.condition(&test_expr);
            };
            if (eq(cmd, "ie")) f.last_condition = yes;
            if (yes and line_text.len > 0) {
                const selected = if (f.html != null) try std.mem.concat(f.d.a, u8, &.{ line_text, "\n" }) else line_text;
                try f.process(selected, depth + 1);
            }
            return;
        }
        if (eq(cmd, "tm") or (f.html != null and eq(cmd, "ab"))) {
            std.debug.print("{s}\n", .{line_text});
            if (eq(cmd, "ab")) {
                f.html.?.failed = true;
                f.stopped = true;
            }
            return;
        }
        if (eq(cmd, "ex")) {
            f.stopped = true;
            return;
        }
        if (eq(cmd, "so") or eq(cmd, "mso")) {
            const path = if (eq(cmd, "so")) line_text else try std.fs.path.join(f.d.a, &.{ f.root, "tmac", line_text });
            return f.file(path, depth + 1);
        }
        if (f.html == null and eq(cmd, "tl")) return f.title(line_text);
        const operands = line_text;
        const arg = takeWord(&line_text);
        if (f.html) |*html| {
            if (eq(cmd, "ds")) _ = html.formatted.remove(arg);
            if (eq(cmd, "html") or eq(cmd, "ihtml")) return html.request(cmd[0] == 'i', arg, line_text);
            if (try html.layout(f, cmd, label, arg, line_text)) return;
            if (eq(cmd, "lf") and arg.len != 0) {
                const path = takeWord(&line_text);
                if (line_text.len == 0) {
                    html.source.line = f.value(arg, 'u') -| 1;
                    if (path.len != 0) html.source.path = path;
                }
                return;
            }
        }
        if (f.html == null and (eq(cmd, "ec") or eq(cmd, "eo"))) {
            f.escape_char = if (eq(cmd, "eo")) "" else if (utf.decode(arg)) |r| arg[0..r.width] else "\\";
            return;
        }
        if (f.html == null and (eq(cmd, "cc") or eq(cmd, "c2"))) {
            const primary = eq(cmd, "cc");
            const first: Str = if (utf.decode(arg)) |r| arg[0..r.width] else if (primary) "." else "'";
            if (primary) f.control_char = first else f.no_break_char = first;
            return;
        }
        if (f.html == null and eq(cmd, "pc")) {
            f.page_char = if (utf.decode(arg)) |r| arg[0..r.width] else "";
            return;
        }
        if (f.html == null and eq(cmd, "pn")) {
            // casepn suppresses scaling and leaves the pending number
            // unchanged when the request has no numeric argument.
            if (f.pageNumber(arg, 'E')) |n| {
                if (f.before_first_page) f.d.page = n else f.d.next_page = n;
            }
            return;
        }
        if (f.html == null and eq(cmd, "ev")) return f.switchEnvironment(arg);
        if (eq(cmd, "lt")) {
            f.title_length = std.math.clamp(f.relative(arg, 'm', f.title_length), 1, 1000000);
            return;
        }
        if (eq(cmd, "ns") or eq(cmd, "rs")) {
            f.no_space = eq(cmd, "ns");
            return;
        }
        if (eq(cmd, "ha")) {
            f.patterns.tex = arg.len == 0 or f.value(arg, 'u') != 0;
            return;
        }
        if (eq(cmd, "ht")) {
            f.patterns.threshold = if (arg.len == 0) 160 else f.value(arg, 'u');
            return;
        }
        if (eq(cmd, "fp")) {
            const pos = std.fmt.parseInt(usize, arg, 10) catch return;
            const font_label = takeWord(&line_text);
            return f.mount(pos, font_label, takeWord(&line_text));
        }
        if (eq(cmd, "ul")) {
            f.underline = if (arg.len == 0) 1 else f.value(arg, 'u');
            return;
        }
        if (eq(cmd, "uf")) {
            f.underline_face = std.math.clamp(std.fmt.parseInt(usize, arg, 10) catch 2, 1, face_names.len);
            return;
        }
        if (eq(cmd, "hc")) {
            f.hyphen_char = if (utf.decode(arg)) |rune| rune.value else null;
            return;
        }
        if (eq(cmd, "tr")) {
            var pairs = operands;
            while (utf.decode(pairs)) |from| {
                const key = pairs[0..from.width];
                pairs = pairs[from.width..];
                const len = if (utf.decode(pairs)) |to| to.width else 0;
                try f.translations.put(f.d.a, key, if (len == 0) " " else pairs[0..len]);
                pairs = pairs[len..];
            }
            return;
        }
        if (eq(cmd, "hw")) return f.patterns.add(f.d.a, operands);
        if (eq(cmd, "hy") or eq(cmd, "nh")) {
            f.hy = if (eq(cmd, "nh")) 0 else if (arg.len == 0) 1 else @intCast(std.math.clamp(f.value(arg, 'u'), 0, 255));
            return;
        }
        if (eq(cmd, "it")) {
            f.input_macro = takeWord(&line_text);
            f.input_left = if (f.html != null and f.input_macro.len == 0) 0 else f.value(arg, 'u');
            return;
        }
        if (eq(cmd, "em")) {
            f.end_macro = arg;
            return;
        }
        if (f.html == null and eq(cmd, "dt")) {
            const div = f.diversion orelse return;
            const key = takeWord(&line_text);
            div.fired = false;
            div.trap = if (arg.len == 0 or key.len == 0) null else .{ .key = key, .location = f.value(arg, 'v') };
            return;
        }
        if (f.html == null and eq(cmd, "mk")) {
            const y = f.verticalPosition();
            if (arg.len != 0) {
                (try f.number(arg)).value = f.positionUnits();
            } else if (f.diversion) |div| div.mark = y else f.mark = y;
            return;
        }
        if (f.html == null and eq(cmd, "rt")) {
            const mark = if (f.diversion) |div| div.mark else f.mark;
            const target = if (arg.len == 0) mark else f.relative(arg, 'v', f.verticalPosition());
            return f.moveUp(target);
        }
        if (eq(cmd, "wh") or eq(cmd, "ch")) {
            const change = eq(cmd, "ch");
            const second = takeWord(&line_text);
            const where = f.value(if (change) second else arg, 'v');
            const key = if (change) arg else second;
            for (f.traps.items, 0..) |*t, i| {
                if (if (change) eq(t.key, key) else t.location == where) {
                    if (second.len == 0) {
                        _ = f.traps.orderedRemove(i);
                    } else t.* = .{ .key = key, .location = where };
                    return;
                }
            }
            if (!change and key.len > 0) try f.traps.append(f.d.a, .{ .key = key, .location = where });
            return;
        }
        if (eq(cmd, "di") or eq(cmd, "da")) return f.divert(arg, eq(cmd, "da"));
        if (eq(cmd, "ds") or eq(cmd, "as")) return f.setString(arg, line_text, eq(cmd, "as"));
        if (eq(cmd, "af")) {
            if (arg.len != 0 and line_text.len != 0) (try f.number(arg)).setFormat(takeWord(&line_text));
            return;
        }
        if (eq(cmd, "nr")) {
            if (arg.len == 0) return;
            const reg = try f.number(arg);
            const val = takeWord(&line_text);
            if (val.len == 0) return;
            reg.value = f.relative(val, 'u', f.builtin(arg) orelse reg.value);
            if (f.html) |*html| {
                if (html.register(arg)) |value_ptr| value_ptr.* = reg.value;
            }
            const step = takeWord(&line_text);
            if (step.len != 0) reg.increment = f.value(step, 'u');
            return;
        }
        if (eq(cmd, "rr")) {
            var key = arg;
            while (key.len != 0) : (key = takeWord(&line_text)) {
                _ = f.regs.remove(key);
                if (f.html) |*html| {
                    if (html.register(key)) |value_ptr| value_ptr.* = 0;
                }
            }
            return;
        }
        if (eq(cmd, "rm")) {
            var key = arg;
            while (key.len != 0) : (key = takeWord(&line_text)) {
                _ = f.macros.remove(key);
                _ = f.strings.remove(key);
                _ = f.saved.remove(key);
                if (f.html) |*html| {
                    _ = html.requests.remove(key);
                    _ = html.formatted.remove(key);
                } else break;
            }
            return;
        }
        if (eq(cmd, "rn")) {
            const key = takeWord(&line_text);
            if (f.html) |*html| {
                if (arg.len == 0 or key.len == 0) return;
                try html.rename(arg, key);
            }
            if (f.saved.get(arg)) |v| {
                try f.saved.put(f.d.a, key, v);
                _ = f.saved.remove(arg);
            }
            if (f.strings.get(arg)) |v| {
                try f.strings.put(f.d.a, key, v);
                _ = f.strings.remove(arg);
            }
            if (f.macros.get(arg)) |v| {
                try f.macros.put(f.d.a, key, v);
                _ = f.macros.remove(arg);
            } else if (f.html != null) {
                _ = f.macros.remove(key);
            }
            return;
        }
        if (eq(cmd, "ft")) {
            f.font(arg);
            return;
        }
        if (eq(cmd, "ps")) {
            f.size(arg);
            return;
        }
        if (eq(cmd, "ls")) {
            const old = f.line_spacing;
            f.line_spacing = if (arg.len == 0) f.prior_line_spacing else std.math.clamp(f.relative(arg, 'u', old), 1, 100000);
            f.prior_line_spacing = old;
            return;
        }
        if (eq(cmd, "nn")) {
            f.numbering.suppress = @max(1, f.value(arg, 'u'));
            return;
        }
        if (eq(cmd, "nm")) {
            const opts = &f.numbering;
            opts.enabled = arg.len != 0;
            opts.suppress = 0;
            if (!opts.enabled) return;
            const reg = try f.number("ln");
            if (std.mem.findScalar(u8, "+-.0123456789", arg[0]) != null)
                reg.value = @max(0, f.relative(arg, 'u', reg.value));
            for ([_]*i64{ &opts.step, &opts.gap, &opts.indent, &opts.width }, [_]i64{ 1, 0, 0, 3 }) |setting, minimum| {
                const item = takeWord(&line_text);
                if (item.len == 0) break;
                if (std.mem.findScalar(u8, "+-.0123456789", item[0]) != null)
                    setting.* = std.math.clamp(f.value(item, 'u'), minimum, 100000);
            }
            opts.style = f.style;
            return;
        }
        if (eq(cmd, "mc")) {
            if (arg.len == 0) {
                if (f.margin_state == .used) f.margin = null else f.margin_state = .once;
                return;
            }
            const special = f.escapeCode(arg, '(') and arg.len >= f.escape_char.len + 3;
            const code = if (special) arg[f.escape_char.len + 1 ..][0..2] else arg[0..utf.decode(arg).?.width];
            f.margin = .{ .style = f.style, .code = code, .special = special, .width = try f.d.width(f.style, code, special) };
            f.margin_state = .fresh;
            const gap = takeWord(&line_text);
            if (gap.len != 0) f.margin_gap = @max(0, f.value(gap, 'm'));
            return;
        }
        if (eq(cmd, "vs")) {
            const next = if (arg.len == 0) f.prior_spacing else f.relative(arg, 'p', f.spacing);
            f.prior_spacing = f.spacing;
            f.spacing = std.math.clamp(next, 1, 100000);
            return;
        }
        if (eq(cmd, "pl")) {
            f.d.page_len = std.math.clamp(f.relative(arg, 'v', f.d.page_len), 1, 1000000);
            return;
        }
        if (eq(cmd, "po")) {
            f.d.offset = std.math.clamp(f.relative(arg, 'm', f.d.offset), 0, 1000000);
            return;
        }
        if (eq(cmd, "ll")) {
            const old = f.length;
            f.length = if (arg.len == 0) f.prior_length else std.math.clamp(f.relative(arg, 'm', old), 1, 1000000);
            f.prior_length = old;
            return;
        }
        if (eq(cmd, "na")) {
            f.adjust = .left;
            return;
        }
        if (eq(cmd, "ad")) {
            f.adjust = if (eq(arg, "r")) .right else if (eq(arg, "c")) .center else if (eq(arg, "l")) .left else .both;
            return;
        }
        if (eq(cmd, "ta")) {
            var v = arg;
            var last: i64 = 0;
            for (&f.tabs) |*tab| {
                tab.* = f.relative(v, 'm', last);
                last = tab.*;
                v = takeWord(&line_text);
            }
            return;
        }
        if (f.html == null and eq(cmd, "sv")) return f.savedSpace(if (arg.len == 0) 1 else f.verticalUnits(f.value(arg, 'v')));
        if (f.html == null and eq(cmd, "os")) return f.savedSpace(0);
        if (eq(cmd, "ne")) return f.needSpace(if (arg.len == 0) f.spacing else f.value(arg, 'v'));
        const breaking = [_]Str{ "br", "sp", "bp", "in", "ti", "ce", "fi", "nf" };
        for (breaking) |key| {
            if (eq(cmd, key)) break;
        } else return;
        if (eq(cmd, "bp") and (f.diversion != null or f.table_block)) return;
        const requested_page = if (eq(cmd, "bp")) f.pageNumber(arg, 'u') else null;
        // n1.c sets nb when both controls are the same character.
        const break_line = if (f.html != null) line_input[0] == '.' else !starts(line_input, f.no_break_char);
        if (break_line) {
            try f.pageStart(.input);
            if (f.line.items.len == 0) try f.resumeWord(true);
            try f.appendWord();
            try f.flush(false);
        }
        if (eq(cmd, "sp")) {
            const amount = if (arg.len == 0) f.spacing else f.value(arg, 'v');
            if (f.d.running != null and f.d.page > 1 and !f.d.active) return;
            if (!f.no_space and amount > 0) {
                const distance = if (f.diversion) |div| div.distance() orelse amount else amount;
                try f.emit(&.{}, 0, @min(distance, amount));
                if (f.diversion != null) try f.diversionTrap() else try f.pageTraps(.input);
            }
            if (amount < 0) try f.moveUp(@max(0, f.verticalPosition() + amount));
            return;
        }
        if (eq(cmd, "bp")) {
            if (requested_page) |n| f.d.next_page = n else if (f.no_space) return;
            try f.d.startPage(f.style);
            const page = f.d.ejections;
            try f.pageTraps(.finish);
            // A trap may have released enough saved space to eject.
            if (page == f.d.ejections) {
                try f.d.pageEnd(false);
                f.trap_floor = -1;
            }
            return;
        }
        if (eq(cmd, "in")) {
            const old = f.indent;
            f.indent = if (arg.len == 0 or std.mem.findScalar(u8, "+-.0123456789", arg[0]) == null) f.prior_indent else std.math.clamp(f.indentation(arg), 0, 1000000);
            f.prior_indent = old;
        }
        if (eq(cmd, "ti")) f.temp = std.math.clamp(f.indentation(arg), 0, 1000000);
        if (eq(cmd, "ce")) f.center = if (arg.len == 0) 1 else f.value(arg, 'u');
        if (eq(cmd, "fi")) f.fill = true;
        if (eq(cmd, "nf")) f.fill = false;
    }
    fn process(f: *Formatter, input: Str, depth: u8) anyerror!void {
        if (depth > 64) return error.MacroRecursion;
        // String and macro input is already past the calling line. Only
        // physical files advance their source line for every record.
        const saved_depth = if (f.html) |*html| html.input_depth else 0;
        if (f.html) |*html| html.input_depth = depth;
        defer if (f.html) |*html| {
            html.input_depth = saved_depth;
        };
        const source = if (f.html) |*html| &html.source else null;
        const physical = if (source) |src| src.depth == depth else false;
        const first_expansion = if (source) |src| depth == src.depth + 1 else false;
        if (first_expansion) source.?.line +|= 1;
        defer if (first_expansion) {
            source.?.line -|= 1;
        };
        var lines = std.mem.splitScalar(u8, input, '\n');
        while (lines.next()) |record| {
            var raw = record;
            defer if (f.invalid_env != null and depth == 0 and f.error_line == 0) {
                const offset = (lines.index orelse input.len) - record.len - @as(usize, @intFromBool(lines.index != null));
                f.error_line = 1 + std.mem.countScalar(u8, input[0..offset], '\n');
            };
            defer if (physical) {
                source.?.line +|= 1;
            };
            if (f.stopped or (raw.len == 0 and lines.index == null)) break;
            if (f.fuel == 0) return error.ExpansionTooLarge;
            f.fuel -= 1;
            if (f.html) |*html| {
                if (html.fragment.len != 0) {
                    raw = try std.mem.concat(f.d.a, u8, &.{ html.fragment, raw });
                    html.fragment = "";
                }
                if (html.definition != null) {
                    try html.definitionLine(f, raw, lines.index != null);
                    continue;
                }
                // Text from an unterminated string has already started
                // this line. Expand its suffix in the caller's frame.
                if (html.continued) {
                    try html.text(f, try f.expandLine(raw, 0, false, true), &lines, physical);
                    continue;
                }
                raw = try html.conditionalLine(f, raw) orelse continue;
            }
            if (f.html == null and lines.index != null and f.concealed(raw)) {
                var joined = Io.Writer.Allocating.init(f.d.a);
                while (true) {
                    try joined.writer.writeAll(raw[0 .. raw.len - f.escape_char.len]);
                    raw = lines.next().?;
                    if (lines.index == null or !f.concealed(raw)) break;
                }
                try joined.writer.writeAll(raw);
                raw = joined.written();
            }
            // newline advances a full page before the next request
            // reads the current page number or schedules another one.
            if (f.d.atBottom()) try f.pageStart(.input);
            const control = f.controlWidth(raw);
            if (control != 0 and f.escapeCode(raw[control..], '"')) continue;
            var rest = if (control != 0) raw[control..] else "";
            const label = takeWord(&rest);
            const cmd = if (f.html) |*html| html.resolve(label) else label;
            if (f.html) |*html| {
                if (eq(cmd, "de") or eq(cmd, "am") or eq(cmd, "ig")) {
                    if (lines.index == null) {
                        html.fragment = raw;
                    } else try html.beginDefinition(f, label, cmd, rest);
                    continue;
                }
            } else if (eq(cmd, "de") or eq(cmd, "am") or eq(cmd, "ig")) {
                const ignore = eq(cmd, "ig");
                if (!ignore and rest.len == 0) continue;
                // copyb always looks for a literal dot at the start of
                // the terminator, independent of the current .cc.
                const key = if (ignore) "" else takeWord(&rest);
                const stop = if (rest.len == 0 or f.escapeCode(rest, '"')) ".." else try std.mem.concat(f.d.a, u8, &.{ ".", takeWord(&rest) });
                var body = Io.Writer.Allocating.init(f.d.a);
                if (eq(cmd, "am")) try body.writer.writeAll(f.macros.get(key) orelse "");
                while (lines.next()) |part| {
                    if (eq(part, stop)) break;
                    if (!ignore) try body.writer.print("{s}\n", .{try f.expand(part, 0, true)});
                }
                if (!ignore) {
                    _ = f.saved.remove(key);
                    try f.macros.put(f.d.a, key, body.written());
                }
                continue;
            }
            // casetl starts the initial page before reading its fields.
            if (control == 0 or (f.before_first_page and eq(cmd, "tl") and !f.macros.contains(cmd))) try f.pageStart(.input);
            // Expand only the test before selecting a conditional branch.
            // Register increments in a skipped body must have no effect.
            if (eq(cmd, "if") or eq(cmd, "ie") or eq(cmd, "el")) {
                try f.request(raw, depth);
                continue;
            }
            const html_text = f.html != null and raw.len > 0 and control == 0;
            const copy = eq(cmd, "ds") or eq(cmd, "as");
            const expanded = try f.expandLine(raw, 0, copy, html_text);
            if (f.html != null and std.mem.findScalar(u8, expanded, '\n') != null) {
                const inserted = if (lines.index == null) expanded else try std.mem.concat(f.d.a, u8, &.{ expanded, "\n" });
                // A string expansion is still on its caller's source line.
                if (physical) source.?.line -|= 1;
                defer if (physical) {
                    source.?.line +|= 1;
                };
                try f.process(inserted, depth + 1);
            } else if (f.controlWidth(expanded) != 0) {
                if (f.html != null) {
                    var args = expanded[f.controlWidth(expanded)..];
                    const called = takeWord(&args);
                    const macro = if (f.html.?.requests.contains(called)) null else f.macros.get(called);
                    if (macro) |body| {
                        // .ds adds no newline. A trailing request reads its
                        // arguments through the next input record.
                        const tail = if (std.mem.findScalarLast(u8, body, '\n')) |i| body[i + 1 ..] else body;
                        if (f.controlWidth(tail) != 0) {
                            const next = lines.next() orelse "";
                            const end: Str = if (lines.index != null) "\n" else "";
                            const joined = try std.mem.concat(f.d.a, u8, &.{ body, next, end });
                            try f.invoke(joined, args, depth);
                            if (physical) source.?.line +|= 1;
                            continue;
                        }
                    }
                }
                try f.request(expanded, depth);
            } else if (f.html) |*html| {
                try html.text(f, expanded, &lines, physical);
            } else {
                try f.text(expanded);
                if (f.input_left > 0) {
                    f.input_left -= 1;
                    if (f.input_left == 0) try f.fire(f.input_macro);
                }
            }
        }
    }
    fn file(f: *Formatter, path: Str, depth: u8) !void {
        const saved = if (f.html) |html| html.source else null;
        if (f.html) |*html| html.source = .{ .path = if (eq(path, "-")) "stdin" else path, .depth = depth };
        defer if (saved) |source| {
            f.html.?.source = source;
        };
        const input = if (eq(path, "-")) blk: {
            var buf: [8192]u8 = undefined;
            var r = Io.File.stdin().readerStreaming(f.io, &buf);
            break :blk try r.interface.allocRemaining(f.d.a, .unlimited);
        } else try Io.Dir.cwd().readFileAlloc(f.io, path, f.d.a, .unlimited);
        if (depth == 0 and f.manuscript) {
            const ms = try @import("msmacros.zig").Manuscript.parse(f.io, f.d.a, input, f.terminal(), f.html != null);
            f.length = if (f.terminal()) 60 else 4320;
            if (f.terminal()) {
                f.d.running = ms.running;
                f.d.page_len = 60;
            }
            if (f.html) |*html| html.face = 0;
            try f.process(ms.body, depth);
        } else if (depth == 0 and f.manual) {
            if (f.html != null) {
                const page = try @import("manmacros.zig").Page.parse(f.d.a, input, false);
                try f.macros.put(f.d.a, "9", f.root);
                try f.process(page.body, depth);
            } else try formatManualPages(f.io, f.d.a, f.root, input, f.d.out, f.d.mode, false, f.d.selection);
        } else try f.process(input, depth);
        if (depth == 0) if (f.invalid_env) |id| {
            std.debug.print("troff: cannot do .ev {d}; {s}:{d}\n", .{ id, if (eq(path, "-")) "stdin" else path, f.error_line });
        };
    }
    fn finish(f: *Formatter) !void {
        // An explicit break at the bottom has already advanced to the
        // next page. A line filled by the final flush does not advance.
        if (!f.before_first_page and (!f.d.active or f.d.atBottom())) {
            try f.pageStart(.input);
            try f.d.startPage(f.style);
        }
        if (f.end_macro.len > 0) try f.fire(f.end_macro);
        try f.appendWord();
        try f.flushLine(false, true);
        if (f.d.active) try f.pageTraps(.finish);
        // A trap run during ejection may leave text unbroken. The first
        // eject carries it to the next page, where the header can add to
        // it. Like done1, the final eject does not start another text line.
        if (f.line.items.len != 0 or f.word.items.len != 0) {
            try f.d.pageEnd(false);
            f.trap_floor = -1;
            try f.pageStart(.input);
            try f.appendWord();
            try f.flushLine(false, true);
            if (f.d.active) try f.pageTraps(.finish);
        }
        try f.d.pageEnd(true);
    }
};
// tbl executes its diversion macros in column order in a single nroff
// environment. Keep strings, registers and tab stops between cells.
pub const TableBlocks = struct {
    formatter: Formatter,
    indent: i64 = 5,
    adjust: Adjust = .left,

    pub fn init(io: Io, a: Allocator, root: Str, out: *Io.Writer, length: usize) !TableBlocks {
        var f = Formatter{ .io = io, .root = root, .d = .{ .a = a, .out = out, .mode = .terminal } };
        try f.init();
        try f.strings.put(a, "9", root);
        (try f.number("PD")).value = 1;
        for (&f.tabs, 1..) |*tab, i| tab.* = @intCast(i * 5);
        f.d.page_len = 1000000;
        f.length = @intCast(length);
        return .{ .formatter = f };
    }

    pub fn render(blocks: *TableBlocks, input: Str, width: usize, fill: bool) !void {
        const f = &blocks.formatter;
        const page = try @import("manmacros.zig").Page.parseTableBlock(f.d.a, input);
        // tg.c invokes macro 35 to restore the manual's settings, then
        // sets the block's line length and clears the indentation.
        f.d.y = 0;
        f.prior_length = f.length;
        f.length = @intCast(width);
        f.table_block = true;
        f.prior_indent = blocks.indent;
        f.adjust = blocks.adjust;
        f.indent = 0;
        f.fill = fill;
        f.no_space = false;
        try f.process(page.body, 0);
        try f.appendWord();
        try f.flush(false);
    }
};

fn processTables(f: *Formatter, page: @import("manmacros.zig").Page) !void {
    for (page.tables.items) |table| {
        try f.process(table.before, 0);
        try f.appendWord();
        try f.flush(false);

        // Block diversions run in the current roff environment. Save
        // page geometry and the settings restored by tbl's macro 35.
        var blocks = TableBlocks{ .formatter = f.*, .indent = f.indent, .adjust = f.adjust };
        blocks.formatter.line = .empty;
        blocks.formatter.word = .empty;
        blocks.formatter.traps = .empty;
        blocks.formatter.d.active = false;
        const layout = try @import("tbl.zig").terminalTable(f.d.a, table.source, &blocks);
        f.regs = blocks.formatter.regs;
        f.strings = blocks.formatter.strings;
        f.macros = blocks.formatter.macros;
        f.saved = blocks.formatter.saved;
        f.translations = blocks.formatter.translations;
        f.fuel = blocks.formatter.fuel;
        f.hy = blocks.formatter.hy;
        f.tabs = blocks.formatter.tabs;
        f.page_char = blocks.formatter.page_char;
        f.title_length = blocks.formatter.title_length;
        f.d.offset = blocks.formatter.d.offset;
        const adjust = f.adjust;
        f.adjust = .left;
        try f.process(try @import("manmacros.zig").Page.plainText(f.d.a, layout), 0);
        f.adjust = adjust;
    }
    try f.process(page.body, 0);
}

pub fn formatManual(io: Io, a: Allocator, root: Str, input: Str, out: *Io.Writer, mode: Mode, compact: bool) !void {
    try formatManualPages(io, a, root, input, out, mode, compact, null);
}
fn formatManualPages(io: Io, a: Allocator, root: Str, input: Str, out: *Io.Writer, mode: Mode, compact: bool, selection: ?*PageList) !void {
    const terminal = mode == .terminal;
    // Resolve the installation root before measuring manual labels and tabs.
    const source = if (terminal and std.mem.find(u8, input, "\\*9") != null)
        try std.mem.replaceOwned(u8, a, input, "\\*9", root)
    else
        input;
    const Page = @import("manmacros.zig").Page;
    const page = if (terminal and compact) try Page.parseWithTables(a, source) else try Page.parse(a, source, terminal or mode == .ascii);
    var body = Io.Writer.Allocating.init(a);
    var f = Formatter{ .io = io, .root = root, .d = .{ .a = a, .out = if (terminal) &body.writer else out, .mode = mode, .selection = if (terminal) null else selection } };
    try f.init();
    try f.strings.put(a, "9", root);
    if (mode == .device) {
        f.manual_title = page.device_title;
        const macro = try std.fs.path.join(a, &.{ root, "tmac", "tmac.an" });
        const definitions = Io.Dir.cwd().readFileAlloc(io, macro, a, .limited(1024 * 1024)) catch "";
        var lines = std.mem.splitScalar(u8, definitions, '\n');
        while (lines.next()) |line| {
            if (!starts(line, ".fp ")) break;
            try f.request(line, 0);
        }
    }
    if (terminal) {
        f.manual_pages = !compact;
        if (page.preamble) f.manual_left = 52;
        for (&f.tabs, 1..) |*tab, i| tab.* = @intCast(i * 5);
        f.d.offset = 5;
        f.d.page_len = 1000000;
    }
    try processTables(&f, page);
    if (terminal) {
        try f.appendWord();
        // Reaching the bottom trap during the final flush suppresses a
        // new header. An earlier explicit break has already started it.
        const already_flushed = f.line.items.len == 0;
        try f.flush(false);
        try page.decorate(io, a, body.written(), compact, already_flushed, out, selection);
    } else try f.finish();
}
pub fn run(io: Io, alloc: Allocator, env: *const std.process.Environ.Map, argv: []const [:0]const u8, out: *Io.Writer, nroff: bool) !u8 {
    return render(io, alloc, env, argv, out, nroff, null);
}
pub fn render(io: Io, alloc: Allocator, env: *const std.process.Environ.Map, argv: []const [:0]const u8, out: *Io.Writer, nroff: bool, raster: ?*Raster) !u8 {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var f = Formatter{ .io = io, .root = env.get("PLAN9") orelse try std.fs.path.resolve(a, &.{ try std.process.executableDirPathAlloc(io, a), ".." }), .d = .{ .a = a, .out = out, .raster = raster, .mode = if (nroff) .terminal else .device } };
    var selection: PageList = undefined;
    var args = argv;
    var packages: std.ArrayList(Str) = .empty;
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        const arg = args[0];
        args = args[1..];
        if (eq(arg, "--")) break;
        switch (arg[1]) {
            'N' => f.d.mode = .terminal,
            'a' => if (f.d.mode != .terminal) {
                f.d.mode = .ascii;
            },
            'T' => if (!eq(arg[2..], "utf")) return error.UnsupportedDevice,
            'r' => {
                if (arg.len < 4) return error.Usage;
                (try f.number(arg[2..3])).value = f.value(arg[3..], 'u');
            },
            'm' => if (starts(arg[2..], "an")) {
                f.manual = true;
            } else if (eq(arg[2..], "s")) {
                f.manuscript = true;
            } else try packages.append(a, try std.fmt.allocPrint(a, "{s}/tmac/tmac.{s}", .{ f.root, arg[2..] })),
            'o' => if (arg.len > 2) {
                selection = PageList.parse(arg[2..]) catch {
                    std.debug.print("troff: too many page numbers; stdin:1\n", .{});
                    return 253;
                };
                f.d.selection = &selection;
            },
            'n' => f.d.page = try std.fmt.parseInt(i64, arg[2..], 10),
            else => return error.Usage,
        }
    }
    return renderFiles(&f, packages.items, args) catch |err| if (err == error.PageListComplete) 0 else err;
}
fn renderFiles(f: *Formatter, packages: []const Str, args: []const [:0]const u8) !u8 {
    if (!f.manual) try f.init();
    for (packages) |path| try f.file(path, 0);
    if (args.len == 0) try f.file("-", 0) else for (args) |path| {
        try f.file(path, 0);
    }
    if (!f.manual) try f.finish();
    return if (f.invalid_env != null) 32 else 0;
}
test "terminal formatter macro arguments, register expansion and paragraph spacing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out = Io.Writer.Allocating.init(a);
    var f = Formatter{ .io = std.testing.io, .root = ".", .d = .{ .a = a, .out = &out.writer, .mode = .terminal } };
    try f.init();
    try f.process(".pl 5\n.de XX\nHello \\\\$1.\n..\n.XX reader\n.nr X 4\nValue \\nX\n.sp\nEnd\n", 0);
    try f.finish();
    try std.testing.expectEqualStrings("Hello reader.  Value 4\n\nEnd\n\n\n", out.written());
}

pub fn htmlRun(io: Io, alloc: Allocator, env: *const std.process.Environ.Map, program: Str, argv: []const [:0]const u8, out: *Io.Writer) !u8 {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var f = Formatter{ .io = io, .root = env.get("PLAN9") orelse try std.fs.path.resolve(a, &.{ try std.process.executableDirPathAlloc(io, a), ".." }), .d = .{ .a = a, .out = out, .mode = .ascii }, .html = .{ .a = a, .out = out, .program = program } };
    var args = argv;
    var stdin = false;
    try f.init();
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        const arg = args[0];
        args = args[1..];
        if (eq(arg, "--")) break;
        for (arg[1..], 2..) |flag, n| switch (flag) {
            'i' => stdin = true,
            'u' => f.html.?.unicode = true,
            'v' => {},
            'm', 'r' => {
                const param: Str = if (n < arg.len) arg[n..] else if (args.len != 0) blk: {
                    const v = args[0];
                    args = args[1..];
                    break :blk v;
                } else return error.Usage;
                if (flag == 'm' and starts(param, "an")) {
                    f.manual = true;
                } else if (flag == 'm' and eq(param, "s")) {
                    f.manuscript = true;
                } else if (flag == 'm') try f.file(try std.fmt.allocPrint(a, "{s}/tmac/tmac.{s}", .{ f.root, param }), 0) else if (param.len > 0) (try f.number(param[0..1])).value = f.value(param[1..], 'u');
                break;
            },
            else => return error.Usage,
        };
    }
    for (args) |path| try f.file(path, 0);
    if (args.len == 0 or stdin) try f.file("-", 0);
    if (f.html.?.failed) return 1;
    try f.html.?.finishDefinition(&f, true);
    f.html.?.fragment = "";
    f.html.?.skip_depth = 0;
    f.html.?.skip_next = false;
    f.stopped = false;
    f.html.?.dot = ".";
    f.html.?.at_eof = true;
    f.html.?.continued = false;
    if (f.macros.get("eof")) |body| try f.invoke(body, "", 0);
    if (f.html.?.failed) return 1;
    try f.html.?.finishDefinition(&f, true);
    try f.html.?.close();
    try f.html.?.closeBlocks(0);
    try out.writeByte(10);
    return 0;
}

test "HTML renderer shares roff strings and escapes Unicode" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var w = Io.Writer.Allocating.init(a);
    var f = Formatter{ .io = std.testing.io, .root = ".", .d = .{ .a = a, .out = &w.writer, .mode = .ascii }, .html = .{ .a = a, .out = &w.writer } };
    try f.init();
    try f.process(".ds X café\n\\*X & test\n", 0);
    try std.testing.expect(std.mem.find(u8, w.written(), "caf&eacute; &amp; test") != null);
}
