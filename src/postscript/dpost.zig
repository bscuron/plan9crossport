// Decode the dpost output dialect used by tr2post. This is a display-list
// reader, never a PostScript evaluator. Prologues and embedded code are data.
const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const proof = @import("../proof.zig");
const mem = @import("../memdraw.zig");
const draw = @import("../draw.zig");
const Raster = @import("../raster.zig").Raster;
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
// forms.ps arranges logical pages in a centered grid. It can rotate
// the grid another quarter turn to fit more of the physical sheet.
const Forms = struct {
    count: usize = 1,
    index: usize = 0,
    sheet: ?mem.Image = null,
    columns: usize = 1,
    rows: usize = 1,
    scale: f64 = 1,
    rotate: bool = false,
    width: i32 = 0,
    height: i32 = 0,

    fn deinit(f: *Forms) void {
        if (f.sheet) |*sheet| sheet.deinit();
    }
    fn real(n: anytype) f64 {
        return @floatFromInt(n);
    }
    fn prepare(f: *Forms, dpi: i32, landscape: bool) !void {
        if (f.width != 0) return;
        f.width = @divTrunc(dpi * 17, 2);
        f.height = dpi * 11;
        f.rotate = landscape;
        if (f.count == 1) return;
        f.columns = @intFromFloat(@ceil(@sqrt(real(f.count))));
        f.rows = (f.count + f.columns - 1) / f.columns;
        if (landscape) std.mem.swap(usize, &f.columns, &f.rows);
        const inset = real(dpi) * 5 / 72;
        const w = real(if (landscape) f.height else f.width);
        const h = real(if (landscape) f.width else f.height);
        const grid_width = w * real(f.columns);
        const grid_height = h * real(f.rows);
        const normal = @min((w - 2 * inset) / grid_width, (h - 2 * inset) / grid_height);
        const turned = @min((h - 2 * inset) / grid_width, (w - 2 * inset) / grid_height);
        f.scale = @max(normal, turned);
        if (turned > normal) f.rotate = !landscape;
        if (@min(w, h) * f.scale < 1) return error.InvalidForms;
    }

    fn cell(f: Forms, landscape: bool) draw.Rectangle {
        if (f.count == 1) return draw.Rect(0, 0, f.width, f.height);
        const col = f.index % f.columns;
        const row = f.index / f.columns;
        const w = real(if (landscape) f.height else f.width) * f.scale;
        const h = real(if (landscape) f.width else f.height) * f.scale;
        const x = real(f.width) / 2 + if (f.rotate)
            (real(row) - real(f.rows) / 2) * h
        else
            (real(col) - real(f.columns) / 2) * w;
        const y = real(f.height) / 2 + if (f.rotate)
            (real(f.columns - 1 - col) - real(f.columns) / 2) * w
        else
            (real(row) - real(f.rows) / 2) * h;
        return draw.Rect(@intFromFloat(x), @intFromFloat(y), @intFromFloat(x + if (f.rotate) h else w), @intFromFloat(y + if (f.rotate) w else h));
    }

    fn advance(f: *Forms, landscape: bool, out: *Io.Writer) !void {
        const sheet = f.sheet.?;
        if (f.count > 1) {
            const r = f.cell(landscape);
            var y = r.min.y;
            while (y <= r.max.y) : (y += 1) {
                sheet.put(draw.Pt(r.min.x, y), 0);
                sheet.put(draw.Pt(r.max.x, y), 0);
            }
            var x = r.min.x;
            while (x <= r.max.x) : (x += 1) {
                sheet.put(draw.Pt(x, r.min.y), 0);
                sheet.put(draw.Pt(x, r.max.y), 0);
            }
        }
        f.index += 1;
        if (f.index == f.count) {
            try mem.writememimage(sheet, out);
            @memset(sheet.data, 255);
            f.index = 0;
        }
    }
};

// Recognize the numeric definitions emitted by tr2post and text2post.
// Both prologues translate in inches before scaling, and rotate logical
// landscape pages 90 degrees counterclockwise on the physical sheet.
const Layout = struct {
    x: f64 = 0,
    y: f64 = 0,
    margin: f64 = 0,
    aspect: f64 = 1,
    mag: f64 = 1,
    forms: Forms = .{},
    landscape: bool = false,
    scale_x: f64 = 1,
    scale_y: f64 = 1,

    fn setup(l: *Layout, line: Str) !void {
        var s = line;
        const key = word(&s);
        const field = word(&s);
        if (!eq(word(&s), "def")) return;
        if (eq(key, "/formsperpage")) {
            l.forms.count = try std.fmt.parseInt(usize, field, 10);
            if (l.forms.count == 0 or l.forms.count > 4096) return error.InvalidForms;
            return;
        }
        if (eq(key, "/landscape")) {
            l.landscape = eq(field, "true");
            return;
        }
        const dst = if (eq(key, "/xoffset")) &l.x else if (eq(key, "/yoffset")) &l.y else if (eq(key, "/margin")) &l.margin else if (eq(key, "/aspectratio")) &l.aspect else if (eq(key, "/magnification")) &l.mag else return;
        const value = try std.fmt.parseFloat(f64, field);
        if (!std.math.isFinite(value) or @abs(value) > 1000) return error.BadOffset;
        dst.* = value;
    }
    fn begin(l: *Layout, d: *proof.Preview, dpi: i32, text_page: bool) !void {
        if (l.mag <= 0 or l.aspect <= 0 or dpi < 1 or dpi > 1200) return error.InvalidResolution;
        try l.forms.prepare(dpi, l.landscape);
        const units = Forms.real(dpi) * l.forms.scale;
        const cell = l.forms.cell(l.landscape);
        const width = if (l.forms.rotate) draw.Dy(cell) else draw.Dx(cell);
        const height = if (l.forms.rotate) draw.Dx(cell) else draw.Dy(cell);
        // postprint.ps also fits the short side when in landscape.
        const sx = units * l.mag * (if (text_page and l.landscape) @as(f64, 8.5 / 11.0) else 1);
        const sy = sx * l.aspect;
        // Rasterize at the smaller effective resolution, then expand the
        // other axis. This keeps one-pixel drawing primitives visible.
        const resolution = @min(9600, @floor(@min(sx, sy)));
        if (resolution < 1) return error.InvalidResolution;
        l.scale_x = sx / resolution;
        l.scale_y = sy / resolution;
        const w: i32 = @intFromFloat(@ceil(@as(f64, @floatFromInt(width)) / l.scale_x));
        const h: i32 = @intFromFloat(@ceil(@as(f64, @floatFromInt(height)) / l.scale_y));
        d.options.offset = .{
            .x = (l.x + l.margin / 144) * units / l.scale_x,
            .y = (l.y + l.margin / 144) * units / l.scale_y,
        };
        d.pos = .{};
        d.raster = try Raster.init(d.a, w, h, @intFromFloat(resolution));
    }

    fn finish(l: *Layout, d: *proof.Preview) !void {
        if (d.raster == null) return;
        const f = &l.forms;
        if (f.count == 1 and !f.rotate and l.scale_x == 1 and l.scale_y == 1) return d.endPage();
        if (f.sheet == null) {
            f.sheet = try mem.Image.init(d.a, draw.Rect(0, 0, f.width, f.height), draw.GREY8);
            @memset(f.sheet.?.data, 255);
        }
        const sheet = f.sheet.?;
        const src = d.raster.?.image;
        const cell = f.cell(l.landscape);
        const width: usize = @intCast(draw.Dx(cell));
        const height: usize = @intCast(draw.Dy(cell));
        const start = @as(usize, @intCast(cell.min.y)) * sheet.stride + @as(usize, @intCast(cell.min.x));
        for (0..height) |y| {
            for (0..width) |x| {
                const u = if (f.rotate) height - 1 - y else x;
                const v = if (f.rotate) x else y;
                const i: usize = @intFromFloat(Forms.real(u) / l.scale_x);
                const j: usize = @intFromFloat(Forms.real(v) / l.scale_y);
                sheet.data[start + y * sheet.stride + x] = src.data[j * src.stride + i];
            }
        }
        try f.advance(l.landscape, d.out);
        d.raster.?.deinit();
        d.raster = null;
    }
};

// Parse only the text2post drawing operations. Neither setup snippets nor
// arbitrary PostScript in the input are executable here.
const TextPage = struct {
    tabs: i64 = 8,
    space: i64 = 32,
    high: i64 = 0,
    fn setup(t: *TextPage, d: *proof.Preview, m: *Metrics, line: Str) !void {
        var rest = line;
        const op = word(&rest);
        if (eq(op, "/pointsize")) {
            d.size = try number(&rest);
            if (d.size < 1 or d.size > 1000) return error.BadPointSize;
        } else if (eq(op, "/tabwidth")) {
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
                    try d.motion('H', 0);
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
                    const x = @as(i64, @intFromFloat(d.pos.x));
                    try d.motion('H', (@divTrunc(x, tab) + n) * tab);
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
    return renderDocument(a, input, dpi, out, 0);
}

fn renderDocument(a: std.mem.Allocator, input: Str, dpi: i32, out: *Io.Writer, depth: u8) anyerror!void {
    const marker = "% Version 3.3.2 prologue for troff files.";
    const troff = std.mem.find(u8, input, marker);
    const index = troff orelse std.mem.find(u8, input, "% Version 3.3.2 prologue for text files.") orelse return error.UnsupportedPostScript;
    var page = TextPage{};
    var layout = Layout{};
    defer layout.forms.deinit();
    var d = proof.Preview.init(a, .{ .ppi = dpi }, out);
    defer d.deinit();
    var lines = std.mem.tokenizeScalar(u8, input[index..], '\n');
    var pages: usize = 0;
    var active = false;
    var setup = true;
    var embedded: usize = 0;
    var picture: usize = 0;
    var metrics: Metrics = .{};
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \r\t");
        if (eq(line, "%ps_include: begin")) {
            if (embedded == 0) picture = @intFromPtr(raw.ptr) - @intFromPtr(input.ptr);
            embedded += 1;
        }
        if (eq(line, "%ps_include: end") and embedded > 0) {
            embedded -= 1;
            if (embedded == 0 and active and depth < 4) {
                const end = @intFromPtr(raw.ptr) - @intFromPtr(input.ptr);
                try @import("inclusion.zig").composite(&d, input[picture..end], depth, renderDocument);
            }
            continue;
        }
        if (embedded != 0 or line.len == 0) continue;
        if (eq(line, "setup")) setup = false;
        if (setup and pages == 0 and line[0] == '/') try layout.setup(line);
        if (starts(line, "%%Page: ") or (depth != 0 and eq(line, "%%EndSetup"))) {
            if (depth != 0 and pages != 0) break;
            try layout.finish(&d);
            pages += 1;
            try layout.begin(&d, dpi, troff == null);
            if (troff == null) try d.motion('V', d.size * 11);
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
    try layout.finish(&d);
    while (layout.forms.index != 0) try layout.forms.advance(layout.landscape, out);
}

test "forms layouts align rotated and landscape cells with the physical page" {
    const t = std.testing;
    for ([_]bool{ false, true }) |landscape| {
        for ([_]usize{ 2, 3, 4, 6, 8, 9, 12, 16, 27, 256 }) |n| {
            var f = Forms{ .count = n };
            try f.prepare(72, landscape);
            for (0..n) |i| {
                f.index = i;
                const r = f.cell(landscape);
                try t.expect(draw.Dx(r) > 0 and draw.Dy(r) > 0);
                try t.expect(r.min.x >= 4 and r.min.y >= 4);
                try t.expect(r.max.x < 609 and r.max.y < 789);
                if (n == 2 and i == 0) {
                    try t.expectEqual(if (landscape) draw.Rect(53, 5, 559, 396) else draw.Rect(53, 396, 559, 787), r);
                }
            }
        }
    }
}
