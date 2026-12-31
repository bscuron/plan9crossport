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
        return try std.fmt.allocPrint(a, "{s}({s}){s}", .{ page, sec, suffix });
    }
    if (eq(cmd, "HR")) {
        const url = macroArg(&rest);
        const label = macroArg(&rest);
        const suffix = macroArg(&rest);
        const prefix = macroArg(&rest);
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
    if (!terminal and cmd.len == 1) return try std.fmt.allocPrint(a, "\\f{c}{s}\\fP", .{ if (cmd[0] == 'L') @as(u8, '5') else cmd[0], all });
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
    title: Str = "",
    subtitle: Str = "",
    manual: Str = "Plan 9",
    body: Str = "",
    pub fn parse(a: Allocator, raw: Str, terminal: bool) !Page {
        var page = Page{};
        var output = Io.Writer.Allocating.init(a);
        const w = &output.writer;
        try w.writeAll(".na\n.in 5n\n.nr PD 1\n");
        var lines = std.mem.splitScalar(u8, raw, '\n');
        var heading = false;
        var indent: usize = 5;
        var width: usize = 5;
        var paragraph_space = true;
        var before: [32]usize = undefined;
        var widths: [32]usize = undefined;
        var registers: std.StringHashMapUnmanaged(usize) = .empty;
        var level: usize = 0;
        var definition_heading: ?bool = null;
        var section = false;
        var font_next = false;
        while (lines.next()) |source| {
            var line = source;
            if (line.len == 0 and lines.index == null) break;
            if (starts(line, ".\\\"") or starts(line, ".lf ")) continue;
            const font_line = font_next;
            font_next = false;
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
                if (font_line and line.len > 0 and line[0] == '\t') try w.writeAll(".br\n");
                try w.print("{s}\n", .{line});
                heading = false;
                continue;
            }
            var rest = trim(line[1..]);
            const cmd = arg(&rest);
            if (eq(cmd, "TH")) {
                const title = arg(&rest);
                const number = arg(&rest);
                page.title = try std.fmt.allocPrint(a, "{s}({s})", .{ title, number });
                const date = arg(&rest);
                if (date.len != 0) page.subtitle = try std.fmt.allocPrint(a, "({s})", .{date});
                const manual = arg(&rest);
                if (manual.len != 0) page.manual = manual;
                if (terminal) try w.writeAll(".in 9n\n");
                if (!terminal) try w.print(".ce\n{s}\n", .{page.title});
                continue;
            }
            if (eq(cmd, "SH") or eq(cmd, "SS")) {
                section = true;
                indent = 5;
                width = 5;
                paragraph_space = true;
                try w.writeAll(".nr PD 1\n");
                level = 0;
                if (!heading) try w.writeAll(".fi\n.in 5n\n.sp\n") else try w.writeAll(".fi\n.in 5n\n");
                try w.print(".ti {d}n\n\\&{s}\n.br\n", .{ if (eq(cmd, "SS")) @as(usize, 3) else 0, try args(a, rest, " ") });
                heading = true;
                try w.writeAll(".ns\n");
                continue;
            }
            if (starts(cmd, "PP") or eq(cmd, "P") or eq(cmd, "LP")) {
                width = 5;
                try w.print(".in {d}n\n", .{indent});
                if (definition_heading != null) {
                    // A custom macro reads the paragraph distance at invocation.
                    try w.writeAll(".sp \\\\n(PD\n");
                } else if (!heading and paragraph_space) try w.writeAll(".sp\n");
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
                try w.print(".in {d}n\n", .{indent});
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
                width = if (starts(rest, "\\n(") and rest.len >= 5) registers.get(rest[3..5]) orelse width else tagWidth(if (starts(rest, "\\w")) rest else arg(&rest), width);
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
                if (insert_space) try w.writeAll(".sp\n");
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
                try w.writeAll(if (eq(cmd, "EX")) ".nf\n" else ".fi\n");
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
                font_next = str.len == 0 and cmd.len == 1;
                if (terminal and str.len != 0) try w.writeAll(".nh\n");
                if (str.len != 0) {
                    if (starts(cmd, "B") or starts(cmd, "L") or (cmd.len == 2 and !eq(cmd, "MR") and !eq(cmd, "HR"))) try w.writeAll("\\%");
                    try w.print("\\&{s}{s}\n", .{ str, if (cmd.len == 1 and !eq(cmd, "L")) @as(Str, "\\&") else "" });
                    heading = false;
                }
                if (terminal) try w.writeAll(".hy 14\n");
                continue;
            }
            if (heading and eq(cmd, "sp")) continue;
            try w.print("{s}\n", .{line});
        }
        page.body = output.written();
        if (terminal) {
            // The man macros disable terminal overstriking for inline fonts.
            var plain = Io.Writer.Allocating.init(a);
            var text = page.body;
            while (text.len > 0) {
                if (starts(text, "\\f") and text.len > 2) {
                    text = text[@min(text.len, if (text[2] == '(') @as(usize, 5) else 3)..];
                } else {
                    try plain.writer.writeByte(text[0]);
                    text = text[1..];
                }
            }
            page.body = plain.written();
        }
        return page;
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
    pub fn decorate(p: Page, io: Io, a: Allocator, body: Str, compact: bool, already_flushed: bool, out: *Io.Writer) !void {
        const date = @import("calendar.zig").DosTime.pack(io, null, Io.Timestamp.now(io, .real).toSeconds()).date;
        const stamp = try std.fmt.allocPrint(a, "(printed {d}/{d}/{d:0>2})", .{ (date >> 5) & 15, date & 31, (1980 + (date >> 9)) % 100 });
        var rest = std.mem.trim(u8, body, "\n");
        var number: usize = 1;
        while (true) {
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
