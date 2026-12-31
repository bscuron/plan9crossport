// Decode the dpost output dialect used by tr2post. This is a display-list
// reader, never a PostScript evaluator. Prologues and embedded code are data.
const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const proof = @import("../proof.zig");
const ditroff = @import("../ditroff.zig");
const number = ditroff.number;
const word = ditroff.word;
fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}
fn starts(s: Str, p: Str) bool {
    return std.mem.startsWith(u8, s, p);
}
fn ends(s: Str, p: Str) bool {
    return std.mem.endsWith(u8, s, p);
}
const Family = struct { ps: Str, name: Str, face: usize };
const families = [_]Family{
    .{ .ps = "Times-Roman", .name = "R", .face = 1 },
    .{ .ps = "Times-Italic", .name = "I", .face = 2 },
    .{ .ps = "Times-Bold", .name = "B", .face = 3 },
    .{ .ps = "Times-BoldItalic", .name = "BI", .face = 4 },
    .{ .ps = "Courier", .name = "CW", .face = 5 },
    .{ .ps = "Helvetica", .name = "H", .face = 6 },
    .{ .ps = "Helvetica-Oblique", .name = "HI", .face = 7 },
    .{ .ps = "Helvetica-Bold", .name = "HB", .face = 8 },
    .{ .ps = "DejaVuSans00", .name = "DejaVuSans", .face = 1 },
    .{ .ps = "LuxiSans00", .name = "LuxiSans", .face = 1 },
    .{ .ps = "LuxiSans-Oblique00", .name = "LuxiSans-Oblique", .face = 2 },
    .{ .ps = "LuxiSans-Bold00", .name = "LuxiSans-Bold", .face = 3 },
    .{ .ps = "LuxiSans-BoldOblique00", .name = "LuxiSans-BoldOblique", .face = 4 },
    .{ .ps = "LuxiMono00", .name = "LuxiMono", .face = 5 },
};
pub const Metrics = struct {
    widths: [256]i64 = @splat(50),
    face: usize = 1,
    name: Str = "",
    pub fn load(m: *Metrics, font: Str) void {
        if (eq(font, m.name)) return;
        m.* = .{ .name = font };
        inline for (families) |family| {
            if (eq(font, family.ps)) {
                m.face = family.face;
                var lines = std.mem.tokenizeScalar(u8, @embedFile("../troff/font/devutf/" ++ family.name), '\n');
                while (lines.next()) |line| {
                    var tokens = std.mem.tokenizeAny(u8, line, " \t\r");
                    const key = tokens.next() orelse continue;
                    const width = std.fmt.parseInt(i32, tokens.next() orelse continue, 10) catch continue;
                    if (eq(key, "spacewidth")) m.widths[' '] = width;
                    _ = tokens.next() orelse continue;
                    const code = std.fmt.parseInt(u8, tokens.next() orelse continue, 0) catch continue;
                    m.widths[code] = width;
                }
                return;
            }
        }
    }
};
pub fn character(s: *Str) !u8 {
    if (s.len == 0) return error.InvalidString;
    const c = s.*[0];
    s.* = s.*[1..];
    if (c != '\\') return c;
    if (s.len == 0) return error.InvalidString;
    if (s.*[0] >= '0' and s.*[0] <= '7') {
        var code: u8 = 0;
        for (0..3) |_| {
            if (s.len == 0 or s.*[0] < '0' or s.*[0] > '7') break;
            code = (code << 3) + (s.*[0] - '0');
            s.* = s.*[1..];
        }
        return code;
    }
    const escaped = s.*[0];
    s.* = s.*[1..];
    return escaped;
}
fn text(d: *proof.Preview, metrics: *const Metrics, line: Str) !void {
    const end = std.mem.findScalarLast(u8, line, ')') orelse return error.InvalidString;
    var s = line[1..end];
    var rest = line[end + 1 ..];
    try d.motion('H', try number(&rest));
    try d.motion('V', try number(&rest));
    if (!eq(word(&rest), "w")) return error.UnsupportedPostScript;
    while (s.len != 0) {
        const c = try character(&s);
        if (c == 173) try d.glyph("-") else if (c < 128) try d.glyph(&.{c}) else try d.glyph("?");
        try d.move(@divTrunc(metrics.widths[c] * d.size, 10));
    }
}
fn graphic(d: *proof.Preview, line: Str) !void {
    var data = line;
    const x = try number(&data);
    const y = try number(&data);
    try d.motion('H', x);
    try d.motion('V', y);
    const a = try number(&data);
    const b = try number(&data);
    var buf: [128]u8 = undefined;
    const op = line[line.len - 1];
    switch (op) {
        'l' => try d.drawing(try std.fmt.bufPrint(&buf, "l {d} {d}", .{ a - x, b - y })),
        'e' => try d.drawing(try std.fmt.bufPrint(&buf, "e {d} {d}", .{ a, b })),
        'a', 's' => {
            const c = try number(&data);
            const e = try number(&data);
            const command = if (op == 'a') try std.fmt.bufPrint(&buf, "a {d} {d} {d} {d}", .{ a, b, c, e }) else try std.fmt.bufPrint(&buf, "q {d} {d} {d} {d}", .{ a - x, b - y, c - a, e - b });
            try d.drawing(command);
        },
        else => return error.UnsupportedPostScript,
    }
}
// Parse only the text2post drawing operations. Neither setup snippets nor
// arbitrary PostScript in the input are executable here.
const TextPage = struct {
    left: i64 = 230,
    top: i64 = 230,
    tabs: i64 = 8,
    space: i64 = 32,
    high: i64 = 0,
    fn setting(value: Str) !i64 {
        var s = value;
        const v = try std.fmt.parseFloat(f64, word(&s));
        if (!std.math.isFinite(v) or @abs(v) > 1000) return error.BadOffset;
        return 50 + @as(i64, @intFromFloat(@round(v * 720)));
    }
    fn setup(t: *TextPage, d: *proof.Preview, m: *Metrics, line: Str) !void {
        var rest = line;
        const op = word(&rest);
        if (eq(op, "/pointsize")) {
            d.size = try number(&rest);
            if (d.size < 1 or d.size > 1000) return error.BadPointSize;
        } else if (eq(op, "/xoffset")) t.left = try setting(rest) else if (eq(op, "/yoffset")) t.top = try setting(rest) else if (eq(op, "/tabwidth")) {
            const prefix = "/tabwidth /Courier f (";
            if (starts(line, prefix)) {
                const count = std.mem.findScalar(u8, line[prefix.len..], ')') orelse return error.BadTab;
                if (count == 0 or count > 65535) return error.BadTab;
                t.tabs = @intCast(count);
            }
        } else if (eq(op, "/spacewidth")) {
            const name = word(&rest);
            if (name.len > 1) {
                m.load(name[1..]);
                t.space = m.widths[' '];
            }
        }
    }
    fn draw(t: *TextPage, d: *proof.Preview, m: *Metrics, line: Str) !void {
        var s = ditroff.trim(line);
        while (s.len != 0) {
            if (s[0] == '(') {
                s = s[1..];
                const content = s;
                while (s.len != 0 and s[0] != ')') _ = try character(&s);
                if (s.len == 0) return error.InvalidString;
                var data = content[0 .. content.len - s.len];
                s = s[1..];
                const op = word(&s);
                const back = eq(op, "stringwidth");
                if (back) {
                    for ([_]Str{ "pop", "neg", "0", "rmoveto" }) |part| if (!eq(word(&s), part)) return error.UnsupportedPostScript;
                } else if (!eq(op, "show") and !eq(op, "l")) return error.UnsupportedPostScript;
                while (data.len != 0) {
                    const c = try character(&data);
                    const delta = @divTrunc(m.widths[c] * d.size, 10);
                    if (!back) try d.numeric(t.high + c);
                    try d.move(if (back) -delta else delta);
                }
                if (eq(op, "l")) {
                    try d.motion('H', t.left);
                    try d.motion('v', d.size * 11);
                }
            } else if (s[0] == '/') {
                const font = word(&s)[1..];
                if (!eq(word(&s), "f")) return;
                t.high = if (starts(font, "DejaVuSans") and font.len == 12) (std.fmt.parseInt(i64, font[10..], 16) catch 0) * 256 else 0;
                m.load(font);
                d.face = m.face;
            } else if (std.ascii.isDigit(s[0])) {
                const n = try number(&s);
                const op = word(&s);
                if (eq(op, "pagesetup")) return;
                if (eq(op, "tab")) {
                    const tab = t.tabs * d.size * 6;
                    const x = @as(i64, @intFromFloat(d.pos.x)) - t.left;
                    try d.motion('H', t.left + (@divTrunc(x, tab) + n) * tab);
                } else if (eq(op, "sp")) try d.move(@divTrunc(n * t.space * d.size, 10)) else return error.UnsupportedPostScript;
            } else if (eq(word(&s), "pw")) {
                try d.glyph("?");
                try d.move(60);
            } else return;
            if (@abs(d.pos.x) > 1e9 or @abs(d.pos.y) > 1e9) return error.BadOffset;
            s = ditroff.trim(s);
        }
    }
};
pub fn render(a: std.mem.Allocator, input: Str, dpi: i32, out: *Io.Writer) !void {
    const marker = "% Version 3.3.2 prologue for troff files.";
    const troff = std.mem.find(u8, input, marker);
    const index = troff orelse std.mem.find(u8, input, "% Version 3.3.2 prologue for text files.") orelse return error.UnsupportedPostScript;
    var page = TextPage{};
    var d = proof.Preview.init(a, .{ .ppi = dpi }, out);
    defer d.deinit();
    var lines = std.mem.tokenizeScalar(u8, input[index..], '\n');
    var pages: usize = 0;
    var active = false;
    var embedded = false;
    var metrics: Metrics = .{};
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \r\t");
        if (eq(line, "%ps_include: begin")) embedded = true;
        if (eq(line, "%ps_include: end")) embedded = false;
        if (embedded or line.len == 0) continue;
        if (starts(line, "%%Page: ")) {
            pages += 1;
            try d.startPage(@intCast(pages));
            if (troff == null) {
                try d.motion('H', page.left);
                try d.motion('V', page.top + d.size * 11);
            }
            active = true;
        } else if (starts(line, "%%EndPage:") or starts(line, "%%Trailer")) {
            active = false;
        } else if (troff == null) {
            if (active) try page.draw(&d, &metrics, line) else if (pages == 0) try page.setup(&d, &metrics, line);
        } else if (active) {
            if (line[0] == '(' and ends(line, " w")) {
                try text(&d, &metrics, line);
            } else if (ends(line, " f")) {
                var data = line;
                d.size = try number(&data);
                const font = word(&data);
                if (!starts(font, "/")) return error.InvalidFont;
                metrics.load(font[1..]);
                d.face = metrics.face;
            } else if (ends(line, " Dl") or ends(line, " De") or ends(line, " Da") or ends(line, " Ds")) {
                try graphic(&d, line);
            } else if (std.mem.find(u8, line, " build_")) |at| {
                var data = line;
                try d.motion('H', try number(&data));
                try d.motion('V', try number(&data));
                try d.glyph(line[at + 7 ..]);
            }
        }
    }
    if (pages == 0) return error.NoPages;
    try d.endPage();
}
