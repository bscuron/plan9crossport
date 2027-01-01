// HTML output for the shared roff request and macro interpreter.
const std = @import("std");
const Io = std.Io;
const utf = @import("utf.zig");
const Str = []const u8;
fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}
fn inches(n: i64) f64 {
    return @as(f64, @floatFromInt(n)) / 720.0;
}
const default_map = @embedFile("troff/font/devutf/utfmap");

fn special(map: Str, s: Str) u21 {
    if (s.len != 2 or !std.ascii.isAscii(s[0]) or !std.ascii.isAscii(s[1])) return 0xfffd;
    // htmlroff/char.c installs these before reading devutf. In
    // particular mi is the minus sign, not the map's micro sign.
    if (eq(s, "em")) return '—';
    if (eq(s, "en")) return '–';
    if (eq(s, "fm")) return '′';
    if (eq(s, "mi")) return '−';
    if (eq(s, "pl")) return '+';
    if (eq(s, "eq")) return '=';
    // char.c uses Brdline and a 200-entry table (including six
    // built-ins). An unterminated final record is ignored.
    var lines = std.mem.splitScalar(u8, map, '\n');
    var count: usize = 6;
    while (lines.next()) |line| {
        if (lines.index == null) break;
        var fields = std.mem.splitScalar(u8, line, '\t');
        for (0..5) |_| {
            const glyph = fields.next() orelse break;
            const name = fields.next() orelse break;
            if (count == 200) return 0xfffd;
            count += 1;
            if (std.mem.startsWith(u8, name, s)) return if (utf.decode(glyph)) |c| c.value else 0;
        }
    }
    return 0xfffd;
}
pub const Renderer = struct {
    out: *Io.Writer,
    unicode: bool = false,
    map: ?Str = null,
    source: struct { path: Str = "stdin", line: i64 = 1, depth: u8 = 0 } = .{},

    paragraph: bool = false,
    span: bool = false,
    styled: bool = false,
    face: usize = 1,
    size: i64 = 10,
    fn lookup(r: *Renderer, f: anytype, name: Str) !u21 {
        if (r.map == null) {
            const path = try std.fs.path.join(f.d.a, &.{ f.root, "troff/font/devutf/utfmap" });
            r.map = Io.Dir.cwd().readFileAlloc(f.io, path, f.d.a, .unlimited) catch |err| switch (err) {
                error.FileNotFound => default_map,
                else => return err,
            };
        }
        const rune = special(r.map.?, name);
        if (rune == 0xfffd) std.debug.print("htmlroff: {s}:{d}: unknown char \\({s}\n", .{ r.source.path, r.source.line, name });
        return rune;
    }

    fn closeSpan(r: *Renderer) !void {
        if (!r.span) return;
        switch (r.face) {
            2 => try r.out.writeAll("</i>"),
            3 => try r.out.writeAll("</b>"),
            4 => try r.out.writeAll("</i></b>"),
            5 => try r.out.writeAll("</tt>"),
            else => {},
        }
        try r.out.writeAll("</span>");
        r.span = false;
    }
    fn style(r: *Renderer, f: anytype) !void {
        if (r.face == f.style.face and r.size == f.style.size) return;
        try r.changeFont(f.style.face, f.style.size);
    }
    fn changeFont(r: *Renderer, face: usize, size: i64) !void {
        try r.closeSpan();
        r.face = face;
        r.size = size;
        r.span = true;
        r.styled = true;
        try r.out.print("<span style=\"font-size: {d}pt\">", .{r.size});
        switch (r.face) {
            2 => try r.out.writeAll("<i>"),
            3 => try r.out.writeAll("<b>"),
            4 => try r.out.writeAll("<b><i>"),
            5 => try r.out.writeAll("<tt>"),
            else => {},
        }
    }
    pub fn close(r: *Renderer) !void {
        if (!r.paragraph) return;
        try r.closeSpan();
        try r.out.writeAll("</p>");
        r.paragraph = false;
        if (r.styled) r.face = 0;
        r.size = 10;
    }
    pub fn space(r: *Renderer, n: i64) !void {
        try r.close();
        try r.out.print("<p style=\"margin-top: 0; margin-bottom: {d:.2}in\"></p>\n", .{inches(n)});
    }
    fn open(r: *Renderer, f: anytype) !void {
        if (r.paragraph) return;
        r.paragraph = true;
        const alignment: Str = if (f.center > 0) "center" else switch (f.adjust) {
            .both => "justify",
            .center => "center",
            .left => "left",
            .right => "right",
        };
        try r.out.print("<p style=\"line-height: {d:.1}em; margin-left: {d:.2}in; text-indent: {d:.2}in; margin-right: {d:.2}in; margin-top: 0; margin-bottom: 0; text-align: {s};\">\n", .{ @as(f64, @floatFromInt(f.spacing)) / 100.0, inches(f.d.offset + f.indent), inches(f.temp orelse 0), inches(@max(0, 5760 - f.length - f.d.offset)), alignment });
        f.temp = null;
    }
    fn put(r: *Renderer, c: u21) !void {
        switch (c) {
            '&' => return r.out.writeAll("&amp;"),
            '<' => return r.out.writeAll("&lt;"),
            '>' => return r.out.writeAll("&gt;"),
            else => {},
        }
        if (c == '′') {
            try r.out.writeAll("<sup>");
            try r.encoded(c);
            return r.out.writeAll("</sup>");
        }
        try r.encoded(c);
    }
    fn encoded(r: *Renderer, c: u21) !void {
        if (c < 128 or r.unicode) return utf.write(r.out, c);
        for (@import("tcsdata.zig").entities) |entity| if (entity[1] == c and entity[0][0] != '_') return r.out.print("&{s};", .{entity[0]});
        try r.out.print("&#{d};", .{c});
    }
    pub fn text(r: *Renderer, f: anytype, line: Str) !void {
        if (line.len == 0) {
            try r.space(f.spacing);
            try r.out.writeByte('\n');
            return;
        }
        try r.open(f);
        var s = line;
        while (s.len > 0) {
            if (s[0] == '\\' and s.len >= 2) {
                const c = s[1];
                s = s[2..];
                switch (c) {
                    'f' => {
                        if (s.len == 0) break;
                        const n: usize = if (s[0] == '(') @min(s.len, 3) else 1;
                        f.font(s[@intFromBool(s[0] == '(')..n]);
                        s = s[n..];
                        continue;
                    },
                    's' => {
                        var n: usize = if (s.len > 0 and (s[0] == '+' or s[0] == '-')) 1 else 0;
                        while (n < s.len and n < 2 and std.ascii.isDigit(s[n])) n += 1;
                        f.size(s[0..n]);
                        s = s[n..];
                        continue;
                    },
                    '&', '%' => continue,
                    'c' => return,
                    '(' => {
                        var n: usize = 0;
                        for (0..2) |_| {
                            const rune = utf.decode(s[n..]) orelse {
                                std.debug.print("htmlroff: {s}:{d}: malformed \\(xx\n", .{ r.source.path, r.source.line +| 1 });
                                return;
                            };
                            n += rune.width;
                        }
                        try r.style(f);
                        const name = s[0..n];
                        const roman = eq(name, "pl") or eq(name, "eq") or eq(name, "mi");
                        // inroman always emits both font changes, even if
                        // the current font is already Roman.
                        if (roman) try r.changeFont(1, r.size);
                        try r.put(try r.lookup(f, name));
                        if (roman) try r.changeFont(f.style.face, f.style.size);
                        s = s[n..];
                    },
                    else => {
                        try r.style(f);
                        try r.put(if (c == 'e') '\\' else c);
                    },
                }
                continue;
            }
            try r.style(f);
            const c = utf.decode(s).?;
            s = s[c.width..];
            if (c.value == 39) {
                try r.out.writeAll("&rsquo;");
            } else if (c.value == 96) {
                try r.out.writeAll("&lsquo;");
            } else if (!f.fill and c.value == ' ') try r.put(160) else if (c.value == '\t') {
                for (0..3) |_| try r.put(160);
            } else try r.put(c.value);
        }
        if (!f.fill or f.center > 0) {
            try r.close();
            if (f.center > 0) f.center -= 1;
        }
        try r.out.writeByte('\n');
    }
};

test "htmlroff devutf symbols and built-in overrides" {
    const t = std.testing;
    try t.expectEqual('−', special(default_map, "mi"));
    try t.expectEqual('≦', special(default_map, "<="));
    try t.expectEqual('Δ', special(default_map, "*D"));
    try t.expectEqual('⋯', special(default_map, "el"));
    try t.expectEqual(0xfffd, special(default_map, "aa"));
}
