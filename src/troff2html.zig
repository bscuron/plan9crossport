const std = @import("std");
const utf = @import("utf.zig");
const Io = std.Io;
const Str = []const u8;
const Allocator = std.mem.Allocator;
// Character names and substitutions from Plan 9 troff2html/chars.h.
const entities = [_]struct { Str, Str }{
    .{ "\"", "&quot;" },
    .{ "&", "&amp;" },
    .{ "<", "&lt;" },
    .{ ">", "&gt;" },
    .{ "¡", "&iexcl;" },
    .{ "¢", "&cent;" },
    .{ "£", "&pound;" },
    .{ "¤", "&curren;" },
    .{ "¥", "&yen;" },
    .{ "¦", "&brvbar;" },
    .{ "§", "&sect;" },
    .{ "¨", "&uml;" },
    .{ "©", "&copy;" },
    .{ "ª", "&ordf;" },
    .{ "«", "&laquo;" },
    .{ "¬", "&not;" },
    .{ "­", "&ndash;" },
    .{ "®", "&reg;" },
    .{ "¯", "&macr;" },
    .{ "°", "&deg;" },
    .{ "±", "&plusmn;" },
    .{ "²", "&sup2;" },
    .{ "³", "&sup3;" },
    .{ "´", "&acute;" },
    .{ "µ", "&micro;" },
    .{ "¶", "&para;" },
    .{ "·", "&middot;" },
    .{ "¸", "&cedil;" },
    .{ "¹", "&sup1;" },
    .{ "º", "&ordm;" },
    .{ "»", "&raquo;" },
    .{ "¼", "&frac14;" },
    .{ "½", "&frac12;" },
    .{ "¾", "&frac34;" },
    .{ "¿", "&iquest;" },
    .{ "À", "&Agrave;" },
    .{ "Á", "&Aacute;" },
    .{ "Â", "&Acirc;" },
    .{ "Ã", "&Atilde;" },
    .{ "Ä", "&Auml;" },
    .{ "Å", "&Aring;" },
    .{ "Æ", "&AElig;" },
    .{ "Ç", "&Ccedil;" },
    .{ "È", "&Egrave;" },
    .{ "É", "&Eacute;" },
    .{ "Ê", "&Ecirc;" },
    .{ "Ë", "&Euml;" },
    .{ "Ì", "&Igrave;" },
    .{ "Í", "&Iacute;" },
    .{ "Î", "&Icirc;" },
    .{ "Ï", "&Iuml;" },
    .{ "Ð", "&ETH;" },
    .{ "Ñ", "&Ntilde;" },
    .{ "Ò", "&Ograve;" },
    .{ "Ó", "&Oacute;" },
    .{ "Ô", "&Ocirc;" },
    .{ "Õ", "&Otilde;" },
    .{ "Ö", "&Ouml;" },
    .{ "×", "x" },
    .{ "Ø", "&Oslash;" },
    .{ "Ù", "&Ugrave;" },
    .{ "Ú", "&Uacute;" },
    .{ "Û", "&Ucirc;" },
    .{ "Ü", "&Uuml;" },
    .{ "Ý", "&Yacute;" },
    .{ "Þ", "&THORN;" },
    .{ "ß", "&szlig;" },
    .{ "à", "&agrave;" },
    .{ "á", "&aacute;" },
    .{ "â", "&acirc;" },
    .{ "ã", "&atilde;" },
    .{ "ä", "&auml;" },
    .{ "å", "&aring;" },
    .{ "æ", "&aelig;" },
    .{ "ç", "&ccedil;" },
    .{ "è", "&egrave;" },
    .{ "é", "&eacute;" },
    .{ "ê", "&ecirc;" },
    .{ "ë", "&euml;" },
    .{ "ì", "&igrave;" },
    .{ "í", "&iacute;" },
    .{ "î", "&icirc;" },
    .{ "ï", "&iuml;" },
    .{ "ð", "&eth;" },
    .{ "ñ", "&ntilde;" },
    .{ "ò", "&ograve;" },
    .{ "ó", "&oacute;" },
    .{ "ô", "&ocirc;" },
    .{ "õ", "&otilde;" },
    .{ "ö", "&ouml;" },
    .{ "ø", "&oslash;" },
    .{ "ù", "&ugrave;" },
    .{ "ú", "&uacute;" },
    .{ "û", "&ucirc;" },
    .{ "ü", "&uuml;" },
    .{ "ý", "&yacute;" },
    .{ "þ", "&thorn;" },
    .{ "ÿ", "&yuml;" },
    .{ "•", "*" },
    .{ "™", "(tm)" },
    .{ "←", "&larr;" },
    .{ "↑", "&uarr;" },
    .{ "→", "&rarr;" },
    .{ "↓", "&darr;" },
    .{ "≠", "!=" },
    .{ "≤", "&le;" },
};
const specials = [_]struct { Str, Str }{
    .{ "A*", "&Aring;" },
    .{ "o\"", "&ouml;" },
    .{ "ff", "ff" },
    .{ "fi", "fi" },
    .{ "fl", "fl" },
    .{ "Fi", "ffi" },
    .{ "ru", "_" },
    .{ "em", "--" },
    .{ "en", "-" },
    .{ "\\-", "&ndash;" },
    .{ "14", "&#188;" },
    .{ "12", "&#189;" },
    .{ "co", "&#169;" },
    .{ "de", "&#176;" },
    .{ "dg", "&#161;" },
    .{ "fm", "&#180;" },
    .{ "rg", "&#174;" },
    .{ "bu", "*" },
    .{ "sq", "&#164;" },
    .{ "hy", "&ndash;" },
    .{ "pl", "+" },
    .{ "mi", "-" },
    .{ "mu", "&#215;" },
    .{ "di", "&#247;" },
    .{ "eq", "=" },
    .{ "==", "==" },
    .{ ">=", ">=" },
    .{ "<=", "<=" },
    .{ "!=", "!=" },
    .{ "+-", "&#177;" },
    .{ "no", "&#172;" },
    .{ "sl", "/" },
    .{ "ap", "&" },
    .{ "~=", "~=" },
    .{ "pt", "oc" },
    .{ "gr", "GRAD" },
    .{ "->", "->" },
    .{ "<-", "<-" },
    .{ "ua", "^" },
    .{ "da", "v" },
    .{ "is", "Integral" },
    .{ "pd", "DIV" },
    .{ "if", "oo" },
    .{ "sr", "-/" },
    .{ "sb", "(~" },
    .{ "sp", "~)" },
    .{ "cu", "U" },
    .{ "ca", "(^)" },
    .{ "ib", "(=" },
    .{ "ip", "=)" },
    .{ "mo", "C" },
    .{ "es", "&Oslash;" },
    .{ "aa", "&#180;" },
    .{ "ga", "`" },
    .{ "ci", "O" },
    .{ "L1", "DEATHSTAR" },
    .{ "sc", "&#167;" },
    .{ "dd", "++" },
    .{ "lh", "<=" },
    .{ "rh", "=>" },
    .{ "lt", "(" },
    .{ "rt", ")" },
    .{ "lc", "|" },
    .{ "rc", "|" },
    .{ "lb", "(" },
    .{ "rb", ")" },
    .{ "lf", "|" },
    .{ "rf", "|" },
    .{ "lk", "|" },
    .{ "rk", "|" },
    .{ "bv", "|" },
    .{ "ts", "s" },
    .{ "br", "|" },
    .{ "or", "|" },
    .{ "ul", "_" },
    .{ "rn", " " },
    .{ "**", "*" },
};
fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}
fn find(table: []const struct { Str, Str }, str: Str) ?Str {
    for (table) |item| if (eq(item[0], str)) return item[1];
    return null;
}
fn escape(w: *Io.Writer, text: Str) !void {
    for (text) |c| switch (c) {
        '&' => try w.writeAll("&amp;"),
        '<' => try w.writeAll("&lt;"),
        '>' => try w.writeAll("&gt;"),
        '"' => try w.writeAll("&quot;"),
        else => try w.writeByte(c),
    };
}
const Face = enum { normal, italic, mono };
const Renderer = struct {
    a: Allocator,
    w: *Io.Writer,
    fonts: [11]Face = @splat(.normal),
    face: Face = .normal,
    active: Face = .normal,
    x: i64 = 0,
    start: bool = true,
    paragraph: bool = false,
    indent: u8 = 0,
    col: usize = 0,
    pending_space: bool = false,
    page: Str = "",
    section: Str = "",
    debug: bool = false,
    fn newline(r: *Renderer) !void {
        try r.w.writeByte('\n');
        for (0..r.indent) |_| try r.w.writeAll("    ");
        r.col = 0;
    }
    fn font(r: *Renderer, face: Face) !void {
        if (r.active == face) return;
        switch (r.active) {
            .italic => try r.w.writeAll("</i>"),
            .mono => try r.w.writeAll("</font></tt>"),
            .normal => {},
        }
        switch (face) {
            .italic => try r.w.writeAll("<i>"),
            .mono => try r.w.writeAll("<tt><font size=+1>"),
            .normal => {},
        }
        r.active = face;
    }
    fn spaces(r: *Renderer) !void {
        if (!r.pending_space) return;
        if (r.col > 60) try r.newline() else {
            try r.w.writeByte(' ');
            r.col += 1;
        }
        r.pending_space = false;
    }
    fn indentation(r: *Renderer, n: u8) !void {
        if (n == r.indent) return;
        try r.font(.normal);
        while (r.indent > n) {
            r.indent -= 1;
            try r.newline();
            try r.w.writeAll("</table>");
            try r.newline();
        }
        while (r.indent < n) {
            try r.newline();
            try r.w.writeAll("<table border=0 cellpadding=0 cellspacing=0><tr height=2><td><tr><td width=20><td>\n");
            r.indent += 1;
            try r.newline();
        }
    }
    fn glyph(r: *Renderer, s: Str, special: bool) !void {
        r.paragraph = false;
        if (r.start) {
            try r.indentation(@intCast(std.math.clamp(@divTrunc(r.x - 720 + 323, 324), 0, 3)));
            r.start = false;
        }
        const entity = find(if (special) &specials else &entities, s);
        if (entity == null and r.face != r.active) try r.font(.normal);
        try r.spaces();
        try r.font(r.face);
        if (entity) |e| return r.w.writeAll(e);
        if (special) return escape(r.w, s);
        const c = utf.decode(s).?.value;
        const translated: u21 = if (r.face == .mono) (if (c == '-') @as(u21, 0x2212) else c) else switch (c) {
            0x60 => 0x2018,
            0x27 => 0x2019,
            else => c,
        };
        if (translated >= 128) try r.w.print("&#{d};", .{translated}) else try r.w.writeByte(@intCast(translated));
        r.col += 1;
    }
    fn device(r: *Renderer, line: Str) !void {
        if (r.debug) std.debug.print("x command '{s}'\n", .{line});
        var words = std.mem.tokenizeAny(u8, line, " \t");
        const cmd = words.next() orelse return;
        if (eq(cmd, "font")) {
            const id = try std.fmt.parseInt(usize, words.next() orelse return, 10);
            if (id >= r.fonts.len) return error.InvalidFont;
            const family = words.next() orelse return;
            r.fonts[id] = if (eq(family, "I") or eq(family, "LuxiSans-Oblique")) .italic else if (eq(family, "CW") or eq(family, "LuxiMono")) .mono else .normal;
        } else if (eq(cmd, "res")) {
            if (!eq(words.next() orelse "", "720")) return error.UnsupportedResolution;
        } else if (eq(cmd, "T")) {
            if (!eq(words.next() orelse "", "utf")) return error.UnsupportedDevice;
        } else if (eq(cmd, "X") and eq(words.next() orelse "", "html")) {
            const op = words.next() orelse return;
            if (eq(op, "manhead")) {
                r.page = words.next() orelse "";
                r.section = words.next() orelse "";
                return;
            }
            try r.spaces();
            try r.font(.normal);
            if (eq(op, "manPP")) {
                r.paragraph = true;
                try r.newline();
                try r.w.writeAll("<table border=0 cellpadding=0 cellspacing=0><tr height=5><td></table>");
                try r.newline();
            }
            if (eq(op, "<P>")) {
                r.paragraph = true;
                try r.w.writeAll(" <P>");
            }
            if (eq(op, "<H4>")) try r.w.writeAll("<p><font size=+1><b>");
            if (eq(op, "</H4>")) try r.w.writeAll("</b></font>");
            if (eq(op, "href")) {
                const target = words.next() orelse return;
                try r.w.writeAll("<a href=\"");
                try escape(r.w, target);
                try r.w.writeAll("\">");
            }
            if (eq(op, "/href")) try r.w.writeAll("</a>");
            if (eq(op, "manref")) {
                const kind = words.next() orelse return;
                const page = words.next() orelse return;
                const section = words.next() orelse return;
                if (section.len < 3 or section[0] != '(' or !std.ascii.isDigit(section[1])) return;
                if (eq(kind, "start")) {
                    try r.w.print("<a href=\"../man{c}/", .{section[1]});
                    try escape(r.w, try std.ascii.allocLowerString(r.a, page));
                    try r.w.writeAll(".html\">");
                } else if (eq(kind, "end")) try r.w.writeAll("</a>");
            }
        }
    }
    fn process(r: *Renderer, input: Str) !void {
        var lines = std.mem.splitScalar(u8, input, '\n');
        while (lines.next()) |line| {
            var text = line;
            while (text.len > 0) {
                const op = text[0];
                text = text[1..];
                switch (op) {
                    'x' => {
                        try r.device(text);
                        break;
                    },
                    'D', '#' => break,
                    ' ' => {},
                    'w' => {
                        try r.spaces();
                        r.pending_space = true;
                    },
                    'n' => {
                        try r.spaces();
                        r.start = true;
                        if (!r.paragraph and r.x < 19 * 720) try r.w.writeAll("<br>");
                        try r.newline();
                        break;
                    },
                    'C' => {
                        try r.glyph(text, true);
                        break;
                    },
                    'c', '0'...'9' => {
                        if (op != 'c') {
                            if (text.len == 0 or !std.ascii.isDigit(text[0])) return error.InvalidMotion;
                            r.x += (op - '0') * 10 + (text[0] - '0');
                            text = text[1..];
                        }
                        const c = utf.decode(text) orelse return error.TruncatedCharacter;
                        try r.glyph(text[0..c.width], false);
                        text = text[c.width..];
                    },
                    'H', 'V', 'h', 'v', 's', 'p', 'f' => {
                        var n: usize = if (text.len > 0 and text[0] == '-') 1 else 0;
                        while (n < text.len and std.ascii.isDigit(text[n])) n += 1;
                        const v = try std.fmt.parseInt(i32, text[0..n], 10);
                        text = text[n..];
                        switch (op) {
                            'H' => r.x = v,
                            'h' => {
                                if (!r.start and v > 144) {
                                    if (v > 20000) return error.InvalidMotion;
                                    try r.spaces();
                                    for (0..@as(usize, @intCast(@divTrunc(v + 71, 72)))) |_| try r.w.writeAll("&nbsp;");
                                }
                                r.x += v;
                            },
                            'f' => {
                                if (v < 0 or v >= r.fonts.len) return error.InvalidFont;
                                r.face = r.fonts[@intCast(v)];
                            },
                            else => {},
                        }
                    },
                    else => return error.UnknownDirective,
                }
            }
        }
        try r.spaces();
        try r.font(.normal);
        try r.indentation(0);
        try r.newline();
    }
    fn header(r: *Renderer, w: *Io.Writer, title: Str) !void {
        try w.writeAll("<head>\n<title>");
        if (r.page.len != 0 and r.section.len != 0) {
            try escape(w, try std.ascii.allocLowerString(r.a, r.page));
            try w.writeByte('(');
            try escape(w, r.section);
            try w.writeAll(") - ");
        }
        try escape(w, title);
        try w.writeAll("</title>\n<meta content=\"text/html; charset=utf-8\" http-equiv=Content-Type>\n</head>\n<body bgcolor=#ffffff>\n<table border=0 cellpadding=0 cellspacing=0 width=100%>\n<tr height=10><td>\n<tr><td width=20><td>\n");
        if (r.page.len != 0 and r.section.len != 0) {
            try w.writeAll("<tr><td width=20><td><b>");
            for (0..2) |i| {
                if (i == 1) try w.writeAll("<td align=right><b>");
                try escape(w, r.page);
                try w.writeByte('(');
                try escape(w, r.section);
                try w.writeAll(")</b>");
            }
            try w.writeByte('\n');
        }
        try w.writeAll("<tr><td width=20><td colspan=2>\n");
    }
};

pub fn run(io: Io, alloc: Allocator, argv: []const [:0]const u8, out: *Io.Writer) !u8 {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var body = Io.Writer.Allocating.init(a);
    var r = Renderer{ .a = a, .w = &body.writer };
    var title: Str = "Plan 9 man page";
    var args = argv;
    while (args.len != 0 and args[0].len > 1 and args[0][0] == '-') {
        const arg = args[0];
        args = args[1..];
        switch (arg[1]) {
            'd' => r.debug = true,
            't' => if (arg.len > 2) {
                title = arg[2..];
            } else if (args.len > 0) {
                title = args[0];
                args = args[1..];
            } else return error.Usage,
            else => return error.Usage,
        }
    }
    const paths: []const [:0]const u8 = if (args.len == 0) &.{"-"} else args;
    for (paths) |path| {
        const input = if (eq(path, "-")) blk: {
            var buf: [8192]u8 = undefined;
            var reader = Io.File.stdin().readerStreaming(io, &buf);
            break :blk try reader.interface.allocRemaining(a, .unlimited);
        } else try Io.Dir.cwd().readFileAlloc(io, path, a, .unlimited);
        try r.process(input);
    }
    try finish(&r, out, title, body.written());
    return 0;
}
pub fn convertInput(a: Allocator, input: Str, out: *Io.Writer) !void {
    var body = Io.Writer.Allocating.init(a);
    defer body.deinit();
    var r = Renderer{ .a = a, .w = &body.writer };
    try r.process(input);
    try finish(&r, out, "Plan 9 man page", body.written());
}
fn finish(r: *Renderer, out: *Io.Writer, title: Str, body: Str) !void {
    try r.header(out, title);
    try out.writeAll(body);
    try out.writeAll("<td width=20>\n<tr height=20><td>\n</table>\n<!-- TRAILER -->\n</body></html>\n");
}
test "compact motions, mounted fonts and HTML entities" {
    var buf: [512]u8 = undefined;
    var w = Io.Writer.fixed(&buf);
    var r = Renderer{ .a = std.testing.allocator, .w = &w };
    try r.process("x font 2 I\nH720\ncA\n40<wf2\n60bc&n120 0\n");
    try std.testing.expectEqualStrings("A&lt; <i>b&amp;<br>\n</i>\n", w.buffered());
}
