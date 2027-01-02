// The Plan 9 man macro vocabulary, lowered to the shared roff requests.
// Terminal pages use a fixed-width header and footer, with blank lines
// coalesced when invoked through man(1).
const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const Allocator = std.mem.Allocator;
fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}
fn starts(a: Str, b: Str) bool {
    return std.mem.startsWith(u8, a, b);
}
fn trim(s: Str) Str {
    return std.mem.trim(u8, s, " \t\r");
}
fn arg(rest: *Str) Str {
    return parseArg(rest, " \t\r");
}
fn macroArg(rest: *Str) Str {
    return parseArg(rest, " \r");
}
fn parseArg(rest: *Str, delimiters: Str) Str {
    var s = std.mem.trim(u8, rest.*, delimiters);
    if (s.len == 0) return "";
    const quoted = s[0] == '"';
    if (quoted) s = s[1..];
    var n: usize = 0;
    while (n < s.len) : (n += 1) {
        if (if (quoted) s[n] == '"' else std.mem.findScalar(u8, delimiters, s[n]) != null) break;
        if (s[n] == '\\' and n + 1 < s.len) n += 1;
    }
    rest.* = std.mem.trim(u8, s[@min(s.len, n + 1)..], delimiters);
    return s[0..n];
}
fn args(a: Allocator, s: Str, delimiter: Str) !Str {
    var parts: std.ArrayList(Str) = .empty;
    var rest = std.mem.trim(u8, s, " \r");
    while (rest.len > 0) try parts.append(a, macroArg(&rest));
    return std.mem.join(a, delimiter, parts.items);
}
fn inlineText(a: Allocator, cmd: Str, input: Str, terminal: bool) !?Str {
    var rest = std.mem.trim(u8, input, " \r");
    if (eq(cmd, "MR")) {
        const page = macroArg(&rest);
        const sec = macroArg(&rest);
        const suffix = macroArg(&rest);
        if (!terminal) return try std.fmt.allocPrint(a, "\\f2\\X\x07html manref start {s} ({s})\x07{s}\\^\\f1({s})\\X\x07html manref end {s} ({s})\x07{s}", .{ page, sec, page, sec, page, sec, suffix });
        return try std.fmt.allocPrint(a, "{s}({s}){s}", .{ page, sec, suffix });
    }
    if (eq(cmd, "HR")) {
        const url = macroArg(&rest);
        const label = macroArg(&rest);
        const suffix = macroArg(&rest);
        const prefix = macroArg(&rest);
        if (!terminal) {
            const display = if (label.len != 0) label else try std.fmt.allocPrint(a, "\\f5{s}\\fP", .{url});
            return try std.fmt.allocPrint(a, "{s}\\X\x07html href {s}\x07{s}\\X\x07html /href\x07{s}", .{ prefix, url, display, suffix });
        }
        return try std.mem.concat(a, u8, &.{ prefix, if (label.len == 0) url else label, suffix });
    }
    if (eq(cmd, "RL") and terminal) {
        const first = macroArg(&rest);
        const second = macroArg(&rest);
        const last = macroArg(&rest);
        return try std.mem.concat(a, u8, &.{ first, "\x60", second, "'", last });
    }
    if (cmd.len == 1) {
        if (std.mem.findScalar(u8, "BIL", cmd[0]) == null) return null;
    } else if (cmd.len != 2 or std.mem.findNone(u8, cmd, "BIR") != null or cmd[0] == cmd[1]) {
        if (!eq(cmd, "RL") and !eq(cmd, "LR")) return null;
    }
    var limited = rest;
    for (0..6) |_| _ = macroArg(&limited);
    const all = try args(a, input[0 .. input.len - limited.len], if (cmd.len == 1) " " else "");
    if (input.len == 0) return "";
    if (starts(cmd, "L") and terminal) {
        const first = if (cmd.len == 1) all else macroArg(&rest);
        return try std.mem.concat(a, u8, &.{ "\x60", first, "'", if (cmd.len > 1) macroArg(&rest) else "" });
    }
    if (!terminal and cmd.len == 1) return try std.fmt.allocPrint(a, "\\f{c}{s}\\fP", .{ if (cmd[0] == 'I') @as(u8, '2') else '5', all });
    if (!terminal) {
        var output = Io.Writer.Allocating.init(a);
        var last: u8 = 0;
        for (0..6) |index| {
            if (rest.len == 0) break;
            const face: u8 = switch (cmd[index % 2]) {
                'I' => '2',
                'R' => '1',
                else => '5',
            };
            last = face;
            const part = macroArg(&rest);
            try output.writer.print("\\f{c}{s}", .{ face, part });
            if (rest.len != 0 and (cmd[0] == 'I' or cmd[1] == 'I')) try output.writer.writeAll("\\^");
        }
        if (last != '1') try output.writer.writeAll("\\f1");
        return output.written();
    }
    return all;
}
pub fn terminalWidth(input: Str) usize {
    var s = input;
    var n: usize = 0;
    while (s.len > 0) {
        if (s[0] == '\\' and s.len > 1) {
            const escape = s[1];
            s = s[2..];
            switch (escape) {
                'f' => {
                    if (s.len != 0) s = s[@min(s.len, if (s[0] == '(') @as(usize, 3) else 1)..];
                    continue;
                },
                '&', '^', '|', '%' => continue,
                '(' => s = s[@min(s.len, 2)..],
                else => {},
            }
        } else {
            const char = @import("utf.zig").decode(s) orelse break;
            s = s[char.width..];
        }
        n += 1;
    }
    return n;
}

fn tagWidth(s: Str, previous: usize) usize {
    if (starts(s, "\\w") and s.len > 3) {
        const stop = std.mem.findScalar(u8, s[3..], s[2]) orelse return previous;
        return terminalWidth(s[3..][0..stop]);
    }
    const number = std.fmt.parseFloat(f64, std.mem.trimEnd(u8, s, "inm")) catch return previous;
    if (!std.math.isFinite(number) or number < 0 or number > 1000) return previous;
    const width: usize = @intFromFloat(@round(number * (if (std.mem.endsWith(u8, s, "i")) @as(f64, 10) else 1)));
    return if (width == 0) 5 else width;
}

pub const Page = struct {
    preamble: bool = false,
    device_title: Str = "",
    title: Str = "",
    subtitle: Str = "",
    manual: Str = "Plan 9",
    body: Str = "",
    tables: std.ArrayList(Table) = .empty,
    const Table = struct { before: Str, source: Str };
    pub fn parse(a: Allocator, raw: Str, terminal: bool) !Page {
        return parseSource(a, raw, terminal, .page);
    }
    pub fn parseTableBlock(a: Allocator, raw: Str) !Page {
        return parseSource(a, raw, true, .block);
    }
    pub fn parseWithTables(a: Allocator, raw: Str) !Page {
        return parseSource(a, raw, true, .tables);
    }
    fn parseSource(a: Allocator, raw: Str, terminal: bool, mode: enum { page, block, tables }) !Page {
        const block = mode == .block;
        var page = Page{};
        var output = Io.Writer.Allocating.init(a);
        const w = &output.writer;
        try w.writeAll(if (block) "" else if (terminal) ".na\n.in 5n\n.nr PD 1\n" else ".hy 14\n.ps 9\n.vs 11p\n.nr PD 1\n");
        var lines = std.mem.splitScalar(u8, raw, '\n');
        var heading = false;
        var indent: usize = 5;
        var width: usize = 5;
        var tag_width: Str = "3.6m";
        var paragraph_space = true;
        var before: [32]usize = undefined;
        var widths: [32]usize = undefined;
        var registers: std.StringHashMapUnmanaged(usize) = .empty;
        var level: usize = 0;
        var definition_heading: ?bool = null;
        var section = false;
        var font_next: u8 = 0;
        while (lines.next()) |source| {
            var line = source;
            if (line.len == 0 and lines.index == null) break;
            if (starts(line, ".\\\"") or starts(line, ".lf ")) continue;
            // Keep table source intact until the formatter has processed
            // the preceding registers, definitions and layout requests.
            if (mode == .tables and starts(line, ".TS")) {
                const start = (lines.index orelse return error.MissingTableEnd) - source.len - 1;
                while (lines.next()) |part| {
                    if (starts(part, ".TE")) break;
                } else return error.MissingTableEnd;
                try page.tables.append(a, .{
                    .before = try plainText(a, output.written()),
                    .source = raw[start .. lines.index orelse raw.len],
                });
                output.clearRetainingCapacity();
                heading = false;
                continue;
            }
            const font_line = font_next;
            font_next = 0;
            if (starts(line, ".de ") or starts(line, ".am ")) definition_heading = heading;
            if (eq(line, "..")) {
                if (definition_heading) |old| heading = old;
                definition_heading = null;
            }
            if (starts(line, ".if n .") or starts(line, ".if t .")) {
                if (terminal != (line[4] == 'n')) continue;
                line = line[6..];
            }
            if (!starts(line, ".")) {
                if (heading and line.len == 0) continue;
                if (!section and definition_heading == null and line.len != 0) page.preamble = true;
                if (font_line != 0 and line.len > 0 and line[0] == '\t') try w.writeAll(".br\n");
                if (font_line != 0 and !terminal) try w.print("\\f{c}{s}\\f1\n", .{ font_line, line }) else try w.print("{s}\n", .{line});
                heading = false;
                continue;
            }
            var rest = trim(line[1..]);
            const cmd = arg(&rest);
            // tmac.an resets LL at paragraph boundaries, even when tg.c
            // set a narrower line length for a diverted table cell.
            if (block and (starts(cmd, "PP") or eq(cmd, "P") or eq(cmd, "LP") or
                eq(cmd, "IP") or eq(cmd, "HP") or eq(cmd, "TP") or eq(cmd, "RS") or eq(cmd, "RE")))
                try w.writeAll(".br\n.ll 65n\n");
            if (eq(cmd, "TH")) {
                const title = arg(&rest);
                const number = arg(&rest);
                page.title = try std.fmt.allocPrint(a, "{s}({s})", .{ title, number });
                const date = arg(&rest);
                if (date.len != 0) page.subtitle = try std.fmt.allocPrint(a, "({s})", .{date});
                const manual = arg(&rest);
                if (manual.len != 0) page.manual = manual;
                if (terminal) try w.writeAll(".in 9n\n");
                if (!terminal) {
                    const head = try std.fmt.allocPrint(a, "{s}\\^(\\^{s}\\^)", .{ title, number });
                    page.device_title = try std.fmt.allocPrint(a, "\x07{s}\x07{s}\x07{s}\x07", .{ head, page.subtitle, head });
                    try w.writeAll(".wh 0 }H\n.wh -6v }F\n.in 3.6m\n");
                    try w.print("\\X\x07html <B>\x07 \\X\x07html [<A HREF=\"/sys/man/index.html\">manual index</A>]\x07 \\X\x07html [<A HREF=\"/sys/man/{s}/INDEX.html\">section index</A>]\x07 \\X\x07html </B>\x07\n.br\n", .{number});
                    try w.writeAll(".ta 3.6m 7.2m 10.8m 14.4m 18m 21.6m 25.2m 28.8m 32.4m 36m 39.6m 43.2m 46.8m\n");
                }
                continue;
            }
            if (eq(cmd, "SH") or eq(cmd, "SS")) {
                section = true;
                indent = 5;
                width = 5;
                tag_width = "3.6m";
                paragraph_space = true;
                try w.writeAll(".nr PD 1\n");
                level = 0;
                if (terminal) {
                    if (!heading) try w.writeAll(".fi\n.in 5n\n.sp\n") else try w.writeAll(".fi\n.in 5n\n");
                    try w.print(".ll 65n\n.ti {d}n\n\\&", .{if (eq(cmd, "SS")) @as(usize, 3) else 0});
                } else {
                    try w.writeAll(".fi\n.in 3.6m\n");
                    if (!heading) try w.writeAll(".sp 0.4v\n");
                    try w.writeAll(".ne 1.1v\n");
                    try w.print(".ti {d}n\n.ft 3\n\\&\\X\x07html <H4>\x07", .{if (eq(cmd, "SS")) @as(usize, 3) else 0});
                }
                // SH and SS expand six arguments, including the spaces
                // before empty ones. The closing tag takes no columns.
                for (0..6) |i| {
                    if (i != 0) try w.writeAll(" \\|");
                    try w.writeAll(macroArg(&rest));
                }
                try w.writeAll(if (terminal) "\\&\n.br\n" else "\\X\x07html </H4>\x07\n.br\n.ft 1\n");
                heading = true;
                try w.writeAll(".ns\n");
                continue;
            }
            if (starts(cmd, "PP") or eq(cmd, "P") or eq(cmd, "LP")) {
                width = 5;
                tag_width = "3.6m";
                if (!terminal and indent == 5) try w.writeAll(".in 3.6m\n") else try w.print(".in {d}n\n", .{indent});
                if (definition_heading != null) {
                    // A custom macro reads the paragraph distance at invocation.
                    try w.writeAll(".sp \\\\n(PD\n");
                } else if (!heading and paragraph_space) try w.writeAll(if (terminal) ".sp\n" else ".sp 0.4v\n");
                if (!terminal) try w.writeAll(".ne 1.1v\n");
                heading = true;
                continue;
            }
            if (eq(cmd, "RS") or eq(cmd, "RE")) {
                if (eq(cmd, "RS")) {
                    if (level == before.len) return error.IndentTooDeep;
                    before[level] = indent;
                    widths[level] = width;
                    level += 1;
                    indent += tagWidth(if (starts(rest, "\"")) arg(&rest) else rest, width);
                    width = 5;
                } else if (level > 0) {
                    level -= 1;
                    indent = before[level];
                    width = widths[level];
                }
                if (!terminal and indent == 5) try w.writeAll(".in 3.6m\n") else try w.print(".in {d}n\n", .{indent});
                continue;
            }
            if (terminal and eq(cmd, "ft")) continue;
            if (eq(cmd, "ifn") or eq(cmd, "ift")) {
                if (terminal == eq(cmd, "ifn")) try w.print("{s}\n", .{rest});
                continue;
            }
            if (eq(cmd, "ns")) {
                heading = true;
                continue;
            }
            if (terminal and eq(cmd, "nr")) {
                var expr = rest;
                const key = arg(&expr);
                if (starts(expr, "\\w")) {
                    try registers.put(a, key, tagWidth(expr, width));
                    continue;
                }
            }
            if (terminal and eq(cmd, "DT")) {
                try w.writeAll(".ta 5n 10n 15n 20n 25n 30n 35n 40n 45n 50n 55n 60n 65n\n");
                continue;
            }
            if (terminal and eq(cmd, "ta") and std.mem.find(u8, rest, "\\w") != null) {
                try w.writeAll(".ta");
                while (rest.len > 0) {
                    const relative = rest[0] == '+';
                    if (relative) rest = rest[1..];
                    try w.writeAll(if (relative) " +" else " ");
                    if (starts(rest, "\\w") and rest.len >= 3) {
                        const stop = std.mem.findScalar(u8, rest[3..], rest[2]) orelse break;
                        try w.print("{d}n", .{terminalWidth(rest[3..][0..stop])});
                        rest = rest[4 + stop ..];
                        if (starts(rest, "u")) rest = rest[1..];
                        rest = trim(rest);
                    } else try w.writeAll(arg(&rest));
                }
                try w.writeByte('\n');
                continue;
            }
            if (eq(cmd, "TF")) {
                if (!terminal) {
                    tag_width = try std.fmt.allocPrint(a, "\\w'\\f5{s}\\ \\ \\fP'u", .{arg(&rest)});
                    if (!heading and paragraph_space) try w.writeAll(".sp 0.4v\n");
                    try w.print(".in 3.6m+{s}\n", .{tag_width});
                    paragraph_space = false;
                    continue;
                }
                width = terminalWidth(arg(&rest)) + 2;
                if (!heading and paragraph_space) try w.writeAll(".sp\n");
                try w.print(".in {d}n\n", .{indent + width});
                paragraph_space = false;
                continue;
            }
            if (eq(cmd, "PD") or eq(cmd, "PD0")) {
                paragraph_space = !eq(cmd, "PD0") and (std.fmt.parseFloat(f64, std.mem.trimEnd(u8, rest, "v")) catch 1) >= 0.5;
                try w.print(".nr PD {d}\n", .{@intFromBool(paragraph_space)});
                continue;
            }
            if (eq(cmd, "TP") or eq(cmd, "IP") or eq(cmd, "HP")) {
                const insert_space = !heading and paragraph_space;
                var label: Str = "";
                if (eq(cmd, "IP")) label = arg(&rest);
                if (!terminal and rest.len > 0) {
                    const size = arg(&rest);
                    if (eq(size, "0")) tag_width = "3.6m" else if (size.len != 0) {
                        tag_width = if (std.ascii.isDigit(size[size.len - 1])) try std.mem.concat(a, u8, &.{ size, "n" }) else size;
                    }
                }
                if (terminal) width = if (starts(rest, "\\n(") and rest.len >= 5) registers.get(rest[3..5]) orelse width else tagWidth(if (starts(rest, "\\w")) rest else arg(&rest), width);
                if (eq(cmd, "TP")) {
                    var raw_label = lines.next() orelse break;
                    while (eq(raw_label, ".PD0") or eq(raw_label, ".PD 0")) {
                        paragraph_space = false;
                        raw_label = lines.next() orelse break;
                    }
                    label = raw_label;
                    if (starts(raw_label, ".")) {
                        var tag_rest = raw_label[1..];
                        const tag = arg(&tag_rest);
                        label = if (eq(tag, "EX") or (tag_rest.len == 0 and tag.len == 1 and std.mem.findScalar(u8, "LIB", tag[0]) != null))
                            trim(lines.next() orelse break)
                        else
                            (try inlineText(a, tag, tag_rest, terminal)) orelse raw_label;
                        if (starts(label, ".")) {
                            var nested = label[1..];
                            const inner = arg(&nested);
                            label = (try inlineText(a, inner, nested, terminal)) orelse label;
                        }
                    }
                }
                if (insert_space) try w.writeAll(if (terminal) ".sp\n" else ".sp 0.4v\n");
                if (!terminal) {
                    const base = if (indent == 5) "3.6m" else try std.fmt.allocPrint(a, "{d}n", .{indent});
                    try w.print(".ne 1.1v\n.in {s}+{s}\n", .{ base, tag_width });
                    if (label.len > 0 or eq(cmd, "HP")) try w.print(".ti {s}\n", .{base});
                    if (label.len > 0) {
                        try w.print(".nr ]w \\w\x06{s}\x06u\n.ie \\n(]wu+3p<{s} \\&{s}\\h\x07|{s}\x07\\c\n", .{ label, tag_width, label, tag_width });
                        try w.print(".el \\&{s}\n", .{label});
                        try w.print(".if !\\n(]wu+3p<{s} .br\n", .{tag_width});
                    }
                    heading = false;
                    continue;
                }
                try w.print(".in {d}n\n", .{indent + width});
                if (label.len > 0 or eq(cmd, "HP")) try w.print(".ti {d}n\n", .{indent});
                if (label.len > 0) {
                    try w.print("\\&{s}", .{label});
                    const used = terminalWidth(label);
                    if (used >= width) try w.writeAll("\n.br\n") else {
                        for (used..width) |_| try w.writeByte(' ');
                        try w.writeAll("\\c\n");
                    }
                }
                heading = false;
                continue;
            }
            if (eq(cmd, "EX") or eq(cmd, "EE")) {
                if (terminal) {
                    try w.writeAll(if (eq(cmd, "EX")) ".nf\n" else ".fi\n");
                } else try w.writeAll(if (eq(cmd, "EX")) ".ft 5\n.nf\n" else ".ft 1\n.fi\n");
                continue;
            }
            if (eq(cmd, "SM")) {
                if (rest.len != 0) try w.print("{s}\n", .{rest});
                continue;
            }
            // Only spaces separate macro arguments after the request's
            // first delimiter. Keep literal tabs through argument parsing.
            const raw_args = line[@min(line.len, cmd.len + 2)..];
            if (try inlineText(a, cmd, raw_args, terminal)) |str| {
                if (str.len == 0 and cmd.len == 1) font_next = if (cmd[0] == 'I') '2' else '5';
                if (terminal and str.len != 0) try w.writeAll(".nh\n");
                if (str.len != 0) {
                    if (starts(cmd, "B") or starts(cmd, "L") or (cmd.len == 2 and !eq(cmd, "MR") and !eq(cmd, "HR"))) try w.writeAll("\\%");
                    try w.print("\\&{s}", .{str});
                    if (eq(cmd, "I") or eq(cmd, "B")) {
                        // tmac.an separates all six argument slots with spaces.
                        // Empty slots suppress sentence spacing without adding
                        // an invisible word after a trailing font change.
                        if (terminal) {
                            var tail = raw_args;
                            _ = macroArg(&tail);
                            for (1..6) |_| {
                                if (tail.len == 0) try w.writeByte(' ');
                                _ = macroArg(&tail);
                            }
                        } else try w.writeAll("\\&");
                    }
                    try w.writeByte('\n');
                    heading = false;
                }
                if (terminal) try w.writeAll(".hy 14\n");
                continue;
            }
            if (heading and eq(cmd, "sp")) continue;
            try w.print("{s}\n", .{line});
        }
        page.body = if (terminal) try plainText(a, output.written()) else output.written();
        return page;
    }
    pub fn plainText(a: Allocator, input: Str) !Str {
        // The man macros disable terminal overstriking for inline fonts.
        var plain = Io.Writer.Allocating.init(a);
        var text = input;
        while (text.len > 0) {
            if (starts(text, "\\f") and text.len > 2) {
                text = text[@min(text.len, if (text[2] == '(') @as(usize, 5) else 3)..];
            } else {
                try plain.writer.writeByte(text[0]);
                text = text[1..];
            }
        }
        return plain.written();
    }
    fn banner(w: *Io.Writer, left: Str, middle: Str, right: Str) !void {
        var buf: [70]u8 = @splat(' ');
        const first = @min(65, left.len);
        @memcpy(buf[5..][0..first], left[0..first]);
        const center = @min(65, middle.len);
        @memcpy(buf[5 + (65 - center) / 2 ..][0..center], middle[0..center]);
        const last = @min(65, right.len);
        @memcpy(buf[70 - last ..], right[0..last]);
        try w.print("{s}\n", .{std.mem.trimEnd(u8, &buf, " ")});
    }
    pub fn decorate(p: Page, io: Io, a: Allocator, body: Str, compact: bool, already_flushed: bool, dest: *Io.Writer, selection: ?*@import("troff/pagelist.zig")) !void {
        const date = @import("calendar.zig").DosTime.pack(io, null, Io.Timestamp.now(io, .real).toSeconds()).date;
        const stamp = try std.fmt.allocPrint(a, "(printed {d}/{d}/{d:0>2})", .{ (date >> 5) & 15, date & 31, (1980 + (date >> 9)) % 100 });
        var rest = std.mem.trim(u8, body, "\n");
        var number: usize = 1;
        var buf: [256]u8 = undefined;
        var discard = Io.Writer.Discarding.init(&buf);
        while (true) {
            // Terminal manual pages acquire page numbers only here.
            if (selection) |list| list.start(@intCast(number));
            const out = if (selection == null or selection.?.printing) dest else &discard.writer;
            try out.writeAll(if (compact) "\n" else "\n\n\n");
            try banner(out, p.title, p.subtitle, p.title);
            const first = number == 1 and !p.preamble;
            try out.writeAll(if (compact) "\n" else if (first) "\n\n\n\n\n" else "\n\n\n");
            const capacity: usize = if (first) 50 else 52;
            var n: usize = 0;
            var blank = false;
            while (rest.len > 0 and (compact or n < capacity)) {
                const stop = std.mem.findScalar(u8, rest, '\n') orelse rest.len;
                const line = rest[0..stop];
                rest = rest[@min(rest.len, stop + 1)..];
                if (compact and line.len == 0 and blank) continue;
                blank = line.len == 0;
                try out.print("{s}\n", .{line});
                n += 1;
            }
            if (compact) {
                if (!blank) try out.writeByte('\n');
            } else {
                const trailing: usize = if (number > 1 and n == 0) 0 else 3;
                for (n..capacity + trailing) |_| try out.writeByte('\n');
            }
            try banner(out, try std.fmt.allocPrint(a, "Page {d}", .{number}), p.manual, stamp);
            try out.writeAll(if (compact) "\n" else if (number > 1 and n == 0) "\n\n\n\n\n\n" else "\n\n\n");
            if (selection) |list| if (list.end(@intCast(number))) return error.PageListComplete;
            rest = std.mem.trimStart(u8, rest, "\n");
            if (rest.len == 0 and (compact or !already_flushed or n < capacity)) break;
            number += 1;
        }
    }
};
test "manual headings, literal punctuation and cross references" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const p = try Page.parse(arena.allocator(), ".TH SAMPLE 1\n.SH NAME\n.LR \"word pair\" .\n.MR echo 1 ,\n", true);
    try std.testing.expectEqualStrings("SAMPLE(1)", p.title);
    try std.testing.expect(std.mem.find(u8, p.body, "\x60word pair'.") != null);
    try std.testing.expect(std.mem.find(u8, p.body, "echo(1),") != null);
}
