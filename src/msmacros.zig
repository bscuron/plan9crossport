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
pub const Manuscript = struct {
    body: Str,
    footer: Str,
    pub fn parse(io: Io, a: Allocator, input: Str, terminal: bool, html: bool) !Manuscript {
        var buffer = Io.Writer.Allocating.init(a);
        const out = &buffer.writer;
        var lines = std.mem.splitScalar(u8, input, '\n');
        var headings: [8]usize = @splat(0);
        var first = true;
        var title = false;
        var active = false;
        var stamp: ?Str = null;
        var continued = false;
        if (!html) try out.writeAll(".sp 1i\n");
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
            if (eq(cmd, "DA") or eq(cmd, "ND")) {
                stamp = if (args.len != 0) args else if (eq(cmd, "ND")) "" else try date(io, a);
                continue;
            }
            if (eq(cmd, "TL") or eq(cmd, "AU") or eq(cmd, "AI")) {
                active = true;
                title = true;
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
                if (!first) try out.writeAll(".sp\n");
                try out.writeAll(if (terminal) ".ft 4\n" else ".ft B\n");
                if (eq(cmd, "NH")) {
                    const level = std.math.clamp(std.fmt.parseInt(usize, args, 10) catch 1, 1, headings.len);
                    headings[level - 1] += 1;
                    @memset(headings[level..], 0);
                    for (headings[0..level], 0..) |v, i| {
                        if (i > 0) try out.writeByte('.');
                        try out.print("{d}", .{v});
                    }
                    try out.writeAll(if (level == 1) ".  " else "  ");
                }
                const label = if (eq(cmd, "SH") and args.len > 0) args else lines.next() orelse "";
                try out.print("{s}\n.br\n.ft R\n", .{label});
                first = false;
                continue;
            }
            if (eq(cmd, "PP") or eq(cmd, "LP") or eq(cmd, "IP") or eq(cmd, "QP")) {
                active = true;
                try out.writeAll(".br\n.fi\n.in 0\n");
                if (title) {
                    try out.writeAll(if (terminal) ".sp 5\n" else ".sp 486u\n");
                    title = false;
                } else if (!first or html) {
                    try out.writeAll(if (terminal) ".sp 1\n" else ".sp 36u\n");
                }
                if (first and html) try out.writeAll(".sp 360u\n");
                if (eq(cmd, "PP")) try out.writeAll(".ti 5n\n");
                if (eq(cmd, "QP")) try out.writeAll(".in 5n\n");
                if (eq(cmd, "IP")) {
                    var fields = std.mem.tokenizeAny(u8, args, " \t");
                    const tag = fields.next() orelse "";
                    const width = std.fmt.parseInt(u16, fields.next() orelse "", 10) catch 5;
                    try out.print(".in {d}n\n.ti 0\n.ta {d}n\n{s}\t\\c\n", .{ width, width, tag });
                }
                first = false;
                continue;
            }
            if (eq(cmd, "B") or eq(cmd, "I") or eq(cmd, "R") or eq(cmd, "CW")) {
                const face: u8 = if (cmd.len == 1) cmd[0] else '5';
                if (args.len == 0) try out.print(".ft {c}\n", .{face}) else try out.print("\\f{c}{s}\\fP\n", .{ face, std.mem.trim(u8, args, "\"") });
                continue;
            }
            if (eq(cmd, "DS") or eq(cmd, "LD") or eq(cmd, "ID") or eq(cmd, "CD")) {
                active = true;
                try out.writeAll(if (terminal) ".sp\n.nf\n" else ".sp 60u\n.nf\n");
                if (!eq(args, "L") and !eq(cmd, "LD")) try out.writeAll(if (terminal) ".in 8n\n" else ".in 0.5i\n");
                if (eq(cmd, "CD") or eq(args, "C")) try out.writeAll(".ce 1000\n");
                continue;
            }
            if (eq(cmd, "DE")) {
                try out.writeAll(if (terminal) ".ce 0\n.fi\n.in 0\n.sp\n" else ".ce 0\n.fi\n.in 0\n.sp 60u\n");
                continue;
            }
            if (eq(cmd, "QS") or eq(cmd, "RS")) {
                try out.writeAll(".in +5n\n");
                continue;
            }
            if (eq(cmd, "QE") or eq(cmd, "RE")) {
                try out.writeAll(".in -5n\n");
                continue;
            }
            if (eq(cmd, "AB")) {
                try out.writeAll(".sp\n.ce\nABSTRACT\n.sp\n.in 5n\n");
                continue;
            }
            if (eq(cmd, "AE")) {
                try out.writeAll(".in 0\n.sp\n");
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
        return .{ .body = buffer.written(), .footer = if (active and terminal) stamp orelse try date(io, a) else "" };
    }
};
