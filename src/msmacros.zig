// Common manuscript requests lowered to primitive roff input.
const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const Allocator = std.mem.Allocator;
fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}
fn date(io: Io, a: Allocator) !Str {
    const calendar = @import("calendar.zig");
    const d = calendar.DosTime.pack(io, null, Io.Timestamp.now(io, .real).toSeconds()).date;
    return std.fmt.allocPrint(a, "{s} {d}, {d}", .{ calendar.months[((d >> 5) & 15) - 1], d & 31, 1980 + (d >> 9) });
}
fn argument(rest: *Str) Str {
    var s = std.mem.trimStart(u8, rest.*, " \t");
    const quote = s.len > 0 and s[0] == '"';
    if (quote) s = s[1..];
    const stop = std.mem.findAny(u8, s, if (quote) "\"" else " \t") orelse s.len;
    rest.* = s[@min(stop + 1, s.len)..];
    return s[0..stop];
}
pub const Running = struct {
    header: [3]Str = .{ "", "- % -", "" },
    footer: [3]Str = @splat(""),

    pub fn line(fields: [3]Str, a: Allocator, page: i64, out: *Io.Writer) !void {
        var buf: [24]u8 = undefined;
        const number = try std.fmt.bufPrint(&buf, "{d}", .{page});
        var column: usize = 0;
        for (fields, 0..) |field, i| {
            if (field.len == 0) continue;
            const value = if (std.mem.findScalar(u8, field, '%') != null) try std.mem.replaceOwned(u8, a, field, "%", number) else field;
            const width = std.unicode.utf8CountCodepoints(value) catch value.len;
            const start = (60 -| width) * i / 2;
            while (column < start) : (column += 1) try out.writeByte(' ');
            try out.writeAll(value);
            column += width;
        }
        try out.writeByte('\n');
    }
};
pub const Manuscript = struct {
    body: Str,
    running: Running,
    pub fn parse(io: Io, a: Allocator, input: Str, terminal: bool, html: bool) !Manuscript {
        var buffer = Io.Writer.Allocating.init(a);
        const out = &buffer.writer;
        var lines = std.mem.splitScalar(u8, input, '\n');
        var headings: [8]usize = @splat(0);
        var first = true;
        var title = false;
        var active = false;
        var stamp: ?Str = null;
        var running = Running{};
        var title_after: usize = 5;
        var base: usize = 0;
        var item_width: usize = 5;
        var parents: [64]usize = undefined;
        var level: usize = 0;
        var item = false;
        if (terminal) try out.writeAll(".uf 4\n");
        var continued = false;
        if (!html and !terminal) try out.writeAll(".sp 1i\n");
        while (lines.next()) |line| {
            if (line.len == 0 and lines.index == null) break;
            if (line.len == 0 or line[0] != '.') {
                try out.print("{s}\n", .{line});
                first = false;
                continue;
            }
            const n = std.mem.findAny(u8, line, " \t") orelse line.len;
            const cmd = line[1..n];
            const args = std.mem.trim(u8, line[n..], " \t");
            if (terminal and eq(cmd, "ds") and args.len >= 2) {
                const field = std.mem.findScalar(u8, "LCR", args[0]);
                if (field != null and (args[1] == 'H' or args[1] == 'F')) {
                    const text = std.mem.trimStart(u8, args[2..], " \t\"");
                    if (args[1] == 'H') running.header[field.?] = text else running.footer[field.?] = text;
                }
            }
            if (eq(cmd, "DA") or eq(cmd, "ND")) {
                stamp = if (args.len != 0) args else if (eq(cmd, "ND")) "" else try date(io, a);
                continue;
            }
            if (eq(cmd, "TL") or eq(cmd, "AU") or eq(cmd, "AI")) {
                active = true;
                title = true;
                title_after = if (eq(cmd, "AU")) 6 else 5;
                const contents = if (args.len > 0) args else lines.next() orelse "";
                if (eq(cmd, "TL")) {
                    try out.writeAll(if (terminal) ".sp 3\n" else ".sp 360u\n.ft B\n.ps 12\n.vs 15\n");
                } else {
                    try out.writeAll(if (eq(cmd, "AU")) ".sp 2\n" else ".sp 1\n");
                    if (!terminal and eq(cmd, "AU")) try out.writeAll(".ft I\n");
                }
                try out.print(".ce\n{s}\n.ft 1\n.ps 10\n.vs 12\n", .{contents});
                first = false;
                continue;
            }
            if (eq(cmd, "SH") or eq(cmd, "NH")) {
                active = true;
                try out.writeAll(".br\n.in 0\n");
                if (title and terminal) {
                    try out.print(".sp {d}\n", .{title_after});
                    title = false;
                } else if (!first) try out.writeAll(".sp\n");
                try out.writeAll(if (terminal) ".ul\n" else ".ft B\n");
                if (eq(cmd, "NH")) {
                    const depth = std.math.clamp(std.fmt.parseInt(usize, args, 10) catch 1, 1, headings.len);
                    headings[depth - 1] += 1;
                    @memset(headings[depth..], 0);
                    for (headings[0..depth], 0..) |v, i| {
                        if (i > 0) try out.writeByte('.');
                        try out.print("{d}", .{v});
                    }
                    try out.writeAll(".  ");
                }
                const label = if (eq(cmd, "SH") and args.len > 0) args else lines.next() orelse "";
                try out.print("{s}\n.br\n.ft R\n", .{label});
                first = false;
                continue;
            }
            if (eq(cmd, "PP") or eq(cmd, "LP") or eq(cmd, "IP") or eq(cmd, "QP")) {
                active = true;
                item = eq(cmd, "IP");
                try out.print(".br\n.fi\n.ul 0\n.in {d}n\n", .{base});
                if (title) {
                    if (terminal) try out.print(".sp {d}\n", .{title_after}) else try out.writeAll(".sp 486u\n");
                    title = false;
                } else if (!first or html) {
                    try out.writeAll(if (terminal) ".sp 1\n" else ".sp 36u\n");
                }
                if (first and html) try out.writeAll(".sp 360u\n");
                if (eq(cmd, "PP")) try out.writeAll(".ti +5n\n");
                if (eq(cmd, "QP")) try out.writeAll(".in 5n\n");
                if (eq(cmd, "IP")) {
                    var fields = args;
                    const tag = argument(&fields);
                    item_width = std.fmt.parseInt(u16, argument(&fields), 10) catch item_width;
                    try out.print(".in {d}n\n.ti {d}n\n.ta {d}n\n{s}\t\\c\n", .{ base + item_width, base, item_width, tag });
                }
                first = false;
                continue;
            }
            if (eq(cmd, "B") or eq(cmd, "I") or eq(cmd, "R") or eq(cmd, "CW") or eq(cmd, "BI")) {
                if (terminal and !eq(cmd, "R")) {
                    var rest = args;
                    const word = argument(&rest);
                    const suffix = argument(&rest);
                    const prefix = argument(&rest);
                    if (word.len == 0) {
                        try out.writeAll("\\&  \\c\n.ul 1000\n");
                    } else {
                        try out.print("\\&{s} \\c\n.ul\n\\&{s}\\c\n\\&{s}\n", .{ prefix, word, suffix });
                    }
                    continue;
                }
                const face: u8 = if (cmd.len == 1) cmd[0] else if (eq(cmd, "BI")) '4' else '5';
                if (args.len == 0) try out.print(".ft {c}\n", .{face}) else try out.print("\\f{c}{s}\\fP\n", .{ face, std.mem.trim(u8, args, "\"") });
                continue;
            }
            if (eq(cmd, "DS") or eq(cmd, "LD") or eq(cmd, "ID") or eq(cmd, "CD")) {
                active = true;
                try out.writeAll(if (terminal) ".sp\n.nf\n" else ".sp 60u\n.nf\n");
                if (!eq(args, "L") and !eq(cmd, "LD") and !eq(args, "C") and !eq(cmd, "CD")) try out.writeAll(if (terminal) ".in 8n\n" else ".in 0.5i\n");
                if (eq(cmd, "CD") or eq(args, "C")) try out.writeAll(".ce 1000\n");
                continue;
            }
            if (eq(cmd, "DE")) {
                try out.writeAll(if (terminal) ".ce 0\n.fi\n.in 0\n.sp\n" else ".ce 0\n.fi\n.in 0\n.sp 60u\n");
                continue;
            }
            if (eq(cmd, "QS") or eq(cmd, "RS")) {
                if (level == parents.len) return error.IndentTooDeep;
                parents[level] = base;
                level += 1;
                base += if (item) item_width else 5;
                item = false;
                item_width = 5;
                if (eq(cmd, "QS")) try out.writeAll(".sp\n");
                try out.print(".in {d}n\n", .{base});
                continue;
            }
            if (eq(cmd, "QE") or eq(cmd, "RE")) {
                if (level > 0) {
                    level -= 1;
                    base = parents[level];
                }
                try out.print(".in {d}n\n", .{base});
                if (eq(cmd, "QE")) try out.writeAll(".sp\n");
                continue;
            }
            if (eq(cmd, "AB")) {
                if (terminal) {
                    if (title) try out.print(".sp {d}\n", .{title_after - 3});
                    try out.writeAll(".ft 4\n.ce\nABSTRACT\n.ft R\n.sp\n.in 10n\n.ll 50n\n");
                    first = false;
                    active = true;
                } else try out.writeAll(".sp\n.ce\nABSTRACT\n.sp\n.in 5n\n");
                continue;
            }
            if (eq(cmd, "AE")) {
                if (terminal) {
                    try out.writeAll(".in 0\n.ll 60n\n");
                    if (title) try out.writeAll(".sp 2\n");
                    title = false;
                } else try out.writeAll(".in 0\n.sp\n");
                continue;
            }
            if (eq(cmd, "KS") or eq(cmd, "KF")) {
                continued = true;
                continue;
            }
            if (eq(cmd, "KE") and continued) {
                continued = false;
                continue;
            }
            try out.print("{s}\n", .{line});
        }
        if (active and terminal and running.footer[1].len == 0) running.footer[1] = stamp orelse try date(io, a);
        return .{ .body = buffer.written(), .running = running };
    }
};
