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

const GlyphMap = struct {
    // The first six slots in the 200-entry C table are built-ins.
    const Entry = struct { name: Str, rune: u21 };
    entries: [194]Entry = undefined,
    count: usize = 0,

    fn parse(map: Str) GlyphMap {
        var result = GlyphMap{};
        // Brdline ignores an unterminated final record. Each row is
        // split by getfields into at most ten fields, including empties.
        var lines = std.mem.splitScalar(u8, map, '\n');
        while (lines.next()) |line| {
            if (lines.index == null) break;
            var fields = std.mem.splitScalar(u8, line, '\t');
            for (0..5) |_| {
                const glyph = fields.next() orelse break;
                const name = fields.next() orelse break;
                result.entries[result.count] = .{
                    .name = name[0..@min(2, name.len)],
                    .rune = if (utf.decode(glyph)) |c| c.value else 0,
                };
                result.count += 1;
                if (result.count == result.entries.len) return result;
            }
        }
        return result;
    }

    fn special(map: *const GlyphMap, s: Str) u21 {
        // htmlroff/char.c installs these before reading devutf. In
        // particular mi is the minus sign, not the map's micro sign.
        if (eq(s, "em")) return '—';
        if (eq(s, "en")) return '–';
        if (eq(s, "fm")) return '′';
        if (eq(s, "mi")) return '−';
        if (eq(s, "pl")) return '+';
        if (eq(s, "eq")) return '=';
        for (map.entries[0..map.count]) |entry| if (eq(s, entry.name)) return entry.rune;
        return 0xfffd;
    }
};

pub const Renderer = struct {
    const Tag = enum { span, b, i, tt, sup, sub };

    out: *Io.Writer,
    unicode: bool = false,
    program: Str = "htmlroff",
    map: ?*GlyphMap = null,
    source: struct { path: Str = "stdin", line: i64 = 1, depth: u8 = 0 } = .{},

    paragraph: bool = false,
    line_started: bool = false,
    // At most a size span, bold, italic and one vertical motion.
    tags: [4]Tag = undefined,
    tag_count: usize = 0,
    offset: i64 = 0,
    face: usize = 1,
    size: i64 = 10,
    fn lookup(r: *Renderer, f: anytype, name: Str) !u21 {
        var rune: u21 = 0xfffd;
        if (name.len == 2 and std.ascii.isAscii(name[0]) and std.ascii.isAscii(name[1])) {
            if (r.map == null) {
                const path = try std.fs.path.join(f.d.a, &.{ f.root, "troff/font/devutf/utfmap" });
                const data = Io.Dir.cwd().readFileAlloc(f.io, path, f.d.a, .unlimited) catch |err| switch (err) {
                    error.FileNotFound => default_map,
                    else => return err,
                };
                const map = try f.d.a.create(GlyphMap);
                map.* = GlyphMap.parse(data);
                if (map.count == map.entries.len) std.debug.print("{s}: trtab too small\n", .{r.program});
                r.map = map;
            }
            rune = r.map.?.special(name);
        }
        if (rune == 0xfffd) std.debug.print("htmlroff: {s}:{d}: unknown char \\({s}\n", .{ r.source.path, r.source.line, name });
        return rune;
    }

    fn show(r: *Renderer, from: usize) !void {
        if (!r.paragraph) return;
        for (r.tags[from..r.tag_count]) |tag| {
            if (tag == .span) {
                try r.out.print("<span style=\"font-size: {d}pt\">", .{r.size});
            } else try r.out.print("<{s}>", .{@tagName(tag)});
        }
    }
    fn hide(r: *Renderer, from: usize) !void {
        if (!r.paragraph) return;
        var i = r.tag_count;
        while (i > from) {
            i -= 1;
            try r.out.print("</{s}>", .{@tagName(r.tags[i])});
        }
    }
    fn pushTag(r: *Renderer, tag: Tag) !void {
        r.tags[r.tag_count] = tag;
        r.tag_count += 1;
        try r.show(r.tag_count - 1);
    }
    // html.c's ihtml closes and reopens any inner tags when an
    // enclosing tag changes, preserving the order of the active styles.
    fn removeTag(r: *Renderer, index: usize) !void {
        try r.hide(index);
        r.tag_count -= 1;
        std.mem.copyForwards(Tag, r.tags[index..r.tag_count], r.tags[index + 1 .. r.tag_count + 1]);
        try r.show(index);
    }
    fn setOffset(r: *Renderer, offset: i64) !void {
        const old = r.offset;
        r.offset = offset;
        if (std.math.sign(old) == std.math.sign(r.offset)) return;
        if (old != 0) {
            const tag: Tag = if (old < 0) .sup else .sub;
            try r.removeTag(std.mem.findScalar(Tag, r.tags[0..r.tag_count], tag).?);
        }
        if (r.offset != 0) try r.pushTag(if (r.offset < 0) .sup else .sub);
    }
    fn style(r: *Renderer, f: anytype) !void {
        if (r.face != f.style.face or r.size != f.style.size) try r.changeFont(f.style.face, f.style.size);
        try r.open(f);
    }
    fn changeFont(r: *Renderer, face: usize, size: i64) !void {
        var i = r.tag_count;
        while (i != 0) {
            i -= 1;
            switch (r.tags[i]) {
                .sup, .sub => {},
                else => try r.removeTag(i),
            }
        }
        r.face = face;
        r.size = size;
        try r.pushTag(.span);
        if (face == 3 or face == 4) try r.pushTag(.b);
        if (face == 2 or face == 4) try r.pushTag(.i);
        if (face == 5) try r.pushTag(.tt);
    }
    pub fn close(r: *Renderer) !void {
        if (!r.paragraph) return;
        try r.setOffset(0);
        try r.hide(0);
        try r.out.writeAll("</p>");
        r.paragraph = false;
    }
    pub fn space(r: *Renderer, n: i64) !void {
        try r.close();
        try r.out.print("<p style=\"margin-top: 0; margin-bottom: {d:.2}in\"></p>\n", .{inches(n)});
    }
    fn open(r: *Renderer, f: anytype) !void {
        r.line_started = true;
        if (r.paragraph) return;
        r.paragraph = true;
        const alignment: Str = if (f.center > 0) "center" else switch (f.adjust) {
            .both => "justify",
            .center => "center",
            .left => "left",
            .right => "right",
        };
        try r.out.print("<p style=\"line-height: {d:.1}em; margin-left: {d:.2}in; text-indent: {d:.2}in; margin-right: {d:.2}in; margin-top: 0; margin-bottom: 0; text-align: {s};\">\n", .{ @as(f64, @floatFromInt(f.spacing)) / 100.0, inches(f.d.offset + f.indent), inches(f.temp orelse 0), inches(@max(0, 5760 - f.length - f.d.offset)), alignment });
        try r.show(0);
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
    fn literal(r: *Renderer, value: u21, fill: bool) !void {
        if (value == 39) {
            try r.out.writeAll("&rsquo;");
        } else if (value == 96) {
            try r.out.writeAll("&lsquo;");
        } else if (!fill and value == ' ') try r.put(160) else if (value == '\t') {
            for (0..3) |_| try r.put(if (fill) ' ' else 160);
        } else try r.put(value);
    }

    // Like getqarg in htmlroff/t2.c, stop at MaxLine-1 runes or
    // a closing quote. A newline inside the argument is a literal rune.
    const Argument = struct {
        bytes: Str = "",
        count: usize = 0,
        malformed: bool = false,
        eof: bool = false,
        joined: bool = false,
    };
    fn quoted(r: *Renderer, f: anytype, rest: *Str, lines: anytype, physical: bool, bytes: []u8) !Argument {
        if (rest.len == 0) {
            if (lines.index == null) return .{ .malformed = true, .eof = true };
            return .{ .malformed = true, .joined = true };
        }
        const first = utf.decode(rest.*).?;
        rest.* = rest.*[first.width..];
        if (first.value != 39) return .{ .malformed = true };
        var len: usize = 0;
        var count: usize = 0;
        var continued = false;
        while (count < 1023) : (count += 1) {
            if (rest.len == 0) {
                rest.* = lines.next() orelse return .{ .malformed = true, .eof = true };
                continued = true;
                if (physical) r.source.line +|= 1;
                bytes[len] = '\n';
                len += 1;
                continue;
            }
            const rune = utf.decode(rest.*).?;
            const raw = rest.*[0..rune.width];
            rest.* = rest.*[rune.width..];
            if (rune.value == 39) break;
            @memcpy(bytes[len..][0..raw.len], raw);
            len += raw.len;
        }
        if (continued) rest.* = try f.expandLine(rest.*, 0, false, true);
        return .{ .bytes = bytes[0..len], .count = count };
    }

    pub fn text(r: *Renderer, f: anytype, line: Str, lines: anytype, physical: bool) !void {
        r.line_started = false;
        var s = line;
        while (s.len > 0) {
            if (s[0] == '\\' and s.len == 1 and lines.index != null) {
                if (physical) r.source.line +|= 1;
                s = try f.expandLine(lines.next().?, 0, false, true);
                if (s.len == 0 and lines.index == null) return;
                continue;
            }
            if (s[0] == '\\' and s.len >= 2) {
                const c = s[1];
                s = s[2..];
                switch (c) {
                    'f' => {
                        if (s.len == 0) break;
                        const n: usize = if (s[0] == '(') @min(s.len, 3) else 1;
                        f.font(s[@intFromBool(s[0] == '(')..n]);
                        try r.changeFont(f.style.face, f.style.size);
                        s = s[n..];
                        continue;
                    },
                    's' => {
                        var n: usize = if (s.len > 0 and (s[0] == '+' or s[0] == '-')) 1 else 0;
                        while (n < s.len and n < 2 and std.ascii.isDigit(s[n])) n += 1;
                        f.size(s[0..n]);
                        try r.changeFont(f.style.face, f.style.size);
                        s = s[n..];
                        continue;
                    },
                    '&', '%' => try r.open(f),
                    '|', '^' => continue,
                    '0' => {
                        try r.style(f);
                        try r.literal(' ', f.fill);
                    },
                    'c' => return,
                    'u', 'd', 'r' => {
                        const delta = f.value(switch (c) {
                            'u' => "-0.5m",
                            'd' => "0.5m",
                            else => "-1m",
                        }, 'u');
                        try r.setOffset(r.offset +| delta);
                    },
                    'N', 'w', 'h', 'v' => {
                        var bytes: [1023 * 4]u8 = undefined;
                        const arg = try r.quoted(f, &s, lines, physical, &bytes);
                        if (arg.malformed and (c == 'N' or c == 'w')) {
                            const msg = if (c == 'N') "malformed \\N'...'" else "no arg for \\w";
                            if (arg.eof) {
                                std.debug.print("htmlroff: <no input>: {s}\n", .{msg});
                            } else {
                                std.debug.print("htmlroff: {s}:{d}: {s}\n", .{ r.source.path, r.source.line +| @as(i64, @intFromBool(arg.joined)), msg });
                            }
                        }
                        if (c == 'w') {
                            try r.style(f);
                            try r.out.print("{d}", .{arg.count});
                        }
                        if (arg.eof or arg.joined) return;
                        if (c == 'v' and !arg.malformed) try r.setOffset(r.offset +| f.value(arg.bytes, 'u'));
                        if (c != 'N' or arg.malformed) continue;
                        const value = f.value(arg.bytes, 'u');
                        if (value <= 0) continue;
                        try r.style(f);
                        try r.literal(if (value > utf.max) 0xfffd else @intCast(value), f.fill);
                    },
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
            try r.literal(c.value, f.fill);
        }
        if (!r.line_started) {
            try r.space(f.spacing);
        } else if (!f.fill or f.center > 0) {
            try r.close();
            if (f.center > 0) f.center -= 1;
        }
        try r.out.writeByte('\n');
    }
};

test "htmlroff devutf symbols and built-in overrides" {
    const t = std.testing;
    const map = GlyphMap.parse(default_map);
    try t.expectEqual('−', map.special("mi"));
    try t.expectEqual('≦', map.special("<="));
    try t.expectEqual('Δ', map.special("*D"));
    try t.expectEqual('⋯', map.special("el"));
    try t.expectEqual(0xfffd, map.special("aa"));
}
