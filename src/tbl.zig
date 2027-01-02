const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Str = []const u8;
// Register order and roff requests emitted by Plan 9 tbl.

const regs = [_]Str{ "40", "41", "42", "43", "44", "45", "46", "47", "48", "49", "50", "51", "52", "53", "54", "55", "56", "57", "58", "59", "60", "61", "62", "63", "64", "65", "66", "67", "68", "69", "70", "71", "72", "73", "74", "75", "76", "77", "78", "79", "80", "81", "82", "83", "84", "85", "86", "87", "88", "89", "90", "91", "92", "93", "94", "95", "96", "97", "4q", "4r", "4s", "4t", "4u", "4v", "4w", "4x", "4y", "4z", "4;", "4.", "4a", "4b", "4c", "4d", "4e", "4f", "4g", "4h", "4i", "4j", "4k", "4l", "4m", "4n", "4o", "4p", "5a", "5b", "5c", "5d", "5e", "5f", "5g", "5h", "5i", "5j", "5k", "5l", "5m", "5n", "5o", "5p", "5q", "5r", "5s", "5t", "5u", "5v", "5w", "5x" };
const prologue =
    \\.if \n+(b.=1 .nr d. \n(.c-\n(c.-1
    \\.de 35
    \\.ps \n(.s
    \\.vs \n(.vu
    \\.in \n(.iu
    \\.if \n(.u .fi
    \\.if \n(.j .ad
    \\.if \n(.j=0 .na
    \\..
    \\.nf
    \\.nr #~ 0
    \\.if \n(.T .if n .nr #~ 0.6n
    \\.ds #d .d
    \\.if \(ts\n(.z\(ts\(ts .ds #d nl
    \\.fc
    \\.nr 33 \n(.s
    \\
;
const tailMacro =
    \\.eo
    \\.de T#
    \\.nr 35 1m
    \\.ds #d .d
    \\.if \(ts\n(.z\(ts\(ts .ds #d nl
    \\.mk ##
    \\.nr ## -1v
    \\.ls 1
    \\
;
fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}
fn starts(a: Str, b: Str) bool {
    return std.mem.startsWith(u8, a, b);
}
fn any(s: Str, c: u8) bool {
    return std.mem.findScalar(u8, s, c) != null;
}
fn splitPoint(s: Str, delim: Str) ?usize {
    if (std.mem.findLast(u8, s, "\\&")) |i| return i;
    var pos: ?usize = null;
    var decimal: ?usize = null;
    var inside = false;
    for (s, 0..) |c, i| {
        if (delim.len == 2 and c == delim[@intFromBool(inside)]) {
            inside = !inside;
            continue;
        }
        if (inside) continue;
        if (std.ascii.isDigit(c)) pos = i + 1;
        if (c == '.' and ((i > 0 and std.ascii.isDigit(s[i - 1])) or (i + 1 < s.len and std.ascii.isDigit(s[i + 1])))) decimal = i;
    }
    return decimal orelse pos;
}
const Format = struct { zero_width: bool = false, half_up: bool = false, size: Str = "", leading: Str = "", alignment: u8 = 0, minimum: Str = "", even: bool = false, kind: u8 = 'l', font: Str = "", gap: ?usize = null, bar: u8 = 0 };
const diversions = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWYXZ0123456789";
const untext = ".35\n.nf\n.ll \\n(34u\n";
const Cell = struct {
    block: u8 = 0,
    continued: bool = false,
    top: bool = false,
    reserve: u8 = 0,
    fmt: Format,
    text: Str,
    after: ?Str = null,
    // In t8.c the left half of a split number uses the centering flag
    // left by the preceding field. Only a used right half updates the
    // flag before restoring vertical position.
    fn spanCenter(cell: Cell, col: Column, centered: *bool) bool {
        const previous = centered.*;
        const split = cell.after != null;
        const used = if (split) col.right_used else col.used;
        if (used and cell.fmt.kind != 's' and cell.stroke() == 0) centered.* = cell.fmt.alignment == 0;
        return if (split and col.left_used) previous else centered.*;
    }
    fn offset(cell: Cell, out: *Io.Writer, index: usize, opening: bool, centered: bool) !void {
        if (!cell.continued) return;
        const name: u8 = 'a' + @as(u8, @intCast(index));
        try out.print("\\v'{s}(\\n(\\*(#du-\\n(^{c}u", .{ if (opening) @as(Str, "-") else "", name });
        if (centered) try out.print("-((\\n(#-u-\\n(^{c}u)/2u)", .{name});
        try out.writeByte('\'');
    }
    fn stroke(cell: Cell) u8 {
        if (any("_-=", cell.fmt.kind)) return if (cell.fmt.kind == '=') @as(u8, '=') else '_';
        if (cell.block != 0) return 0;
        const value = if (starts(cell.text, "\\")) cell.text[1..] else cell.text;
        return if (value.len == 1 and any("_=", value[0])) value[0] else 0;
    }
    fn decorated(cell: Cell, out: *Io.Writer, part: Str, measuring: bool) !void {
        if (part.len == 0) return;
        if (cell.fmt.font.len > 0) {
            try out.writeAll("\\f");
            if (cell.fmt.font.len > 1) try out.writeByte('(');
            try out.writeAll(cell.fmt.font);
        }
        if (cell.fmt.size.len != 0) try out.print("\\s{s}", .{cell.fmt.size});
        try out.writeAll(part);
        if (cell.fmt.font.len > 0) try out.writeAll(if (measuring) "\\fP" else "\\f\\n(31");
        if (cell.fmt.size.len != 0) try out.writeAll("\\s0");
    }
    fn measure(cell: Cell, t: *const Table, part: Str, reg: Str) !void {
        if (part.len == 0) return;
        const out = t.out;
        try out.print(".nr 38 \\w{c}", .{t.field_char});
        // tbl measures the right half of a numeric field as plain text.
        if (eq(reg, "32")) try out.writeAll(part) else try cell.decorated(out, part, true);
        try out.print("{c}\n.if \\n({s}<\\n(38 .nr {s} \\n(38\n", .{ t.field_char, reg, reg });
    }
    fn field(cell: Cell, t: *const Table, part: Str, justify: u8) !void {
        const out = t.out;
        try out.writeByte(t.field_char);
        if (justify != 'l') try out.writeByte(t.pad_char);
        const raise = cell.fmt.half_up and !cell.top and !t.whole_lines;
        if (raise) try out.writeAll("\\u");
        try cell.decorated(out, part, false);
        if (raise) try out.writeAll("\\d");
        if (justify != 'r') try out.writeByte(t.pad_char);
        try out.writeByte(t.field_char);
    }
};
const Vertical = struct { start: usize, col: usize, width: u8 };
const Row = struct {
    form: []const Format = &.{},
    mark: u8 = 0,
    ends: std.ArrayList(Vertical) = .empty,
    cells: []Cell = &.{},
    raw: Str = "",
    fn stroke(row: Row, i: usize) u8 {
        if (row.fullRule()) return row.raw[0];
        if (i >= row.cells.len) return 0;
        var j = i;
        while (j > 0 and row.cells[j].fmt.kind == 's') j -= 1;
        return row.cells[j].stroke();
    }
    fn midbar(row: Row, col: usize) u8 {
        const here = row.stroke(col);
        return if (here == 0 and col > 0) row.stroke(col - 1) else here;
    }
    fn isRule(row: Row) bool {
        return row.fullRule() or row.rulesOnly();
    }
    fn fullRule(row: Row) bool {
        return eq(row.raw, "_") or eq(row.raw, "=") or eq(row.raw, "^");
    }
    fn rulesOnly(row: Row) bool {
        var found = false;
        for (row.cells, 0..) |cell, i| {
            if (i < row.form.len and row.form[i].kind == '^') continue;
            if (cell.stroke() != 0) {
                found = true;
            } else if (cell.text.len != 0 or cell.after != null or cell.block != 0) return false;
        }
        return found;
    }
    fn continues(row: Row, i: usize) bool {
        return i + 1 < row.cells.len and row.cells[i + 1].fmt.kind == 's';
    }
    fn spanStart(row: Row, end: usize) ?usize {
        if (row.cells.len == 0 or row.cells[end].fmt.kind != 's' or row.continues(end)) return null;
        var start = end;
        while (start > 0 and row.cells[start].fmt.kind == 's') start -= 1;
        return start;
    }
};
const Column = struct { minimum: Str = "", even: bool = false, left: Str, mid: Str, right: Str, used: bool = false, left_used: bool = false, right_used: bool = false, doubled: bool = false, bar: u8 = 0, gap: usize = 0, gap_set: bool = false };
const Diagnostic = struct {
    file: Str,
    line: usize = 0,
    message: Str = "",
};

const Manual = *@import("troff.zig").TableBlocks;

const Table = struct {
    diagnostic: ?*Diagnostic = null,
    manual: ?Manual = null,
    fill: bool = true,
    line_length: usize = 65,
    line_spacing: usize = 1,
    spec_count: usize = 0,
    a: Allocator,
    out: *Io.Writer,
    delim: Str = "",
    field_char: u8 = 2,
    pad_char: u8 = 3,
    whole_lines: bool = false,
    linesize: Str = "",
    doublebox: bool = false,
    right_rule: bool = false,
    stride: usize = 0,
    original_columns: usize = 0,
    box: bool = false,
    all: bool = false,
    center: bool = false,
    expand: bool = false,
    tab: u8 = '\t',
    formats: std.ArrayList([]Format) = .empty,
    rows: std.ArrayList(Row) = .empty,
    cols: []Column = &.{},
    rules: usize = 0,
    blocks: usize = 0,
    // gettbl keeps completed fields in a 2000-byte area. Before the
    // next data row it starts a new one if fewer than 300 bytes remain.
    stored_bytes: usize = 0,
    fn fail(t: *Table, message: Str) error{BadFormat} {
        if (t.diagnostic) |d| d.message = message;
        return error.BadFormat;
    }
    fn options(t: *Table, s: Str) !Str {
        var rest = s;
        while (rest.len != 0) {
            if (rest[0] == ';') return rest[1..];
            if (!std.ascii.isAlphabetic(rest[0])) {
                rest = rest[1..];
                continue;
            }
            const name = for ([_]Str{ "expand", "center", "box", "allbox", "doublebox", "frame", "doubleframe", "tab", "linesize", "delim" }) |option| {
                if (rest.len < option.len) continue;
                const candidate = rest[0..option.len];
                if (!std.ascii.eqlIgnoreCase(candidate, option)) continue;
                if (!eq(candidate, option)) for (candidate) |c| {
                    if (!std.ascii.isUpper(c)) return t.fail("Illegal option");
                };
                break option;
            } else return t.fail("Illegal option");
            rest = rest[name.len..];
            if (rest.len > 0 and std.ascii.isAlphabetic(rest[0])) return t.fail("Misspelled global option");
            rest = std.mem.trimStart(u8, rest, " ");
            var arg: Str = "";
            if (starts(rest, "(")) {
                const stop = std.mem.findScalar(u8, rest, ')') orelse return t.fail("Illegal option");
                arg = rest[1..stop];
                rest = rest[stop + 1 ..];
            }
            if (eq(name, "center")) t.center = true;
            if (eq(name, "expand")) t.expand = true;
            if (eq(name, "allbox")) t.all = true;
            if (eq(name, "doublebox") or eq(name, "doubleframe")) t.doublebox = true;
            if (eq(name, "box") or eq(name, "frame") or t.all or t.doublebox) t.box = true;
            if (eq(name, "tab")) t.tab = if (arg.len != 0) arg[0] else 1;
            if (eq(name, "delim")) t.delim = arg;
            if (eq(name, "linesize")) {
                t.linesize = arg;
                if (t.manual == null) try t.out.print(".nr 33 {s}\n", .{arg});
            }
        }
        return t.fail("Illegal option");
    }
    // findcol reserves spare registers for later format lines, including
    // a final rule. Widen earlier formats and already parsed data rows.
    fn addColumn(t: *Table) !void {
        const n = t.cols.len;
        if (n >= t.stride) return t.fail("too many columns in table");
        t.cols = try t.a.realloc(t.cols, n + 1);
        t.cols[n] = .{ .left = regs[n], .mid = regs[t.stride + n], .right = regs[2 * t.stride + n] };
        for (t.formats.items) |*f| {
            f.* = try t.a.realloc(f.*, n + 1);
            f.*[n] = .{};
        }
        for (t.rows.items) |*row| {
            if (row.cells.len == 0) continue;
            row.cells = try t.a.realloc(row.cells, n + 1);
            row.cells[n] = .{ .fmt = .{}, .text = "" };
        }
    }
    // findcol looks ahead only to the first top-level separator. The
    // first line may come after a separate global option line, bypassing
    // getcomm's smaller input buffer.
    fn findColumns(t: *Table, text: Str) !usize {
        var count: usize = 0;
        var paren = false;
        for (text, 0..) |c, i| {
            // Count letters even inside a modifier, as findcol does
            // when allocating the three banks of column registers.
            if (any("lrcnas-_=", std.ascii.toLower(c))) count += 1;
            if (c == ')') paren = false;
            if (paren) continue;
            if (c == '.' or c == ',') break;
            if (c == '(') paren = true else if (i >= 200) return t.fail("too long spec line");
        }
        return count;
    }

    // Return the position of the separator after consuming modifiers.
    // Widths and font names can themselves contain commas and periods.
    fn format(t: *Table, s: Str) !usize {
        var cols: std.ArrayList(Format) = .empty;
        var bar: u8 = 0;
        var i: usize = 0;
        while (i < s.len) : (i += 1) {
            const c = std.ascii.toLower(s[i]);
            if (any("lrcnas^_-=", c)) {
                if (cols.items.len >= t.stride) return t.fail("too many columns in table");
                if (c == 's') {
                    if (cols.items.len == 0) return t.fail("first column can not be S-type");
                    const prev = &cols.items[cols.items.len - 1];
                    if (any("na", prev.kind)) {
                        if (t.manual == null) try t.out.print(".tm warning: can't span {c}-type cols, changed to {c}\n", .{ prev.kind, if (prev.kind == 'n') @as(u8, 'c') else 'l' });
                        prev.kind = if (prev.kind == 'n') 'c' else 'l';
                    }
                }
                if (c == '^' and t.spec_count == 0) return t.fail("first row can not contain vertical span");
                try cols.append(t.a, .{ .kind = if (c == '_') '-' else c, .bar = bar });
                bar = 0;
                continue;
            }
            if (c == '|') {
                bar +|= 1;
                continue;
            }
            if (c == '.' or c == ',') break;
            if (c == ' ' or c == t.tab) continue;
            if (!any("tdbiefzupvw0123456789", c)) {
                if (cols.items.len == 0) return t.fail(try std.fmt.allocPrint(t.a, "bad table specification character {c}", .{s[i]}));
                if (t.diagnostic) |d| {
                    const q: u8 = if (c == '\'') '"' else '\'';
                    std.debug.print("\n{s}:{d}: warning: unrecognized column modifier character {c}{c}{c}\n", .{ d.file, d.line, q, s[i], q });
                }
                continue;
            }
            if (cols.items.len == 0) continue;
            const f = &cols.items[cols.items.len - 1];
            if (c == 't' or c == 'd') f.alignment = c;
            if (c == 'e') f.even = true;
            if (c == 'z') f.zero_width = true;
            if (c == 'u') f.half_up = true;
            if (c == 'p' or c == 'v') {
                const start = i + 1;
                if (start < s.len and any("+-", s[start])) i += 1;
                while (i + 1 < s.len and std.ascii.isDigit(s[i + 1])) i += 1;
                const val = s[start .. i + 1];
                if (val.len > 4) return t.fail(if (c == 'p') "point size too large" else "vertical spacing value too large");
                if (c == 'p' and @import("strtol.zig").atoi(val) > 36) return t.fail("point size unreasonable");
                if (c == 'p') f.size = val else f.leading = val;
                continue;
            }
            if (c == 'w') {
                const start = i + 1;
                if (start < s.len and s[start] == '(') {
                    const end = std.mem.findScalar(u8, s[start..], ')') orelse return t.fail("column width too long");
                    f.minimum = s[start + 1 .. start + end];
                    i = start + end;
                } else {
                    while (i + 1 < s.len and std.ascii.isDigit(s[i + 1])) i += 1;
                    f.minimum = s[start .. i + 1];
                }
                if (f.minimum.len > 10) return t.fail("column width too long");
                continue;
            }
            if (c == 'b' or c == 'i') f.font = if (c == 'b') "3" else "2";
            if (c == 'f') {
                const paren = i + 1 < s.len and s[i + 1] == '(';
                if (paren) i += 1;
                const start = i + 1;
                while (i + 1 < s.len and i + 1 - start < 2) {
                    const ch = s[i + 1];
                    if (ch == '|' or (paren and ch == ')')) break;
                    if (!paren and (ch == ' ' or ch == t.tab)) break;
                    i += 1;
                    if (std.ascii.isDigit(ch)) break;
                }
                f.font = s[start .. i + 1];
                if (paren) {
                    if (i + 1 >= s.len or s[i + 1] != ')') return t.fail("Nonterminated font name");
                    i += 1;
                }
                continue;
            }
            if (std.ascii.isDigit(c)) {
                const begin = i;
                while (i + 1 < s.len and std.ascii.isDigit(s[i + 1])) i += 1;
                f.gap = @max(f.gap orelse 0, try std.fmt.parseInt(u16, s[begin .. i + 1], 10));
            }
        }
        if (cols.items.len == 0) {
            if (t.spec_count == 0) return t.fail("no specification");
            return i;
        }
        t.spec_count += 1;
        if (t.spec_count >= 44) return t.fail("too many lines in specification");
        // A final vertical rule has its own zero-width column. findcol
        // already reserves the extra register in each bank for it.
        const fields = cols.items.len;
        if (bar > 0) {
            if (fields >= t.cols.len) t.right_rule = true;
            try cols.append(t.a, .{ .bar = bar });
        }
        if (t.cols.len == 0) {
            const q = t.stride;
            if (q * 3 > regs.len) return t.fail("Too many columns for registers");
            t.cols = try t.a.alloc(Column, cols.items.len);
            for (t.cols, 0..) |*col, j| col.* = .{ .left = regs[j], .mid = regs[q + j], .right = regs[2 * q + j] };
        }
        while (cols.items.len > t.cols.len) try t.addColumn();
        // readspec initializes unspecified trailing columns as left aligned.
        while (cols.items.len < t.cols.len) try cols.append(t.a, .{});
        for (t.cols, cols.items) |*col, f| {
            if (f.minimum.len != 0) col.minimum = f.minimum;
            col.even = col.even or f.even;
            if (f.gap) |gap| {
                col.gap = @max(col.gap, gap);
                col.gap_set = true;
            }
            col.bar = @max(col.bar, f.bar);
        }
        try t.formats.append(t.a, try cols.toOwnedSlice(t.a));
        return i;
    }
    fn finishSpec(t: *Table) !void {
        // readspec resolves default spacing at each dot. A later .T&
        // can increase that spacing but cannot shrink it.
        for (t.cols, 0..) |*col, i| {
            if (!col.gap_set) col.gap = if (i + 1 == t.cols.len) 2 else 3;
            col.gap_set = true;
        }
        if (t.original_columns == 0) t.original_columns = t.cols.len;
        if (t.cols.len > t.original_columns + 2) {
            if (t.diagnostic) |d| d.line += 1;
            return t.fail("tried to widen table in T&, not allowed");
        }
    }
    fn currentForm(t: *Table, index: usize) []const Format {
        if (t.formats.items.len == 0) return &.{};
        return t.formats.items[@min(index, t.formats.items.len - 1)];
    }
    fn insertRule(t: *Table, form: []const Format) !bool {
        const kind = form[0].kind;
        var mixed = false;
        for (form) |entry| {
            if (!any("-=^", entry.kind)) return false;
            mixed = mixed or entry.kind != kind;
        }
        if (mixed) {
            // Mixed strokes or spans need individual cells for permute.
            const cells = try t.a.alloc(Cell, form.len);
            for (cells, form) |*cell, fmt| cell.* = .{ .fmt = fmt, .text = "" };
            try t.rows.append(t.a, .{ .form = form, .cells = cells });
        } else {
            // oneh records a uniform span as a nonprinting full row.
            const raw: Str = switch (kind) {
                '=' => "=",
                '^' => "^",
                else => "_",
            };
            try t.rows.append(t.a, .{ .form = form, .raw = raw });
            t.rules += 1;
        }
        return true;
    }
    fn add(t: *Table, s: Str, index: *usize, input: *Input) !void {
        if (s.len > 0 and s[0] == '.' and (s.len == 1 or !std.ascii.isDigit(s[1]))) {
            t.stored_bytes += s.len + 1;
            try t.rows.append(t.a, .{ .raw = s, .form = t.currentForm(index.*) });
            return;
        }
        if (t.formats.items.len == 0) return error.BadFormat;
        // t5.c inserts at most one no-data format before consuming the
        // input line. A final rule repeats with default left-aligned data.
        if (index.* < t.formats.items.len and try t.insertRule(t.formats.items[index.*])) index.* += 1;
        const formats = if (index.* < t.formats.items.len) t.formats.items[index.*] else blk: {
            const plain = try t.a.alloc(Format, t.cols.len);
            @memset(plain, .{});
            break :blk plain;
        };
        if (eq(s, "_") or eq(s, "=")) {
            t.rules += 1;
            try t.rows.append(t.a, .{ .raw = s, .form = formats });
            return;
        }
        index.* = @min(index.* + 1, t.formats.items.len - 1);
        const cells = try t.a.alloc(Cell, t.cols.len);
        var parts = std.mem.splitScalar(u8, s, t.tab);
        var stored: usize = 0;
        for (cells, formats, 0..) |*cell, f, i| {
            const field = if (f.kind == 's') null else parts.next();
            const part = field orelse "";
            cell.* = .{ .text = part, .fmt = f };
            // gettbl compares the entire unconsumed row with T{ before
            // splitting off a field. Even a trailing tab makes it literal.
            if (parts.index == null and eq(part, "T{")) {
                if (t.blocks == diversions.len) return error.TooManyBlocks;
                cell.block = diversions[t.blocks];
                t.blocks += 1;
                if (t.diagnostic) |d| d.line = input.line + 1;
                if (t.manual == null) {
                    var span: usize = 1;
                    while (i + span < formats.len and formats[i + span].kind == 's') span += 1;
                    try t.startCapture(cell.*, i, span);
                }
                const start = input.lines.index orelse return error.UnclosedBlock;
                while (try input.next(.table)) |body| {
                    if (input.lines.index == null) return error.UnclosedBlock;
                    if (t.manual == null and body.len >= 4096) {
                        if (t.diagnostic) |d| d.line = input.line + 1;
                        return error.InputBufferTooSmall;
                    }
                    if (eq(body, "T}") or (body.len >= 3 and starts(body, "T}") and body[2] == t.tab)) {
                        // Manual text is rendered later from a single buffer.
                        // The command has already streamed each line into the
                        // diversion, which may cross file boundaries.
                        if (t.manual != null) {
                            const end = input.lines.index.? - 1 - body.len;
                            cell.text = input.lines.buffer[start..end];
                        }
                        parts = std.mem.splitScalar(u8, if (body.len > 2) body[3..] else "", t.tab);
                        break;
                    }
                    if (t.manual == null) try t.out.print("{s}\n", .{body});
                } else return error.UnclosedBlock;
                if (t.manual == null) try t.endCapture(cell.*);
                continue;
            }
            // t5.c leaves rcol null for missing trailing fields. A
            // present, empty alphabetic field still has a right half.
            if (field == null) continue;
            stored += part.len + 1;
            if (f.kind == 'n' or f.kind == 'a') {
                const cut = if (f.kind == 'a') @as(?usize, 0) else splitPoint(part, t.delim);
                if (cut) |pos| {
                    cell.text = part[0..pos];
                    cell.after = part[pos..];
                }
            }
        }
        t.stored_bytes += stored + parts.rest().len;
        if (t.stored_bytes > 1700 or t.rows.items.len >= 250) t.stored_bytes = 0;
        try t.rows.append(t.a, .{ .cells = cells, .form = formats });
    }
    // tbl moves a vertically spanning value to the final row, retaining
    // its original format and the row marks needed to position the value.
    fn spans(t: *Table) !void {
        for (0..t.cols.len) |j| {
            var previous: ?usize = null;
            var i: usize = 0;
            while (i < t.rows.items.len) : (i += 1) {
                if (t.rows.items[i].cells.len == 0) continue;
                const cell = t.rows.items[i].cells[j];
                if (cell.fmt.kind != '^' and !eq(cell.text, "\\^")) {
                    previous = i;
                    continue;
                }
                const start = previous orelse return error.BadFormat;
                var end = i;
                while (end + 1 < t.rows.items.len) {
                    const next = t.rows.items[end + 1];
                    if (next.cells.len == 0) break;
                    if (next.cells[j].fmt.kind != '^' and !eq(next.cells[j].text, "\\^")) break;
                    end += 1;
                }
                const value = t.rows.items[start].cells[j];
                for (t.rows.items[start .. end + 1], start..) |row, k| {
                    if (row.cells.len == 0) continue;
                    var dst = &row.cells[j];
                    const position = dst.fmt;
                    dst.* = if (k == end) value else .{ .fmt = value.fmt, .text = "", .reserve = value.block };
                    dst.fmt.alignment = position.alignment;
                    dst.fmt.zero_width = position.zero_width;
                    dst.fmt.half_up = position.half_up;
                    dst.top = k == start;
                    dst.continued = k != start;
                }
                previous = end;
                i = end;
            }
            // checkuse in tb.c runs after permuting spans. The final
            // row's format decides whether each numeric half is used.
            const col = &t.cols[j];
            for (t.rows.items) |row| {
                if (row.cells.len == 0 or j >= row.form.len) continue;
                const cell = row.cells[j];
                const kind = row.form[j].kind;
                if (any("_-=", kind)) continue;
                const real = cell.text.len != 0 or cell.block != 0 or cell.top;
                if (any("na", kind)) {
                    if (cell.after) |after| {
                        col.left_used = col.left_used or real;
                        col.right_used = col.right_used or after.len != 0;
                        if (after.len != 0) continue;
                    }
                }
                col.used = col.used or real;
            }
        }
    }

    // In tg.c the diversion restores the surrounding fill mode and
    // uses the larger of its line length and the ordinary column width.
    fn fillBlocks(t: *Table) !void {
        const width = @import("manmacros.zig").terminalWidth;
        const blocks = t.manual.?;
        var body = Io.Writer.Allocating.init(t.a);
        const saved = blocks.formatter.d.out;
        blocks.formatter.d.out = &body.writer;
        defer blocks.formatter.d.out = saved;
        for (t.cols, 0..) |col, i| {
            var minimum: usize = 0;
            for (t.rows.items) |row| {
                if (row.cells.len == 0 or row.continues(i)) continue;
                const cell = row.cells[i];
                if (cell.block == 0 and !cell.fmt.zero_width)
                    minimum = @max(minimum, width(cell.text) + width(cell.after orelse ""));
            }
            for (t.rows.items) |row| {
                if (row.cells.len == 0) continue;
                const cell = &row.cells[i];
                if (cell.block == 0) continue;
                var last = i;
                while (row.continues(last)) last += 1;
                // nroff rounds to the nearest column, with ties down.
                const automatic = (t.line_length * (last - i + 1) + t.cols.len / 2) / (t.cols.len + 1);
                const specified = std.fmt.parseInt(u16, col.minimum, 10) catch automatic;
                const limit = @max(minimum, specified) -| @as(usize, if (cell.fmt.kind == 'a') 2 else 0);
                body.clearRetainingCapacity();
                try blocks.render(cell.text, limit, t.fill);
                // Protect literal backslashes from the surrounding manual pass.
                cell.text = try std.mem.replaceOwned(u8, t.a, body.written(), "\\", "\\e");
            }
        }
        t.line_spacing = @intCast(blocks.formatter.line_spacing);
    }

    fn cellWidth(cell: Cell) usize {
        const width = @import("manmacros.zig").terminalWidth;
        if (cell.block == 0) return width(cell.text);
        var lines = std.mem.splitScalar(u8, cell.text, '\n');
        var widest: usize = 0;
        while (lines.next()) |line| widest = @max(widest, width(line));
        return widest;
    }

    fn moveTo(t: *Table, from: usize, to: usize) !void {
        if (from > to) try t.out.print(".sp -{d}\n", .{from - to});
        if (from < to) try t.out.print(".sp {d}\n", .{to - from});
    }

    fn rowBottom(row: Row, columns: anytype, row_top: usize) usize {
        // tbl's #- mark starts before an allbox separator. Include any
        // taller diversion sharing this row when centering a spanned one.
        var bottom = row_top + 1;
        for (row.cells, columns) |cell, column| {
            if (cell.block == 0) continue;
            const top = if (cell.continued) column.span_top else row_top;
            bottom = @max(bottom, top + std.mem.countScalar(u8, cell.text, '\n'));
        }
        return bottom;
    }

    // tbl prints ordinary fields first. Return to the row mark before
    // drawing each diversion and resume below the tallest one.
    fn terminalBlocks(t: *Table, row: Row, columns: anytype, bottom: usize, height: usize, cursor: usize, lost_indent: *usize) !usize {
        var previous = cursor;
        var tallest = height;
        for (row.cells, 0..) |cell, i| {
            if (cell.block == 0) continue;
            previous = try t.blockStart(cell, previous, height - 1, columns[i].span_top, bottom);
            var last = i;
            while (row.continues(last)) last += 1;
            const available = columns[last].start + columns[last].size - columns[i].start;
            const gap = available -| cellWidth(cell);
            const indent = columns[i].start + switch (cell.fmt.kind) {
                'c', 'n' => gap / 2,
                'r' => gap,
                'a' => columns[i].middle,
                else => 0,
            };
            var lines = std.mem.splitScalar(u8, cell.text, '\n');
            while (lines.next()) |line| {
                if (line.len == 0 and lines.index == null) break;
                if (line.len == 0) try t.out.writeAll(".sp\n") else {
                    try t.out.writeAll("\\&");
                    try t.out.splatByteAll(' ', indent);
                    try t.out.print("{s}\n", .{line});
                }
                previous += if (line.len == 0) 1 else t.line_spacing;
            }
            tallest = @max(tallest, previous);
            // nroff rounds both .in +offset and .in -offset down at
            // half a column. Each such pair loses one column until .TE.
            // Reapply the cumulative change from the saved indent so
            // that .in can restore it even after clamping at zero.
            if (any("cn", cell.fmt.kind) and gap % 2 != 0) {
                if (lost_indent.* != 0) try t.out.writeAll(".in\n");
                lost_indent.* += 1;
                try t.out.print(".in -{d}n\n", .{lost_indent.*});
            }
        }
        try t.moveTo(previous, tallest);
        return tallest;
    }

    fn blockStart(t: *Table, cell: Cell, previous: usize, baseline: usize, top: usize, bottom: usize) !usize {
        try t.moveTo(previous, baseline);
        if (!cell.continued) return baseline;
        try t.moveTo(baseline, top);
        if (cell.fmt.alignment != 0) return top;
        const lines = std.mem.countScalar(u8, cell.text, '\n');
        const centered = top + (bottom - top - lines) / 2;
        try t.moveTo(top, centered);
        return centered;
    }

    // nroff draws the second stroke of a double rule over the first.
    fn terminalRule(out: *Io.Writer, count: usize, double: bool) !void {
        try out.splatByteAll('_', count);
        if (double) {
            try out.splatByteAll(8, count);
            try out.splatByteAll('_', count);
        }
    }

    fn terminalBorder(t: *Table, width: usize, double: bool) !void {
        try t.out.writeAll("\\&");
        try terminalRule(t.out, width, double);
        try t.out.writeByte('\n');
    }

    // allbox leaves gaps where a field continues from the preceding row.
    fn terminalSeparator(t: *Table, row: Row, columns: anytype, table_width: usize) !void {
        var pos: usize = 0;
        for (row.cells, 0..) |cell, i| {
            if (cell.continued) continue;
            const left = t.terminalBarX(columns, table_width, i);
            const right = t.terminalBarX(columns, table_width, i + 1);
            if (right == left) continue;
            if (pos == 0) try t.out.writeAll("\\&");
            try t.out.splatByteAll(' ', left - pos);
            try terminalRule(t.out, right - left, false);
            pos = right;
        }
        try t.out.writeAll(if (pos == 0) ".sp\n" else "\n");
    }

    fn terminalBarX(t: *Table, columns: anytype, table_width: usize, col: usize) usize {
        if (col == 0) return 0;
        if (col == columns.len) return table_width;
        return columns[col - 1].start + columns[col - 1].size + t.cols[col - 1].gap / 2;
    }

    // nroff can move up between fields without returning to the left
    // margin. A downward move instead starts a fresh terminal line.
    fn positionField(t: *Table, cursor: *usize, pos: *usize, target: usize) !void {
        if (cursor.* == target) return;
        if (target < cursor.* and pos.* != 0) {
            for (target..cursor.*) |_| try t.out.writeAll("\x1b7");
        } else {
            try t.out.writeByte('\n');
            try t.moveTo(cursor.* + @intFromBool(pos.* != 0), target);
            try t.out.writeAll("\\&");
            pos.* = 0;
        }
        cursor.* = target;
    }

    fn resumeRow(out: *Io.Writer, restore: *usize) !void {
        if (restore.* == 0) return;
        try out.writeByte('\n');
        if (restore.* > 1) try out.print(".sp {d}\n", .{restore.* - 1});
        try out.writeAll("\\&");
        restore.* = 0;
    }

    // nroff draws each vertical stroke upwards from the bottom line
    // and restores the baseline before starting the next stroke.
    fn terminalBars(t: *Table, columns: anytype, table_width: usize, heights: []const usize, height: usize) !void {
        if (t.rows.items.len == 0) return;
        const last = t.rows.items[t.rows.items.len - 1];
        var restore: usize = 0;
        for (last.ends.items) |line| {
            const col = line.col;
            const x = t.terminalBarX(columns, table_width, col);
            const count = height -| heights[line.start];
            if (count == 0) continue;
            for (0..line.width) |pass| {
                if (pass != 0 and count == 1) break;
                if (restore == 0) try t.out.writeAll(".sp -1\n") else if (restore > 1) try t.out.print(".sp {d}\n", .{restore - 1});
                try t.out.writeAll("\\&");
                try t.out.splatByteAll(' ', x + pass);
                try t.out.splatByteAll('|', if (count == 1) line.width else 1);
                // With a leading rule the mark is below the top frame.
                // The inner strokes stop at that rule after nroff rounds
                // the point adjustments at the double-line crossings.
                const inner = if (col == 0) pass != 0 else if (col == columns.len) pass == 0 else true;
                const shorten = t.doublebox and inner and line.start == 0 and t.rows.items[0].fullRule();
                for (1..@max(1, count - @intFromBool(shorten))) |_| try t.out.writeAll("\x08\x1b7|");
                restore = count - 1;
                try t.out.writeByte('\n');
            }
        }
        if (restore > 0) try t.out.print(".sp {d}\n", .{restore});
    }

    // For man -n, resolve the same tab stops and decimal alignment in
    // terminal columns without emitting typesetter field-control requests.
    fn terminal(t: *Table) !void {
        if (t.cols.len == 0) return error.BadFormat;
        try t.spans();
        if (t.blocks > 0) try t.fillBlocks();
        const width = @import("manmacros.zig").terminalWidth;
        const Measure = struct { size: usize = 0, left: usize = 0, right: usize = 0, start: usize = 0, span_top: usize = 0, alpha: bool = false, middle: usize = 0 };
        const columns = try t.a.alloc(Measure, t.cols.len);
        @memset(columns, .{});
        for (t.rows.items) |row| {
            for (row.cells, 0..) |cell, i| {
                if (cell.fmt.zero_width or cell.stroke() != 0) continue;
                const col = &columns[i];
                if (cell.fmt.kind == 'a') {
                    col.alpha = true;
                    if (cell.block != 0) col.right = @max(col.right, cellWidth(cell));
                }
                if (cell.after) |after| {
                    col.left = @max(col.left, width(cell.text));
                    col.right = @max(col.right, width(after));
                } else if (!row.continues(i)) {
                    col.size = @max(col.size, cellWidth(cell));
                }
            }
        }
        var widest: usize = 0;
        for (columns, t.cols, 0..) |*column, spec, end| {
            // t6.c reserves two ens for an alphabetic column and sets
            // its midpoint before applying an explicit minimum width.
            if (column.alpha and column.right >= column.size) column.size = column.right + 2;
            column.size = @max(column.size, column.left + column.right);
            column.middle = (column.size - column.left - column.right) / 2 + column.left;
            column.size = @max(column.size, std.fmt.parseInt(u16, spec.minimum, 10) catch 0);
            for (t.rows.items) |row| {
                const start = row.spanStart(end) orelse continue;
                var available = column.size;
                for (columns[start..end], t.cols[start..end]) |part, f| available += part.size + f.gap;
                if (row.cells[start].stroke() != 0) continue;
                const extra = cellWidth(row.cells[start]) -| available;
                const count = end - start;
                for (columns[start + 1 .. end + 1], 0..) |*part, offset| {
                    const added = extra / count + @as(usize, @intFromBool(offset < extra % count));
                    part.middle += added / 2;
                    part.size += added;
                }
            }
        }
        for (columns, t.cols) |column, spec| {
            if (spec.even) widest = @max(widest, column.size);
        }
        var edge: usize = @intFromBool(t.box or t.cols[0].bar != 0);
        for (columns, t.cols) |*col, spec| {
            if (spec.even) {
                if (col.size != 0) {
                    // t6.c scales the truncated percentage in device units.
                    // tab.utf uses 24 units per cell, with ties rounded down.
                    const percent = 100 * col.middle / col.size;
                    col.middle = (percent * widest * 24 / 100 + 11) / 24;
                }
                col.size = widest;
            }
            col.start = edge;
            edge += col.size + spec.gap;
        }
        const last_index = t.cols.len - 1;
        const right_edge = if (t.right_rule) columns[last_index - 1].start + columns[last_index - 1].size + t.cols[last_index - 1].gap / 2 else edge - t.cols[last_index].gap;
        const table_width = right_edge + if (t.box) t.cols[last_index].gap / 2 else 0;
        try t.markRules();
        const heights = try t.a.alloc(usize, t.rows.items.len);
        var height: usize = 0;
        var lost_indent: usize = 0;
        var saw_data = false;
        const out = t.out;
        try out.writeAll(".nf\n");
        // The final .ls setting applies again when nroff replays the
        // diversions. The T# macro uses single spacing for the bottom.
        if (t.line_spacing != 1) try out.print(".ls {d}\n", .{t.line_spacing});
        if (t.box) try t.terminalBorder(table_width, t.doublebox);
        for (t.rows.items, heights, 0..) |row, *top, idx| {
            top.* = height;
            if (row.fullRule()) {
                if (row.raw[0] == '^') continue;
                try t.terminalBorder(table_width, row.raw[0] == '=');
                height += t.line_spacing;
                continue;
            }
            if (row.raw.len != 0) {
                try out.print("{s}\n", .{row.raw});
                continue;
            }
            for (row.cells, columns) |cell, *column| {
                if (cell.top) column.span_top = height;
            }
            if (t.all and saw_data) {
                try t.terminalSeparator(row, columns, table_width);
                height += t.line_spacing;
            }
            saw_data = true;
            height += t.line_spacing;
            const baseline = height - t.line_spacing;
            const bottom = rowBottom(row, columns, top.*);
            var cursor = baseline;
            var has_blocks = false;
            var has_span = false;
            var center_span = false;
            try out.writeAll("\\&");
            var pos: usize = 0;
            var restore: usize = 0;
            var ends: []const Vertical = if (idx + 1 < t.rows.items.len) row.ends.items else &.{};
            for (row.cells, 0..) |cell, i| {
                has_span = has_span or cell.top or cell.continued;
                // A rule ending before the last row is printed inline,
                // just before the cell on its right. A multi-row stroke
                // leaves the cursor above the row until the next glyph.
                if (ends.len > 0 and ends[0].col == i) {
                    try t.positionField(&cursor, &pos, baseline);
                    const line = ends[0];
                    ends = ends[1..];
                    const x = t.terminalBarX(columns, table_width, i);
                    const count = height - heights[line.start];
                    for (0..line.width) |pass| {
                        try resumeRow(out, &restore);
                        try out.splatByteAll(' ', (x + pass) -| pos);
                        try out.writeByte('|');
                        for (1..count) |_| try out.writeAll("\x08\x1b7|");
                        restore = count - 1;
                        pos = if (restore == 0) x + pass + 1 else 0;
                    }
                }
                const opening_center = cell.spanCenter(t.cols[i], &center_span);
                if (cell.block != 0 or cell.reserve != 0) {
                    has_blocks = true;
                    continue;
                }
                const stroke = cell.stroke();
                if (stroke != 0) {
                    const short = starts(cell.text, "\\");
                    if (!short and i > 0 and row.stroke(i - 1) == stroke) continue;
                    var last = i;
                    while (last + 1 < row.cells.len and (row.continues(last) or (!short and row.cells[last + 1].stroke() == stroke))) last += 1;
                    try resumeRow(out, &restore);
                    try t.positionField(&cursor, &pos, baseline);
                    // nroff rounds each half of the gap down to a whole cell.
                    const left = if (short) columns[i].start else if (i == 0) 0 else columns[i].start - t.cols[i - 1].gap / 2;
                    const column_end = columns[last].start + columns[last].size;
                    const right = if (short) column_end else if (last + 1 == columns.len) table_width else column_end + t.cols[last].gap / 2;
                    try out.splatByteAll(' ', left -| pos);
                    try terminalRule(out, right - left, stroke == '=');
                    pos = right;
                    continue;
                }
                const spec = t.cols[i];
                if (cell.after != null and !spec.left_used and !spec.right_used) {
                    // Only the closing motion survives an unused split.
                    if (cell.continued) {
                        const top_mark = columns[i].span_top;
                        const close = if (center_span) top_mark + (bottom - top_mark) / 2 else top_mark;
                        cursor = cursor -| (baseline -| close);
                    }
                    continue;
                }
                const tail = cell.after orelse "";
                if (cell.text.len + tail.len == 0) continue;
                try resumeRow(out, &restore);
                const col = columns[i];
                if (cell.continued) {
                    const center = col.span_top + (bottom - col.span_top) / 2;
                    try t.positionField(&cursor, &pos, if (opening_center) center else col.span_top);
                    // The closing motion is relative to this second mark.
                    cursor = if (center_span) center else col.span_top;
                } else try t.positionField(&cursor, &pos, baseline);
                var last = i;
                while (last + 1 < row.cells.len and row.cells[last + 1].fmt.kind == 's') last += 1;
                const size = columns[last].start + columns[last].size - col.start;
                const text = width(cell.text);
                const pad = if (cell.after != null)
                    // An alphabetic field starts at CMID. If a numeric row
                    // also uses the left half, its empty field advances to CRIGHT.
                    if (cell.fmt.kind == 'a' and spec.left_used) size else col.middle -| text
                else switch (cell.fmt.kind) {
                    'c', 'n', 'a' => (size -| text) / 2,
                    'r' => size -| text,
                    else => 0,
                };
                if (pos > col.start + pad) {
                    try out.splatByteAll('\x08', pos - (col.start + pad));
                    pos = col.start + pad;
                }
                while (pos < col.start + pad) : (pos += 1) try out.writeByte(' ');
                try out.writeAll(cell.text);
                try out.writeAll(tail);
                pos += text + width(tail);
            }
            try out.writeByte('\n');
            if (restore > 0) try out.print(".sp {d}\n", .{restore});
            if ((has_blocks or has_span) and pos == 0 and restore == 0)
                try out.print(".rs\n.sp {d}\n", .{t.line_spacing});
            if (has_blocks) {
                height = try t.terminalBlocks(row, columns, bottom, height, cursor + t.line_spacing, &lost_indent);
            } else try t.moveTo(cursor + t.line_spacing, height);
        }
        if (t.line_spacing != 1) try out.writeAll(".ls\n");
        if (t.box and (t.rows.items.len == 0 or !t.rows.items[t.rows.items.len - 1].fullRule())) {
            try t.terminalBorder(table_width, t.doublebox);
            height += 1;
        }
        try t.terminalBars(columns, table_width, heights, height);
        if (lost_indent != 0) try out.writeAll(".in\n");
        if (t.fill) try out.writeAll(".fi\n");
    }
    fn startCapture(t: *Table, cell: Cell, i: usize, span: usize) !void {
        const out = t.out;
        if (t.blocks == 1) try out.writeAll(".nr 34 \\n(.lu\n");
        const col = t.cols[i];
        const name = cell.block;
        try out.print(".eo\n.am {s}\n.br\n.di {c}+\n.35\n", .{ col.right, name });
        if (cell.fmt.font.len > 0) try out.print(".nr 31 \\n(.f\n.ft {s}\n", .{cell.fmt.font});
        try out.writeAll(".ft \\n(.f\n");
        if (cell.fmt.size.len != 0 or cell.fmt.leading.len != 0) {
            try out.writeAll(".nr 39 \\n(.v\n");
            if (cell.fmt.size.len != 0) try out.print(".ps {s}\n", .{cell.fmt.size});
            try out.print(".vs {s}\n.if \\n(39u>\\n(.vu .sp \\n(39u-\\n(.vu\n", .{if (cell.fmt.leading.len != 0) cell.fmt.leading else "\\n(.s+2"});
        }
        if (col.minimum.len != 0) try out.print(".ll {s}n\n", .{col.minimum}) else try out.print(".ll \\n(34u*{d}u/{d}u\n", .{ span, t.cols.len + 1 });
        try out.print(".if \\n(.l<\\n({s} .ll \\n({s}u\n", .{ col.right, col.right });
        if (cell.fmt.kind == 'a') try out.writeAll(".ll -2n\n");
        try out.writeAll(".in 0\n");
    }

    fn endCapture(t: *Table, cell: Cell) !void {
        const out = t.out;
        const name = cell.block;
        if (cell.fmt.font.len > 0) try out.writeAll(".ft \\n(31\n");
        if (cell.fmt.size.len != 0) try out.writeAll(".br\n.ps\n.vs\n");
        try out.print(".br\n.di\n.nr {c}| \\n(dn\n.nr {c}- \\n(dl\n..\n.ec \\\n", .{ name, name });
    }

    fn placeBlocks(t: *Table, row: Row) !void {
        const out = t.out;
        try out.writeAll(".mk ##\n.nr 31 \\n(##\n");
        for (row.cells, 0..) |cell, i| {
            if (cell.block == 0) continue;
            const col = t.cols[i];
            var last = i;
            while (row.continues(last)) last += 1;
            try out.writeAll(".sp |\\n(##u-1v\n.nr 37 ");
            switch (cell.fmt.kind) {
                'n', 'c' => try out.print("(\\n({s}u+\\n({s}u-\\n({c}-u)/2u\n", .{ col.left, t.cols[last].right, cell.block }),
                'r' => try out.print("\\n({s}u-\\n({c}-u\n", .{ col.right, cell.block }),
                else => try out.print("\\n({s}u\n", .{if (cell.fmt.kind == 'a') col.mid else col.left}),
            }
            try out.writeAll(".in +\\n(37u\n");
            if (cell.fmt.font.len > 0) try out.print("\\f{s}", .{cell.fmt.font});
            if (cell.continued) {
                const column: u8 = 'a' + @as(u8, @intCast(i));
                try out.print(".sp |\\n(^{c}u\n", .{column});
                if (cell.fmt.alignment == 0) try out.print(".nr 38 \\n(#-u-\\n(^{c}-\\n({c}|+1v\n.if \\n(38>0 .sp \\n(38u/2u\n", .{ column, cell.block });
            }
            try out.print(".{c}+\n.in -\\n(37u\n", .{cell.block});
            if (cell.fmt.font.len > 0) try out.writeAll("\\fP");
            try out.writeAll(".mk 32\n.if \\n(32>\\n(31 .nr 31 \\n(32\n");
        }
        try out.writeAll(".sp |\\n(31u\n");
    }
    // tc.c chooses two different field control characters absent from
    // the ordinary cells. Text diversions and raw roff lines don't count.
    fn chooseFields(t: *Table) !void {
        var used: [256]bool = @splat(false);
        for (t.rows.items) |row| {
            for (row.cells) |cell| {
                if (cell.block != 0 or any("_-=", cell.fmt.kind)) continue;
                for (cell.text) |c| used[c] = true;
                for (cell.after orelse "") |c| used[c] = true;
            }
        }
        for ("\x02\x03\x05\x06\x07!%&#/?,:;<=>@`^~_{}+-*ABCDEFGHIJKMNOPQRSTUVWXYZabcdefgjkoqrstwxyz") |c| {
            if (used[c]) continue;
            t.field_char = c;
            used[c] = true;
            break;
        } else return error.NoFieldCharacters;
        for ("\x02\x03\x05\x06\x07:_~^`@;,<=>#%&!/?{}+-*ABCDEFGHIJKMNOPQRSTUVWXZabcdefgjkoqrstuwxyz") |c| {
            if (used[c]) continue;
            t.pad_char = c;
            break;
        } else return error.NoFieldCharacters;
    }

    fn widths(t: *Table) !void {
        const out = t.out;
        if (t.blocks > 0) try out.writeAll(untext);
        try t.spans();
        try t.chooseFields();
        var sep: usize = 0;
        var even = false;
        for (t.cols, 0..) |*col, i| {
            try out.print(".nr {s} 0\n", .{col.right});
            var alpha = false;
            for (t.rows.items) |row| {
                if (row.cells.len == 0 or row.continues(i)) continue;
                const cell = row.cells[i];
                if (cell.fmt.zero_width) continue;
                alpha = alpha or cell.fmt.kind == 'a';
                if (cell.block != 0 or starts(cell.text, "\\R") or any("_-=", cell.fmt.kind)) continue;
                if (cell.after) |right| {
                    if (!col.doubled) {
                        try out.writeAll(".nr 31 0\n.nr 32 0\n");
                        col.doubled = true;
                    }
                    try cell.measure(t, cell.text, "31");
                    try cell.measure(t, right, "32");
                } else try cell.measure(t, cell.text, col.right);
            }
            try out.print(".{s}\n.rm {s}\n", .{ col.right, col.right });
            if (t.blocks > 0) for (t.rows.items) |row| {
                if (row.cells.len == 0 or row.continues(i)) continue;
                const cell = row.cells[i];
                if (cell.block == 0 or cell.fmt.zero_width) continue;
                if (cell.fmt.kind == 'a') {
                    if (!col.doubled) try out.writeAll(".nr 31 0\n.nr 32 0\n");
                    col.doubled = true;
                    try out.print(".if \\n({c}->\\n(32 .nr 32 \\n({c}-\n", .{ cell.block, cell.block });
                }
                try out.print(".nr 38 \\n({c}-\n.if \\n({s}<\\n(38 .nr {s} \\n(38\n", .{ cell.block, col.right, col.right });
            };
            if (alpha) try out.print(".if \\n(32>=\\n({s} .nr {s} \\n(32u+2n\n", .{ col.right, col.right });
            if (col.doubled) try out.print(".nr {s} \\n(31\n.nr 38 \\n({s}+\\n(32\n.if \\n(38>\\n({s} .nr {s} \\n(38\n.if \\n(38<\\n({s} .nr {s} +(\\n({s}-\\n(38)/2\n", .{ col.mid, col.mid, col.right, col.right, col.right, col.mid, col.right });
            if (col.minimum.len != 0) try out.print(".nr 38 {s}n\n.if \\n({s}<\\n(38 .nr {s} \\n(38\n", .{ col.minimum, col.right, col.right });
            // tbl allocates a spanning field's excess to the continuation columns.
            for (t.rows.items) |row| {
                const start = row.spanStart(i) orelse continue;
                const cell = row.cells[start];
                if (cell.text.len == 0 or eq(cell.text, "_") or eq(cell.text, "=") or eq(cell.text, "\\^")) continue;
                if (cell.block != 0) try out.print(".nr 38 \\n({c}-", .{cell.block}) else {
                    try out.print(".nr 38 \\w{c}", .{t.field_char});
                    try cell.decorated(out, cell.text, true);
                    try out.writeByte(t.field_char);
                }
                for (t.cols[start .. i + 1], start..) |part, j| {
                    try out.print("-\\n({s}", .{part.right});
                    if (!t.expand and j < i) try out.print("-{d}n", .{part.gap});
                }
                try out.print("\n.if \\n(38>0 .nr 38 \\n(38/{d}\n.if \\n(38<0 .nr 38 0\n", .{i - start});
                for (t.cols[start + 1 .. i + 1]) |part| {
                    if (part.doubled) try out.print(".nr {s} +\\n(38/2\n", .{part.mid});
                    try out.print(".nr {s} +\\n(38\n", .{part.right});
                }
            }
            even = even or col.even;
            if (t.box or i + 1 < t.cols.len) sep += col.gap;
        }
        if (t.blocks > 0) try out.writeAll(untext);
        if (even) {
            try out.writeAll(".nr 38 0\n");
            for (t.cols) |col| if (col.even) {
                try out.print(".if \\n({s}>\\n(38 .nr 38 \\n({s}\n", .{ col.right, col.right });
            };
            for (t.cols) |col| if (col.even) {
                if (col.doubled) try out.print(".nr {s} (100*\\n({s}/\\n({s})*\\n(38/100\n", .{ col.mid, col.mid, col.right });
                try out.print(".nr {s} \\n(38\n", .{col.right});
            };
        }
        if (t.expand) {
            try out.writeAll(".nr 38 0");
            for (t.cols) |col| try out.print("+\\n({s}", .{col.right});
            try out.print("\n.nr 38 \\n(.l-\\n(38\n.nr 38 \\n(38/{d}\n.if \\n(38<0 .nr 38 0\n", .{sep});
        } else try out.writeAll(".nr 38 1n\n");
        var prev: Str = regs[t.stride * 2 - 1];
        try out.print(".nr {s} 0\n", .{prev});
        var gap: usize = if (t.box or t.cols[0].bar != 0) 2 else 0;
        for (t.cols) |col| {
            try out.print(".nr {s} \\n({s}+(({d}*\\n(38)/2)\n.nr {s} +\\n({s}\n", .{ col.left, prev, gap, col.right, col.left });
            if (col.doubled) try out.print(".nr {s} +\\n({s}\n", .{ col.mid, col.left });
            gap = col.gap * 2;
            prev = col.right;
        }
        if (t.right_rule) {
            const last = t.cols.len - 1;
            try out.print(".nr {s} (\\n({s}+\\n({s})/2\n", .{ prev, t.cols[last].left, t.cols[last - 1].right });
        }
        try out.print(".nr TW \\n({s}\n", .{prev});
        if (t.box) try out.print(".nr TW +(({d}*\\n(38)/2)\n", .{gap / 2});
    }
    const Segment = struct { first: usize, last: usize, short: bool };
    fn partial(t: *Table, row_index: usize, i: usize, full: bool) !void {
        const row = t.rows.items[row_index];
        const cell = row.cells[i];
        const short = starts(cell.text, "\\");
        if (!short and i != 0 and row.cells[i - 1].stroke() == cell.stroke()) return;
        var last = i;
        while (last + 1 < row.cells.len and (row.continues(last) or (!short and row.cells[last + 1].stroke() == cell.stroke()))) last += 1;
        if (!full) try t.out.writeAll("\\v'-.5m'");
        try t.horizontal(cell.stroke() == '=', row_index, .{ .first = i, .last = last, .short = short });
        if (!full) try t.out.writeAll("\\v'+.5m'");
    }
    // ti.c classifies intersections by the two strokes meeting an
    // endpoint. Crossing a double rule stops one point short. A corner
    // extends the outside stroke and shortens the inside one.
    const Join = enum { none, extend, inset };
    fn join(before: bool, after: bool, paired: bool, pass: usize) Join {
        if (before and after) return .inset;
        if (!before and !after) return .none;
        return if (!paired or (before and pass == 1) or (after and pass == 0)) .extend else .inset;
    }
    fn verticalWidth(t: *Table, row: usize, col: usize) u8 {
        const r = t.rows.items[row];
        if (col < r.form.len) {
            if (r.form[col].kind == 's' and r.cells.len != 0) {
                var first = col;
                while (first != 0 and r.form[first].kind == 's') first -= 1;
                const cell = r.cells[first];
                if (cell.stroke() == 0 and (cell.text.len != 0 or cell.block != 0)) return 0;
            }
            if (r.form[col].bar != 0) return r.form[col].bar;
        }
        if (col == 0 and t.doublebox) return 2;
        return @intFromBool(t.all or (col == 0 and t.box));
    }
    // getstop in tu.c assigns marks in order of line endings. All the
    // strokes starting at the same row share its mark, even across .T&.
    fn markRules(t: *Table) !void {
        const rows = t.rows.items;
        if (rows.len == 0) return;
        var mark: u8 = 'a';
        const starts_at = try t.a.alloc(usize, t.cols.len);
        @memset(starts_at, 0);
        var previous: ?usize = null;
        var first_rule: ?usize = null;
        for (rows, 0..) |*row, i| {
            if (row.raw.len != 0 and i + 1 < rows.len) {
                if (row.fullRule() and first_rule == null) first_rule = i;
                if (eq(row.raw, ".TH")) first_rule = null;
                continue;
            }
            var next = i + 1;
            while (next + 1 < rows.len and rows[next].raw.len != 0) next += 1;
            for (starts_at, 0..) |*start, col| {
                const width = t.verticalWidth(i, col);
                if (width == 0) continue;
                if (previous) |prev| {
                    if (t.verticalWidth(prev, col) != width) start.* = first_rule orelse i;
                }
                if (next < rows.len and t.verticalWidth(next, col) == width) continue;
                if (rows[start.*].mark == 0) {
                    mark +%= 1;
                    rows[start.*].mark = mark;
                }
                try row.ends.append(t.a, .{ .start = start.*, .col = col, .width = width });
            }
            first_rule = null;
            previous = i;
        }
        if (t.box) {
            rows[0].mark = 'a';
            try rows[rows.len - 1].ends.append(t.a, .{ .start = 0, .col = t.cols.len, .width = if (t.doublebox) 2 else 1 });
        }
    }
    fn intersection(t: *Table, row: usize, col: usize, paired: bool, pass: usize) Join {
        const rows = t.rows.items;
        if (t.doublebox and (col == 0 or col >= t.cols.len))
            return join(row > 0, row < rows.len, paired, pass);
        if (col >= t.cols.len) return .none;
        // allh(nlin) is false for allbox, so lefdata looks back at
        // the last row for the lower side of its bottom border.
        const below = if (row < rows.len and rows[row].isRule())
            row + 1
        else if (row == rows.len and t.all and row != 0)
            row - 1
        else
            row;
        return join(row > 0 and t.verticalWidth(row - 1, col) == 2, below < rows.len and t.verticalWidth(below, col) == 2, paired, pass);
    }
    fn horizontal(t: *Table, paired: bool, row: usize, segment: ?Segment) !void {
        const out = t.out;
        const double = paired and !t.whole_lines;
        const part = segment orelse Segment{ .first = 0, .last = t.cols.len - 1, .short = false };
        if (double) try out.writeAll("\\v'-1p'");
        for (0..@as(usize, if (double) 2 else 1)) |pass| {
            if (pass != 0) try out.writeAll("\\v'2p'");
            if (part.short) {
                try out.print("\\h'|\\n({s}u'", .{t.cols[part.first].left});
            } else if (part.first != 0) {
                try out.print("\\h'(|\\n({s}u+|\\n({s}u)/2u'", .{ t.cols[part.first].left, t.cols[part.first - 1].right });
            } else try out.writeAll("\\h'|0'");
            if (!part.short) switch (t.intersection(row, part.first, double, pass)) {
                .none => {},
                .extend => try out.writeAll("\\h'-1p'"),
                .inset => try out.writeAll("\\h'1p'"),
            };
            try out.writeAll("\\s\\n(33");
            if (t.linesize.len != 0) try out.writeAll("\\v'-\\n(33p/6u'");
            if (part.short) {
                try out.print("\\l'|\\n({s}u", .{t.cols[part.last].right});
            } else if (part.last + 1 < t.cols.len) {
                try out.print("\\l'(|\\n({s}u+|\\n({s}u)/2u", .{ t.cols[part.last].right, t.cols[part.last + 1].left });
            } else try out.writeAll("\\l'|\\n(TWu");
            if (!part.short) {
                switch (t.intersection(row, part.last + 1, double, pass)) {
                    .none => {},
                    .extend => try out.writeAll("+1p"),
                    .inset => try out.writeAll("-1p"),
                }
                try out.writeAll(if (t.whole_lines) "\\(ru" else "\\(ul");
            }
            try out.writeByte('\'');
            if (t.linesize.len != 0) try out.writeAll("\\v'\\n(33p/6u'");
            try out.writeAll("\\s0");
        }
        if (double) try out.writeAll("\\v'-1p'");
    }
    fn rule(t: *Table, double: bool, row: usize) !void {
        if (!t.whole_lines) try t.out.writeAll(".nr 36 \\n(.v\n.vs \\n(.vu-\\n(.sp\n");
        try t.horizontal(double, row, null);
        try t.out.writeAll(if (t.whole_lines) "\n" else "\n.vs \\n(36u\n");
    }
    fn crossing(t: *Table, row: usize, col: usize, paired: bool, pass: usize) i8 {
        const rows = t.rows.items;
        const across = (t.doublebox and (row == 0 or row >= rows.len - 1)) or (row < rows.len and eq(rows[row].raw, "="));
        if (!across and row >= rows.len) return 0;
        var left: u8 = if (across) '=' else if (col > 0) rows[row].stroke(col - 1) else 0;
        var right: u8 = if (across) '=' else rows[row].stroke(col);
        if (!across and row > 0 and col > 0) {
            var prev = row - 1;
            while (prev > 0 and starts(rows[prev].raw, ".")) prev -= 1;
            if (rows[prev].isRule()) {
                if (left == 0) left = rows[prev].stroke(col - 1);
                if (right == 0) right = rows[prev].stroke(col);
            }
        }
        return switch (join(col > 0 and left == '=', col < t.cols.len and right == '=', paired, pass)) {
            .none => 0,
            .extend => 1,
            .inset => -1,
        };
    }
    fn vertical(t: *Table, line: Vertical, last: usize) !void {
        const out = t.out;
        const rows = t.rows.items;
        const i = line.col;
        const width = line.width;
        const mark = rows[line.start].mark;
        const tail = last + 1 == rows.len;
        if (tail) try out.print(".if \\n(#{c}>=0 .sp -1\n.if \\n(#{c}>=0 ", .{ mark, mark });
        try out.writeAll("\\h'");
        if (i == 0) try out.writeAll("|0") else if (i == t.cols.len) try out.writeAll("|\\n(TWu") else try out.print("(|\\n({s}u+|\\n({s}u)/2u", .{ t.cols[i].left, t.cols[i - 1].right });
        try out.writeByte('\'');
        // tv.c extends the ends into partial horizontal rules. Full
        // rules use a two-point offset at the lower end instead.
        var end = last + 1;
        while (end < rows.len and starts(rows[end].raw, ".")) end += 1;
        var top: i8 = 0;
        var bottom: i8 = 0;
        var upper = false;
        var lower = false;
        var leading: Str = "1v";
        if (end < rows.len) {
            if (rows[end].isRule()) {
                bottom = 2;
            } else {
                const stroke = rows[end].midbar(i);
                lower = stroke != 0;
                if (stroke == '=') bottom = 1;
            }
        }
        if (line.start == 0) {
            if (rows[0].isRule()) leading = "\\n(35u";
        } else {
            var before = line.start;
            while (before > 0 and starts(rows[before - 1].raw, ".")) before -= 1;
            if (before == 0) {
                top = -4;
            } else if (!rows[before - 1].isRule()) {
                const stroke = rows[before - 1].midbar(i);
                upper = stroke != 0;
                if (!upper) leading = "\\n(35u";
                if (stroke == '=') top = -1;
            }
        }
        for (0..width) |pass| {
            if (width > 1) {
                if (pass == 0) try out.print("\\h'-{d}p'", .{width - 1}) else try out.writeAll("\\h'2p'");
            }
            const epb = bottom + t.crossing(end, i, width > 1, pass);
            const ept = top - t.crossing(line.start, i, width > 1, pass);
            if (lower) try out.writeAll("\\v'1v-.5m'");
            if (epb != 0) try out.print("\\v'{d}p'", .{epb});
            try out.writeAll("\\s\\n(33");
            if (t.linesize.len != 0) try out.writeAll("\\v'-\\n(33p/6u'");
            try out.print("\\h'-\\n(#~u'\\L'|\\n(#{c}u-{s}", .{ mark, leading });
            if (upper) try out.writeAll("-(.5m)");
            if (lower) try out.writeAll("-(1v-.5m)");
            const extra = ept - epb;
            if (extra != 0) try out.print("{s}{d}p", .{ if (extra > 0) @as(Str, "+") else "", extra });
            try out.print("'\\s0\\v'\\n(\\*(#du-\\n(#{c}u+{s}", .{ mark, leading });
            if (upper) try out.writeAll("+.5m");
            if (ept != 0) try out.print("{s}{d}p", .{ if (ept < 0) @as(Str, "+") else "", -ept });
            try out.writeByte('\'');
            if (t.linesize.len != 0) try out.writeAll("\\v'\\n(33p/6u'");
        }
        if (tail) {
            if (i != t.cols.len) try out.writeAll("\\h'|\\n(TWu'");
            try out.writeByte('\n');
        }
    }
    fn emit(t: *Table, file: Str, begin: usize, end: usize, te: Str) !void {
        if (t.cols.len == 0) return error.BadFormat;
        const out = t.out;
        try t.widths();
        try out.print(".if t .if (\\n(TW+\\n(.o)>7.65i .tm Table at line {d} file {s} is too wide - \\n(TW units\n", .{ end, file });
        if (t.center) try out.writeAll(".nr #I \\n(.i\n.in +(\\n(.lu-\\n(TWu-\\n(.iu)/2u\n");
        if (t.box) {
            var count: usize = 0;
            for (t.rows.items) |row| if (row.cells.len > 0) {
                count += 1;
            };
            try out.print(".ne {d}v+{d}p\n", .{ count, t.rules * 2 });
        }
        try out.print(".fc {c} {c}\n.nr #T 0-1\n", .{ t.field_char, t.pad_char });
        try t.markRules();
        const marks = t.rows.items[0..@min(t.rows.items.len, 44)];
        for (marks) |r| if (r.mark != 0) try out.print(".nr #{c} 0-1\n", .{r.mark});
        try out.writeAll(".nr #a 0-1\n");
        try out.writeAll(tailMacro);
        for (marks) |r| if (r.mark != 0) try out.print(".if \\n(#T>=0 .nr #{c} \\n(#T\n", .{r.mark});
        if (t.box and (t.rows.items.len == 0 or !t.rows.items[t.rows.items.len - 1].fullRule())) {
            if (!t.whole_lines) try out.writeAll(".if \\n(T. .vs \\n(.vu-\\n(.sp\n");
            try out.writeAll(".if \\n(T. ");
            try t.horizontal(t.doublebox, t.rows.items.len, null);
            try out.writeAll("\n.if \\n(T. .vs\n");
        }
        if (t.rows.items.len > 0) {
            const last = t.rows.items.len - 1;
            for (t.rows.items[last].ends.items) |line| try t.vertical(line, last);
        }
        try out.writeAll(".ls\n..\n.ec\n");
        if (t.box) try t.rule(t.doublebox, 0);
        var span_rows: [regs.len]usize = @splat(0);
        var saw_data = false;
        for (t.rows.items, 0..) |row, i| {
            if (row.raw.len > 0) {
                if (row.mark != 0) try out.print(".mk #{c}\n", .{row.mark});
                if (row.raw[0] == '^') continue;
                if (row.raw[0] == '.') try out.print("{s}\n", .{row.raw}) else try t.rule(row.raw[0] == '=', i);
                continue;
            }
            var has_blocks = false;
            var spanned = false;
            for (row.cells) |cell| {
                spanned = spanned or cell.top or cell.continued;
                has_blocks = has_blocks or cell.block != 0;
                const reserve = if (cell.block != 0) cell.block else cell.reserve;
                if (reserve != 0) try out.print(".ne \\n({c}|u+\\n(.Vu\n", .{reserve});
            }
            if (row.mark != 0) try out.print(".mk #{c}\n", .{row.mark});
            if (spanned) try out.writeAll(".nr #^ \\n(\\*(#du\n.nr #- \\n(#^\n");
            if (has_blocks) for (row.cells, 0..) |cell, j| if (cell.block != 0) {
                const origin = [_]u8{ '^', 'a' + @as(u8, @intCast(j)) };
                const pos: Str = if (cell.continued) &origin else "#^";
                try out.print(".if (\\n({c}|+\\n({s}-1v)>\\n(#- .nr #- +(\\n({c}|+\\n({s}-\\n(#--1v)\n", .{ cell.block, pos, cell.block, pos });
            };
            if (t.all and saw_data) try t.rule(false, i);
            saw_data = true;
            try out.writeAll(".ta ");
            for (row.cells, t.cols, 0..) |cell, col, j| {
                if (row.continues(j) or any("_-=", cell.fmt.kind)) continue;
                if (cell.fmt.kind == 's') {
                    try out.print("\\n({s}u ", .{col.right});
                    continue;
                }
                if (cell.after != null and col.left_used) try out.print("\\n({s}u ", .{col.mid});
                if (if (cell.after != null) col.right_used else col.used or col.left_used) try out.print("\\n({s}u ", .{col.right});
            }
            const full = row.rulesOnly();
            try out.writeAll(if (full and !t.whole_lines) "\n.nr 36 \\n(.v\n.vs \\n(.vu-\\n(.sp\n.nr 35 \\n(.vu\n" else "\n.nr 35 1m\n");
            if (i < 2) try out.writeAll(".nr 31 \\n(.f\n");
            try out.writeAll("\\&");
            var center_span = false;
            var share_offset = false;
            for (row.cells, t.cols, 0..) |cell, col, j| {
                if (!has_blocks and i + 1 < t.rows.items.len) {
                    for (row.ends.items) |line| if (line.col == j) try t.vertical(line, i);
                }
                if (cell.fmt.kind == 's' or (t.right_rule and j + 1 == t.cols.len)) continue;
                try out.print("\\h'|\\n({s}u'", .{if (cell.fmt.kind == 'a' or (cell.after != null and !col.left_used)) col.mid else col.left});
                if (cell.stroke() != 0) {
                    if (t.diagnostic != null and any("-=", cell.fmt.kind) and (cell.text.len != 0 or cell.block != 0))
                        std.debug.print("{s}: line {d}: Data ignored on table line {d}\n", .{ file, end, i + 1 });
                    try t.partial(i, j, full);
                    continue;
                }
                if (starts(cell.text, "\\R")) {
                    try out.print("\\l'|\\n({s}u\\&{s}'", .{ col.right, cell.text[2..] });
                    continue;
                }
                const opening_center = cell.spanCenter(col, &center_span);
                if (!share_offset and (cell.after == null or col.left_used or col.right_used)) try cell.offset(out, j, true, opening_center);
                if (cell.after) |right| {
                    if (col.left_used) try cell.field(t, cell.text, 'r');
                    if (col.right_used) try cell.field(t, right, 'l');
                } else if (col.used or cell.top or cell.continued) try cell.field(t, if (cell.block != 0) "" else cell.text, if (cell.fmt.kind == 'n') 'c' else cell.fmt.kind);
                // Adjacent uncentered spans starting on the same row
                // share one vertical motion unless a rule ends here.
                share_offset = cell.continued and !center_span and j + 1 < row.cells.len and
                    row.cells[j + 1].continued and span_rows[j] == span_rows[j + 1];
                if (share_offset) for (row.ends.items) |line| {
                    if (line.col == j + 1) share_offset = false;
                };
                if (!share_offset) try cell.offset(out, j, false, center_span);
            }
            try out.writeByte('\n');
            if (full and !t.whole_lines) try out.writeAll(".vs \\n(36u\n");
            if (has_blocks) {
                try t.placeBlocks(row);
                if (i + 1 < t.rows.items.len and row.ends.items.len > 0) {
                    try out.writeAll(".sp -1\n");
                    for (row.ends.items) |line| try t.vertical(line, i);
                    try out.writeByte('\n');
                }
            }
            if (spanned) for (row.cells, 0..) |cell, j| if (cell.top) {
                span_rows[j] = i;
                try out.print(".nr ^{c} \\n(#^u\n", .{@as(u8, 'a') + @as(u8, @intCast(j))});
            };
        }
        try out.writeAll(".fc\n.nr T. 1\n.T# 1\n");
        if (t.center) try out.writeAll(".in \\n(#Iu\n");
        try out.writeAll(".35\n");
        for (marks) |r| if (r.mark != 0) try out.print(".nr #{c} 0\n", .{r.mark});
        for (diversions[0..t.blocks]) |name| try out.print(".rm {c}+\n", .{name});
        try out.print("{s}\n.if \\n-(b.=0 .nr c. \\n(.c-\\n(d.-{d}\n", .{ te, @as(isize, @intCast(end)) - @as(isize, @intCast(begin)) });
    }
};
pub fn process(a: Allocator, input: Str, file: Str, out: *Io.Writer) !void {
    return format(a, input, file, out, .{});
}

fn terminalManual(io: Io, a: Allocator, root: Str, input: Str) !Str {
    var body = Io.Writer.Allocating.init(a);
    var blocks = try @import("troff.zig").TableBlocks.init(io, a, root, &body.writer, 65);
    return terminalTable(a, input, &blocks);
}

pub fn terminalTable(a: Allocator, input: Str, blocks: Manual) !Str {
    if (std.mem.find(u8, input, ".TS") == null) return input;
    var buffer = Io.Writer.Allocating.init(a);
    try format(a, input, "-", &buffer.writer, .{ .manual = blocks });
    return buffer.written();
}
const Files = struct {
    io: Io,
    arena: *std.heap.ArenaAllocator,
    paths: []const [:0]const u8,
    named: bool,
    first: bool = true,
    whole_lines: bool = false,
    diagnostic: *Diagnostic,
    out: *Io.Writer,

    fn openNext(f: *Files) !?Str {
        while (f.paths.len != 0) {
            const arg = f.paths[0];
            f.paths = f.paths[1..];
            const path: Str = if (eq(arg, "-ms")) "/usr/lib/tmac.s" else if (eq(arg, "-mm")) "/usr/lib/tmac.m" else arg;
            if (eq(path, "-TX")) f.whole_lines = true;
            if (path.len > 1 and path[0] == '-') continue;
            if (f.named) {
                f.diagnostic.file = path;
                try f.out.print(".ds f. {s}\n.lf 1 {s}\n", .{ path, path });
            }
            const a = f.arena.allocator();
            if (eq(path, "-")) {
                var buf: [8192]u8 = undefined;
                var reader = Io.File.stdin().readerStreaming(f.io, &buf);
                return try reader.interface.allocRemaining(a, .unlimited);
            }
            return Io.Dir.cwd().readFileAlloc(f.io, path, a, .unlimited) catch |err| switch (err) {
                error.IsDir => "",
                error.OutOfMemory => return err,
                else => {
                    f.diagnostic.line = 1;
                    return error.OpenInput;
                },
            };
        }
        return null;
    }
};

const Config = struct {
    manual: ?Manual = null,
    files: ?*Files = null,
    diagnostic: ?*Diagnostic = null,
};

const Input = struct {
    lines: std.mem.SplitIterator(u8, .scalar),
    file: Str,
    line: usize = 0,
    config: Config,

    // gets1 increments iline before Brdline. A later swapin resets it
    // to one, so the first record in subsequent files has index zero.
    // readspec consumes characters directly and does not use swapin.
    fn next(in: *Input, mode: enum { outside, table, spec }) !?Str {
        in.line += 1;
        while (true) {
            const text = in.lines.next() orelse return null;
            if (in.config.manual != null) return if (in.lines.index != null or text.len != 0) text else null;
            if (in.lines.index != null and text.len < @import("bio.zig").buffer_size) return text;
            if (mode == .spec) return null;
            const files = in.config.files orelse return null;
            // Rows and formats borrow their original storage until .TE.
            if (mode == .outside) _ = files.arena.reset(.free_all);
            const data = try files.openNext() orelse return null;
            in.lines = std.mem.splitScalar(u8, data, '\n');
            in.file = files.diagnostic.file;
            in.line = @intFromBool(files.first);
            files.first = false;
        }
    }
};

fn format(a: Allocator, bytes: Str, file: Str, out: *Io.Writer, config: Config) !void {
    const terminal = config.manual != null;
    var input = Input{ .lines = std.mem.splitScalar(u8, bytes, '\n'), .file = file, .config = config };
    const fill = if (config.manual) |m| m.formatter.fill else true;
    const line_length: usize = if (config.manual) |m| @intCast(m.formatter.length) else 65;
    while (try input.next(.outside)) |s| {
        if (!terminal and s.len >= 5120) {
            if (config.diagnostic) |d| d.line = input.line + 1;
            return error.InputBufferTooSmall;
        }
        if (!terminal or !starts(s, ".TS")) try out.print("{s}\n", .{s});
        if (!starts(s, ".TS")) continue;
        const start = input.line;
        if (!terminal) try out.writeAll(prologue);
        var t = Table{
            .a = a,
            .out = out,
            .manual = config.manual,
            .diagnostic = config.diagnostic,
            .fill = fill,
            .line_length = line_length,
        };
        var specs = true;
        var first_spec = true;
        var row: usize = 0;
        var options_line = true;
        while (true) {
            const record = try input.next(if (specs and !options_line) .spec else .table);
            if (config.files) |files| t.whole_lines = files.whole_lines;
            if (config.diagnostic) |d| d.line = input.line + 1;
            var text = record orelse {
                if (terminal) return error.MissingTableEnd;
                if (specs) {
                    if (config.diagnostic) |d| d.line = input.line;
                    return t.fail("bad table specification character ");
                }
                // gettbl still emits completed rows at EOF. A full rule
                // leaves its marker in the current buffer.
                const last = if (t.rows.items.len != 0) t.rows.items[t.rows.items.len - 1].raw else "";
                try t.emit(input.file, start, input.line, if (eq(last, "_") or eq(last, "=")) last else "");
                return;
            };
            if (options_line) {
                options_line = false;
                if (!terminal and text.len >= 200) return error.InputBufferTooSmall;
                if (any(text, ';')) text = try t.options(text);
                // With no format on the option line, findcol looks ahead
                // in this file. EOF exhausts its 200-byte lookahead.
                if (!terminal and std.mem.trimStart(u8, text, " ").len == 0 and input.lines.rest().len == 0)
                    return t.fail("too long spec line");
            }
            if (!terminal and !specs and text.len >= 2000 -| t.stored_bytes) return error.InputBufferTooSmall;
            if (!specs and starts(text, ".TE")) {
                if (terminal) try t.terminal() else try t.emit(input.file, start, input.line, text);
                break;
            }
            if (!specs and (starts(text, ".T&") or starts(text, ".TC"))) {
                if (!terminal) {
                    t.stored_bytes += text.len + 1;
                    try t.rows.append(t.a, .{ .raw = text, .form = t.currentForm(row) });
                }
                specs = true;
                // readspec appends formats and gettbl advances the active
                // style by one. Pending styles from an earlier multi-row
                // specification still precede the newly appended styles.
                const consumed = @min(row + 1, t.formats.items.len);
                t.formats.replaceRangeAssumeCapacity(0, consumed, &.{});
                row = 0;
                continue;
            }
            if (specs) {
                // getcomm pushes the specification back, including its newline.
                if (config.diagnostic) |d| d.line = input.line;
                if (t.spec_count == 0) t.stride = 1 + try t.findColumns(std.mem.trimStart(u8, text, " "));
                if (std.mem.trim(u8, text, " \t").len == 0) continue;
                while (text.len != 0) {
                    const end = try t.format(text);
                    if (end == text.len) break;
                    if (text[end] == '.') {
                        if (std.mem.trim(u8, text[end + 1 ..], " \t").len != 0)
                            return t.fail("dot not last character on format line");
                        specs = false;
                        break;
                    }
                    text = text[end + 1 ..];
                }
                if (!specs) try t.finishSpec();
                if (!specs and first_spec and !terminal) {
                    first_spec = false;
                    try out.writeAll(".rm");
                    for (t.cols) |col| try out.print(" {s}", .{col.right});
                    try out.writeByte('\n');
                }
            } else try t.add(text, &row, &input);
        }
    }
}
pub fn run(io: Io, alloc: Allocator, argv: []const [:0]const u8, out: *Io.Writer) !u8 {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var diagnostic = Diagnostic{ .file = "Input" };
    var files = Files{
        .io = io,
        .arena = &arena,
        .paths = if (argv.len == 0) &.{"-"} else argv,
        .named = argv.len > 0,
        .diagnostic = &diagnostic,
        .out = out,
    };
    format(arena.allocator(), "", "Input", out, .{ .files = &files, .diagnostic = &diagnostic }) catch |err| {
        const message = switch (err) {
            error.OpenInput => "Can't open file",
            error.InputBufferTooSmall => "input buffer too small",
            error.UnclosedBlock => "missing closing T}",
            error.TooManyBlocks => "Too many text block diversions",
            error.NoFieldCharacters => "couldn't find characters to use for delimiters",
            error.BadFormat => if (diagnostic.message.len != 0) diagnostic.message else return err,
            else => return err,
        };
        std.debug.print("\n{s}:{d}: {s}\ntbl quits\n", .{ diagnostic.file, diagnostic.line, message });
        return 1;
    };
    return 0;
}
test "table formatting, numeric fields and missing terminator" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var w = Io.Writer.Allocating.init(arena.allocator());
    try process(arena.allocator(), ".TS\ncenter,tab(:);\nl n.\nx:1.2\n.TE\n", "Input", &w.writer);
    try std.testing.expect(std.mem.find(u8, w.written(), "\x02\x031\x02\x02.2\x03\x02") != null);
    w.writer.end = 0;
    try process(arena.allocator(), ".TS\nl.\npartial", "Input", &w.writer);
    try std.testing.expect(std.mem.endsWith(u8, w.written(), ".35\n\n.if \\n-(b.=0 .nr c. \\n(.c-\\n(d.-2\n"));
}

test "terminal spans reserve width before following fields" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try terminalManual(std.testing.io, arena.allocator(), "", ".TS\nc s l, l l l.\nlongheading\tend\na\tb\tc\n.TE\n");
    try std.testing.expectEqualStrings(".nf\n\\&longheading   end\n\\&a   b         c\n.fi\n", result);
    try std.testing.expectError(error.BadFormat, terminalManual(std.testing.io, arena.allocator(), "", ".TS\ns l.\nabc\n.TE\n"));
}

test "terminal text blocks preserve column positions on continuation lines" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const result = try terminalManual(std.testing.io, a, "", ".TS\ntab(:);l l r.\nT{\nx\n.br\nyy\nT}:T{\nfoo\n.br\nz\nT}:123\n.TE\n");
    try std.testing.expectEqualStrings(".nf\n\\&           123\n.sp -1\n\\&x\n\\&yy\n.sp -2\n\\&     foo\n\\&     z\n.fi\n", result);
    try std.testing.expectError(error.UnclosedBlock, terminalManual(std.testing.io, a, "", ".TS\nl.\nT{\nabc\n.TE\n"));
}

test "center vertically spanned terminal fields" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings(".nf\n\\&    B\n\\&    C\n\\&\n.sp -1\n\\&A\n\\&    D\n.fi\n", try terminalManual(std.testing.io, a, "", ".TS\nl l, ^ l.\nA\tB\n\tC\n\tD\n.TE\n"));
    try std.testing.expectError(error.BadFormat, terminalManual(std.testing.io, a, "", ".TS\n^ l.\n\tbad\n.TE\n"));
}

test "zero-width numeric headings do not shift later terminal columns" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try terminalManual(std.testing.io, arena.allocator(), "", ".TS\nnz l, l l.\n123456.7\tend\nx\ty\n.TE\n");
    try std.testing.expectEqualStrings(".nf\n\\&123456.7\x08\x08\x08\x08end\n\\&x   y\n.fi\n", result);
}

test "terminal block refilling respects widths and wider ordinary cells" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const narrow = try terminalManual(std.testing.io, a, "", ".TS\nlw(8) l.\nT{\none two\nthree four\nT}\tend\n.TE\n");
    try std.testing.expectEqualStrings(".nf\n\\&           end\n.sp -1\n\\&one two\n\\&three\n\\&four\n.fi\n", narrow);
    const wide = try terminalManual(std.testing.io, a, "", ".TS\nlw(8).\nlongest cell\nT{\none two\nthree four\nT}\n.TE\n");
    try std.testing.expectEqualStrings(".nf\n\\&longest cell\n\\&\n.rs\n.sp 1\n.sp -1\n\\&one two\n\\&three four\n.fi\n", wide);
}

test "terminal spanning block centers from the saved row after ordinary fields" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try terminalManual(std.testing.io, arena.allocator(), "", ".TS\nl l.\nT{\nX\nT}\ta\n\\^\tb\n\\^\tc\n.TE\n");
    try std.testing.expectEqualStrings(".nf\n\\&    a\n\\&    b\n\\&    c\n.sp -1\n.sp -2\n.sp 1\n\\&X\n.sp 1\n.fi\n", result);
}
