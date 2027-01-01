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
// The htmlroff manuscript package diverts title, author and affiliation
// lines until BG. TX and AX then replay them before the first body text.
const HtmlTitle = struct {
    const Author = struct {
        name: Io.Writer.Allocating,
        affiliation: ?Io.Writer.Allocating = null,
    };
    title: ?Io.Writer.Allocating = null,
    abstract: ?Io.Writer.Allocating = null,
    authors: [9]Author = undefined, // AX calls A1 through A9.
    count: usize = 0,
    discard: Io.Writer.Allocating = undefined,

    fn capture(h: *HtmlTitle, a: Allocator, cmd: Str) *Io.Writer {
        if (eq(cmd, "TL")) {
            h.title = .init(a);
            return &h.title.?.writer;
        }
        if (eq(cmd, "AU")) {
            h.count += 1;
            if (h.count <= h.authors.len) {
                const author = &h.authors[h.count - 1];
                author.* = .{ .name = .init(a) };
                return &author.name.writer;
            }
        } else if (h.count > 0 and h.count <= h.authors.len) {
            const author = &h.authors[h.count - 1];
            author.affiliation = .init(a);
            return &author.affiliation.?.writer;
        }
        h.discard = .init(a);
        return &h.discard.writer;
    }

    fn beginAbstract(h: *HtmlTitle, a: Allocator, args: Str) !*Io.Writer {
        h.abstract = .init(a);
        const out = &h.abstract.?.writer;
        var rest = args;
        const label = if (args.len == 0) "ABSTRACT" else argument(&rest);
        // AB inherits the title's vertical spacing until the heading is
        // complete. Only AU restores normal justification and point size.
        if (h.title != null) {
            try out.writeAll(".vs 14\n");
            if (h.count == 0) try out.writeAll(".na\n");
        }
        if (h.count > 0) try out.writeAll(".nf\n");
        if (!eq(label, "no") and !eq(label, "-")) try out.print(".ce 1\n.ft 2\n{s}\n.sp\n", .{label});
        try out.writeAll(".ce 0\n.fi\n.ft 1\n.in 360u\n.ll 3960u\n.ps 10\n.vs 12\n.ti +5n\n");
        return out;
    }

    fn emit(h: *HtmlTitle, out: *Io.Writer) !void {
        if (h.title == null and h.count == 0 and h.abstract == null) return;
        // Diversions use the spacing in force when captured, while the
        // blank lines around them use TX or AX's spacing on replay.
        try out.writeAll(".wh 0\n.ll 4320u\n.ce 1000\n");
        if (h.title) |*title| {
            try out.writeAll(".sp 360u\n.ft 3\n.ps 12\n.vs 15\n\n.vs 14\n");
            try out.writeAll(title.written());
            try out.writeAll(".vs 15\n\n");
        }
        for (h.authors[0..@min(h.count, h.authors.len)], 0..) |*author, i| {
            if (i == 0) try out.writeAll(".ps 10\n.vs 12\n.sp\n");
            try out.writeAll(".ll 4320u\n.ft 2\n");
            if (h.title != null) try out.writeAll(".vs 14\n");
            try out.writeAll(author.name.written());
            try out.writeAll(".vs 12\n\n");
            if (i == 0 and (h.count > 1 or author.affiliation != null)) try out.writeAll(".sp 0.5\n");
            if (author.affiliation) |*affiliation| {
                try out.writeAll(".ft 1\n");
                if (h.title != null) try out.writeAll(".vs 14\n");
                try out.writeAll(affiliation.written());
                try out.writeAll(".vs 12\n\n");
            }
        }
        if (h.abstract == null) try out.writeAll("\n");
        if (h.count == 1 and h.authors[0].affiliation == null) try out.writeAll(".sp 0.5\n");
        if (h.title != null) try out.writeAll(".sp 2\n");
        if (h.abstract) |*abstract| {
            try out.writeAll(abstract.written());
            try out.writeAll(".br\n.ad b\n.in 0\n.ll 4320u\n");
            if (h.title != null and h.count == 0) try out.writeAll(".vs 15\n");
            try out.writeAll("\n");
        }
        if (h.title != null) try out.writeAll(".sp\n");
        try out.writeAll(".ce 0\n.ps 10\n.ft 1\n.vs 12\n.wh 0 NP\n");
    }
};

// DS uses a keep diversion, while ID, LD and CD write directly.
// A block display adds a nested diversion for the block itself.
const HtmlDisplay = struct {
    block: bool = false,
    depth: usize = 0,
    floating: bool = false,
    has_note: bool = false,
    no_fill: bool = false,
    queued: bool = false,

    fn beginKeep(d: *HtmlDisplay, out: *Io.Writer, floating: bool) !void {
        // tmac.skeep only starts a diversion at the outermost KS/KF.
        d.depth += 1;
        if (d.depth > 1) return;
        d.floating = floating;
        if (floating) try out.writeAll(".ps 10\n");
        try out.writeAll(".br\n.nr kF \\n(.f\n.ll 4320u\n.ps 10\n.vs 12\n.di KK\n");
    }
    fn endKeep(d: *HtmlDisplay, out: *Io.Writer) !void {
        if (d.depth == 0) return;
        d.depth -= 1;
        if (d.depth != 0) return;
        // Replay the formatted keep with the initial vertical spacing
        // of environment 2, then return to the manuscript font.
        try out.writeAll(".di\n");
        // FK increases dn by one line at the first footnote. With no
        // page trap in htmlroff this makes the keep exceed the remaining
        // space. RQ breaks before a fixed keep or queues a floating one.
        if (d.has_note and d.floating) {
            try out.writeAll(".nf\n.da KJ\n\\!.KD \\n(dn 0\n.KK\n.di\n");
            if (!d.queued) {
                // EM triggers the page header at EOF and XK replays KJ.
                try out.writeAll(".de EM\n\\&\\c\n.ps 10\n.ft 1\n.ps 10\n.ft 1\n.sp 360u\n.nf\n.vs 12u\n.KJ\n..\n.em EM\n");
                d.queued = true;
            }
            if (!d.no_fill) try out.writeAll(".fi\n");
        } else {
            if (d.has_note) try out.writeAll(".sp 11i\n");
            try out.writeAll(".vs 12u\n.KK\n.vs 12\n");
        }
        if (d.no_fill) try out.writeAll(".nf\n");
        try out.writeAll(".rm KK\n.ft \\n(kF\n");
    }
    fn begin(d: *HtmlDisplay, out: *Io.Writer, cmd: Str, args: Str) !void {
        var fields = args;
        const kind = if (eq(cmd, "DS")) argument(&fields) else cmd[0..1];
        if (eq(cmd, "DS")) try d.beginKeep(out, false);
        d.block = eq(kind, "B");
        try out.writeAll(".nf\n.nr OI \\n(.i\n");
        if (kind.len == 0 or eq(kind, "I") or eq(kind, "C") or eq(kind, "L") or d.block) try out.writeAll(".sp 60u\n");
        if (kind.len == 0 or eq(kind, "I")) {
            const indent = argument(&fields);
            if (indent.len == 0 or eq(indent, "I")) try out.writeAll(".in +0.5i\n") else try out.print(".in +{s}n\n", .{indent});
        } else if (eq(kind, "C")) try out.writeAll(".ce 1000\n");
        if (d.block) try out.writeAll(".di DD\n");
        if (eq(cmd, "DS")) try out.writeAll(".ft 1\n.ps 10\n.vs 12\n");
    }
    fn end(d: *HtmlDisplay, out: *Io.Writer) !void {
        try out.writeAll(".ce 0\n");
        if (d.block) try out.writeAll(".di\n.DD\n");
        d.block = false;
        try out.writeAll(".in \\n(OIu\n");
        try d.endKeep(out);
        try out.writeAll(".sp 60u\n.fi\n");
    }
};

pub const Manuscript = struct {
    body: Str,
    running: Running,
    pub fn parse(io: Io, a: Allocator, input: Str, terminal: bool, html: bool) !Manuscript {
        var buffer = Io.Writer.Allocating.init(a);
        var out = &buffer.writer;
        var header = HtmlTitle{};
        var body_started = false;
        var in_abstract = false;
        var footnote = false;
        var note_count: usize = 0;
        var display = HtmlDisplay{};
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
        var quotes: usize = 0;
        var item = false;
        if (terminal) try out.writeAll(".uf 4\n");
        // tmac.s installs NP at page position zero. In htmlroff this runs
        // on the first text, after any spacing and temporary indent requests.
        if (html) try out.writeAll(".ft 1\n.ll 3960u\n.de NP\n.sp 360u\n.ti 0\n..\n.wh 0 NP\n");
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
            const heading = eq(cmd, "SH") or eq(cmd, "NH");
            const paragraph = eq(cmd, "PP") or eq(cmd, "LP") or eq(cmd, "IP") or eq(cmd, "QP") or (html and (eq(cmd, "IE") or eq(cmd, "QS") or eq(cmd, "QE")));
            if (html and eq(cmd, "FS")) {
                // The initial FS collects title notes in FG. BG replaces
                // it with FJ, which appends body notes to FF instead.
                if (body_started and footnote) {
                    try out.writeAll(".tm Footnote within footnote-illegal.\n.ab\n");
                    break;
                }
                footnote = true;
                if (body_started) {
                    note_count += 1;
                    try out.writeAll(".ce 0\n.nr IB \\n(.i\n.ll 3960u\n.da FF\n.nr IF 1\n.nr XX +1\n");
                    if (note_count == 1) try out.writeAll("\\l'1i'\n.br\n");
                } else {
                    // A footnote splits a title or author diversion into
                    // two chunks. TX/AX replay the intervening newline.
                    if (out != &buffer.writer) {
                        try out.writeAll(if (header.title != null and header.count == 0) ".vs 15\n\n" else ".vs 12\n\n");
                        if (header.title != null) try out.writeAll(".vs 14\n");
                    }
                    try out.writeAll(".br\n.ll 3960u\n.da FG\n");
                }
                continue;
            }
            if (html and eq(cmd, "FE")) {
                if (body_started and footnote) {
                    if (note_count == 1) try out.writeAll(".nr dn +\\n(.v\n");
                    display.has_note = true;
                    if (display.depth > 0) display.no_fill = true;
                    try out.writeAll(".br\n.nr IF 0\n.di\n.in \\n(IBu\n");
                } else try out.writeAll(".br\n.di\n");
                footnote = false;
                continue;
            }
            if (html and !body_started and eq(cmd, "AB")) {
                out = try header.beginAbstract(a, args);
                in_abstract = true;
                continue;
            }
            if (in_abstract) {
                if (eq(cmd, "AE")) {
                    out = &buffer.writer;
                    try out.writeAll(".ll 4320u\n");
                    if (header.title != null and header.count == 0) try out.writeAll(".na\n");
                    in_abstract = false;
                    continue;
                }
                if (eq(cmd, "PP") or eq(cmd, "LP")) {
                    try out.writeAll(if (eq(cmd, "PP")) ".ps 10\n.ft 1\n.sp 36u\n.ti +5n\n" else ".ti 360u\n.ps 10\n.ft 1\n.sp 36u\n");
                    continue;
                }
            }
            if (html and display.depth > 0 and (eq(cmd, "PP") or eq(cmd, "LP"))) {
                try out.writeAll(if (eq(cmd, "PP")) ".ps 10\n.ft 1\n.sp 36u\n.ti +5n\n" else ".ti \\n(.iu\n.ps 10\n.ft 1\n.sp 36u\n");
                continue;
            }
            if (html and !body_started and !in_abstract and (heading or paragraph or eq(cmd, "RS"))) {
                body_started = true;
                out = &buffer.writer;
                try header.emit(out);
            }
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
                if (html) {
                    if (!body_started) {
                        out = header.capture(a, cmd);
                    } else if (eq(cmd, "TL")) {
                        try out.writeAll(".ft 3\n.sp\n.ce 100\n.ps +2\n");
                    } else if (eq(cmd, "AU")) {
                        try out.writeAll(".ft 2\n.ce 100\n.sp\n.ps 10\n");
                    } else try out.writeAll(".ft 1\n.ce 100\n.sp 0.5\n.ps 10\n");
                    continue;
                }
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
            if (heading) {
                active = true;
                try out.writeAll(".br\n.in 0\n");
                if (title and terminal) {
                    try out.print(".sp {d}\n", .{title_after});
                    title = false;
                } else if (!first or html) try out.writeAll(".sp\n");
                if (html) {
                    const indent = base + quotes * 5;
                    try out.print(".ce 0\n.ps 10\n.ll 4320u\n.in {d}n\n.ti {d}n\n", .{ indent, indent });
                }
                try out.writeAll(if (terminal) ".ul\n" else ".ft B\n");
                if (eq(cmd, "NH")) {
                    const depth = std.math.clamp(std.fmt.parseInt(usize, args, 10) catch 1, 1, headings.len);
                    if (html and eq(args, "0")) headings[0] = 0;
                    headings[depth - 1] += 1;
                    @memset(headings[depth..], 0);
                    const visible = if (html) @min(5, depth) else depth;
                    for (headings[0..visible], 0..) |v, i| {
                        if (i > 0) try out.writeByte('.');
                        try out.print("{d}", .{v});
                    }
                    try out.writeAll(if (html) ".\n" else ".  ");
                }
                // SH and NH set a font for the following input until RT.
                if (html) continue;
                const label = if (eq(cmd, "SH") and args.len > 0) args else lines.next() orelse "";
                try out.print("{s}\n.br\n.ft R\n", .{label});
                first = false;
                continue;
            }
            if (paragraph) {
                active = true;
                item = eq(cmd, "IP");
                display.no_fill = false;
                if (html and eq(cmd, "QE")) quotes -|= 1;
                try out.print(".br\n.fi\n.ul 0\n.in {d}n\n", .{base});
                if (title) {
                    if (terminal) try out.print(".sp {d}\n", .{title_after}) else try out.writeAll(".sp 486u\n");
                    title = false;
                } else if (!first or html) {
                    try out.writeAll(if (terminal) ".sp 1\n" else ".sp 36u\n");
                }
                if (html) {
                    try out.writeAll(".ce 0\n.ps 10\n.ft 1\n.ll 4320u\n");
                    const indent = base + quotes * 5;
                    if (quotes > 0) try out.print(".in {d}n\n", .{indent});
                    // QS calls LP before changing margins. Each LP resets
                    // the line length but retains the current left indent.
                    if (!item and !eq(cmd, "PP")) try out.print(".ti {d}n\n", .{indent});
                    if (eq(cmd, "QS")) {
                        quotes += 1;
                        try out.writeAll(".in +5n\n.ll -5n\n");
                    }
                }
                if (eq(cmd, "PP")) try out.writeAll(".ti +5n\n");
                if (eq(cmd, "QP")) {
                    if (html) {
                        try out.print(".in +5n\n.ll -5n\n.ti {d}n\n", .{base + quotes * 5 + 5});
                    } else try out.writeAll(".in 5n\n");
                }
                if (eq(cmd, "IP")) {
                    var fields = args;
                    const tag = argument(&fields);
                    item_width = std.fmt.parseInt(u16, argument(&fields), 10) catch item_width;
                    if (html) {
                        try out.print(".in +{d}n\n", .{item_width});
                        if (args.len > 0) try out.print(".ti {d}n\n\\&{s}\t\\c\n", .{ base, tag });
                    } else try out.print(".in {d}n\n.ti {d}n\n.ta {d}n\n{s}\t\\c\n", .{ base + item_width, base, item_width, tag });
                }
                first = false;
                continue;
            }
            if (html and (eq(cmd, "SM") or eq(cmd, "LG") or eq(cmd, "NL"))) {
                if (eq(cmd, "SM") and args.len > 0) {
                    var rest = args;
                    const word = argument(&rest);
                    const suffix = argument(&rest);
                    const prefix = argument(&rest);
                    try out.print("\\&{s}\\s-2{s}\\s0{s}\n", .{ prefix, word, suffix });
                } else try out.writeAll(if (eq(cmd, "SM")) ".ps -2\n" else if (eq(cmd, "LG")) ".ps +2\n" else ".ps 10\n");
                continue;
            }
            if (eq(cmd, "B") or eq(cmd, "I") or eq(cmd, "R") or eq(cmd, "CW") or eq(cmd, "BI")) {
                var rest = args;
                const word = argument(&rest);
                const suffix = argument(&rest);
                const prefix = argument(&rest);
                if (html) {
                    try out.writeAll(".nr PQ \\n(.f\n");
                    if (eq(cmd, "R")) {
                        try out.writeAll(".ft 1\n");
                        if (args.len > 0) try out.print("\\&{s}\\f\\n(PQ{s}\n", .{ word, suffix });
                    } else if (args.len == 0 or (word.len == 0 and !eq(cmd, "CW"))) {
                        try out.print(".ft {s}\n", .{cmd});
                    } else if (eq(cmd, "CW")) {
                        try out.print("\\%\\&{s}\\f(CW{s}\\f\\n(PQ\\&{s}\n", .{ prefix, word, suffix });
                    } else {
                        const face: u8 = if (eq(cmd, "B")) '3' else if (eq(cmd, "I")) '2' else '4';
                        try out.print("\\&{s}\\f{c}{s}\\f\\n(PQ{s}\n", .{ prefix, face, word, suffix });
                    }
                    continue;
                }
                if (terminal and !eq(cmd, "R")) {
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
            if (eq(cmd, "DS") or eq(cmd, "LD") or eq(cmd, "ID") or eq(cmd, "CD") or (html and eq(cmd, "BD"))) {
                if (html) {
                    try display.begin(out, cmd, args);
                    continue;
                }
                active = true;
                try out.writeAll(if (terminal) ".sp\n.nf\n" else ".sp 60u\n.nf\n");
                if (!eq(args, "L") and !eq(cmd, "LD") and !eq(args, "C") and !eq(cmd, "CD")) try out.writeAll(if (terminal) ".in 8n\n" else ".in 0.5i\n");
                if (eq(cmd, "CD") or eq(args, "C")) try out.writeAll(".ce 1000\n");
                continue;
            }
            if (eq(cmd, "DE")) {
                if (html) {
                    try display.end(out);
                    continue;
                }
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
                if (html) try out.writeAll(".br\n.ft 1\n.ll 4320u\n");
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
                if (html) try out.writeAll(".br\n.ft 1\n.ll 4320u\n");
                if (eq(cmd, "QE")) try out.writeAll(".sp\n");
                continue;
            }
            if (eq(cmd, "AB")) {
                if (html) {
                    try out.writeAll(".br\n.ce 1\n.sp\nABSTRACT\n.sp\n.sp\n.in +360u\n.ll -360u\n");
                } else if (terminal) {
                    if (title) try out.print(".sp {d}\n", .{title_after - 3});
                    try out.writeAll(".ft 4\n.ce\nABSTRACT\n.ft R\n.sp\n.in 10n\n.ll 50n\n");
                    first = false;
                    active = true;
                } else try out.writeAll(".sp\n.ce\nABSTRACT\n.sp\n.in 5n\n");
                continue;
            }
            if (eq(cmd, "AE")) {
                if (html) {
                    try out.writeAll(".br\n.in 0\n.ll 4320u\n.vs 12\n");
                } else if (terminal) {
                    try out.writeAll(".in 0\n.ll 60n\n");
                    if (title) try out.writeAll(".sp 2\n");
                    title = false;
                } else try out.writeAll(".in 0\n.sp\n");
                continue;
            }
            if (eq(cmd, "KS") or eq(cmd, "KF")) {
                if (html) {
                    try display.beginKeep(out, eq(cmd, "KF"));
                    continue;
                }
                continued = true;
                continue;
            }
            if (html and eq(cmd, "KE")) {
                try display.endKeep(out);
                continue;
            }
            if (eq(cmd, "KE") and continued) {
                continued = false;
                continue;
            }
            try out.print("{s}\n", .{line});
        }
        // When a title diversion remains open, the end-of-input spacer
        // is also diverted and never appears in the document.
        if (footnote and body_started) try out.writeAll(".ab Missing .FE somewhere\n");
        if (in_abstract) try buffer.writer.writeAll(".tm Syntax error: no .AE\n");
        if (html and out != &buffer.writer) try buffer.writer.writeAll(".ns\n");
        if (active and terminal and running.footer[1].len == 0) running.footer[1] = stamp orelse try date(io, a);
        return .{ .body = buffer.written(), .running = running };
    }
};
