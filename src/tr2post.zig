// Convert ditroff output to PostScript. Accumulate the body before writing
// the prologue so it can include just the drawing and character definitions used.
const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const utf = @import("utf.zig");
const Fonts = @import("postscript/fonts.zig").Fonts;
const Format = @import("floatfmt.zig").Format;
fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}
fn trim(s: Str) Str {
    return std.mem.trimStart(u8, s, " \t\r");
}
fn word(s: *Str) Str {
    s.* = trim(s.*);
    const n = std.mem.findAny(u8, s.*, " \t\r") orelse s.len;
    const value = s.*[0..n];
    s.* = s.*[n..];
    return value;
}
fn number(s: *Str) !i64 {
    s.* = trim(s.*);
    var i: usize = if (s.len != 0 and (s.*[0] == '-' or s.*[0] == '+')) 1 else 0;
    while (i < s.len and std.ascii.isDigit(s.*[i])) i += 1;
    const n = try std.fmt.parseInt(i32, s.*[0..i], 10);
    s.* = s.*[i..];
    return n;
}
fn rune(s: *Str) !Str {
    const r = utf.decode(s.*) orelse return error.MissingCharacter;
    const code = s.*[0..r.width];
    s.* = s.*[r.width..];
    return code;
}
fn selected(pages: Str, n: usize) bool {
    if (n == 0) return false;
    if (pages.len == 0) return true;
    var ranges = std.mem.tokenizeScalar(u8, pages, ',');
    while (ranges.next()) |range| {
        var parts = std.mem.splitScalar(u8, range, '-');
        const start = parts.next().?;
        const first = if (start.len == 0) 1 else std.fmt.parseInt(usize, start, 10) catch continue;
        if (n == first) return true;
        const end = parts.next() orelse continue;
        if (n > first and (end.len == 0 or n <= (std.fmt.parseInt(usize, end, 10) catch continue))) return true;
    }
    return false;
}
const Options = struct {
    forms: i32 = 1,
    copies: i32 = 1,
    aspect: f64 = 1,
    mag: f64 = 1,
    landscape: bool = false,
    x: f64 = 0.25,
    y: f64 = 0.25,
    extra: ?Str = null,
    pages: Str = "",
    fn parse(opt: *Options, args: []const [:0]const u8) !usize {
        var i: usize = 0;
        while (i < args.len and args[i].len > 1 and args[i][0] == '-') {
            const arg = args[i];
            i += 1;
            if (eq(arg, "--")) break;
            if (eq(arg, "-d")) continue;
            const value: Str = if (arg.len > 2) arg[2..] else blk: {
                if (i == args.len) return error.Usage;
                i += 1;
                break :blk args[i - 1];
            };
            switch (arg[1]) {
                'n' => opt.forms = try std.fmt.parseInt(i32, value, 10),
                'c' => opt.copies = try std.fmt.parseInt(i32, value, 10),
                'a' => opt.aspect = try std.fmt.parseFloat(f64, value),
                'm' => opt.mag = try std.fmt.parseFloat(f64, value),
                'x' => opt.x = try std.fmt.parseFloat(f64, value),
                'y' => opt.y = try std.fmt.parseFloat(f64, value),
                'p' => opt.landscape = value.len > 0 and value[0] == 'l',
                'P' => opt.extra = value,
                'o' => opt.pages = value,
                else => return error.Usage,
            }
        }
        return i;
    }
};
const Point = struct { x: i64 = 0, y: i64 = 0 };
const Document = struct {
    fonts: Fonts,
    opt: Options,
    out: *Io.Writer,
    draw: bool = false,
    in_path: bool = false,
    build: std.ArrayList(Str) = .empty,
    page: usize = 0,
    printed: usize = 0,
    active: bool = false,
    pos: Point = .{},
    start: ?Point = null,
    expected: i64 = 0,
    face: usize = 1,
    size: i64 = 10,
    slant: i64 = 0,
    height: i64 = 0,
    current: ?usize = null,
    current_size: i64 = 0,

    fn finishString(d: *Document) !void {
        const p = d.start orelse return;
        d.start = null;
        if (d.active) try d.out.print(") {d} {d} w\n", .{ p.x, p.y });
    }
    fn endPage(d: *Document) !void {
        try d.finishString();
        d.current = null;
        if (d.active) try d.out.print("cleartomark\nshowpage\nsaveobj restore\n%%EndPage: {d} {d}\n", .{ d.page, d.printed });
        d.active = false;
    }
    fn startPage(d: *Document) !void {
        try d.endPage();
        d.page += 1;
        d.active = selected(d.opt.pages, d.page);
        if (d.active) {
            d.printed += 1;
            try d.out.print("%%Page: {d} {d}\n/saveobj save def\nmark\n{d} pagesetup\n", .{ d.page, d.printed, d.printed });
        }
    }
    fn font(d: *Document, index: usize) !void {
        if (d.current == index and d.current_size == d.size) return;
        try d.finishString();
        if (d.active) {
            const f = &d.fonts.names.items[index];
            f.used = true;
            try d.out.print("{d} /{s} f\n", .{ d.size, f.name });
            if (d.slant != 0 or d.height != 0) try d.out.print("{d} {d} changefont\n", .{ d.slant, if (d.height != 0) d.height else d.size });
            d.current = index;
            d.current_size = d.size;
        }
    }
    fn move(d: *Document, x: i64) !void {
        const delta = x - d.expected;
        if (d.active and @abs(delta) > 1) {
            if (d.start != null and delta == @divTrunc((try d.fonts.get(d.face)).space * d.size, 10)) try d.glyph(" ") else try d.finishString();
        }
        d.pos.x += x;
        d.expected = 0;
    }
    fn glyph(d: *Document, key: Str) anyerror!void {
        var name = key;
        const f = try d.fonts.get(d.face);
        const g = f.glyph(key) orelse blk: {
            if (d.expected != 0) try d.move(0);
            if (try d.fonts.fallback(d.face, key)) |g| break :blk g;
            std.debug.print("tr2post: cannot find glyph <{s}>\n", .{key});
            name = "pw";
            break :blk try d.fonts.fallback(d.face, name) orelse return;
        };
        try d.font(g.font);
        if (g.code == 1) {
            try d.finishString();
            if (d.active) {
                const r = utf.decode(name).?.value;
                try d.out.print("{d} {d} m {d} build_", .{ d.pos.x, d.pos.y, g.width });
                if (r > ' ' and r < 127) try d.out.print("{s}\n", .{name}) else try d.out.print("X{x:0>4}\n", .{r});
                for (d.build.items) |existing| {
                    if (eq(existing, name)) break;
                } else try d.build.append(d.fonts.a, name);
            }
        } else {
            if (d.start == null) {
                if (eq(name, " ")) return;
                d.start = d.pos;
                if (d.active) try d.out.writeByte('(');
            }
            if (d.active) {
                const c: u8 = @truncate(g.code);
                if (c < 32 or c > 126) try d.out.print("\\{o:0>3}", .{c}) else {
                    if (c == '(' or c == ')' or c == '\\') try d.out.writeByte('\\');
                    try d.out.writeByte(c);
                }
            }
        }
        d.expected = @divTrunc(g.width * d.size, 10);
    }
    fn drawing(d: *Document, line: Str) !void {
        if (line.len == 0) return error.MissingDrawFunction;
        d.draw = true;
        try d.finishString();
        var data = line[1..];
        const p = d.pos;
        switch (line[0]) {
            'l' => {
                d.pos.x += try number(&data);
                d.pos.y += try number(&data);
                if (d.active) try d.out.print("{d} {d} {d} {d} Dl\n", .{ p.x, p.y, d.pos.x, d.pos.y });
            },
            'e', 'c' => {
                const x = try number(&data);
                const y = if (line[0] == 'e') try number(&data) else x;
                if (d.active) try d.out.print("{d} {d} {d} {d} De\n", .{ p.x, p.y, x, y });
                d.pos.x += x;
            },
            'a' => {
                const x = try number(&data);
                const y = try number(&data);
                const dx = try number(&data);
                const dy = try number(&data);
                if (d.active) try d.out.print("{d} {d} {d} {d} {d} {d} Da\n", .{ p.x, p.y, x, y, dx, dy });
                d.pos.x += x + dx;
                d.pos.y += y + dy;
            },
            'q', '~' => {
                var a = p;
                var b = p;
                const connect = line[0] == '~';
                var first = true;
                while (true) {
                    const last = trim(data).len == 0;
                    if (!last) {
                        d.pos.x += try number(&data);
                        d.pos.y += try number(&data);
                    }
                    if (d.active and (connect or (!first and !last))) try d.out.print("{d} {d} {d} {d} {d} {d} Ds\n", .{ a.x, a.y, b.x, b.y, d.pos.x, d.pos.y });
                    if (last) break;
                    a = b;
                    b = d.pos;
                    first = false;
                }
            },
            else => return error.UnknownDrawFunction,
        }
    }
    fn control(d: *Document, line: Str) !void {
        var fields = line;
        const command = word(&fields);
        if (command.len == 0) return;
        switch (command[0]) {
            'f' => {
                const pos = try std.fmt.parseInt(usize, word(&fields), 10);
                try d.fonts.mount(pos, word(&fields));
            },
            'S' => {
                d.slant = try number(&fields);
                d.current = null;
            },
            'H' => {
                const h = try number(&fields);
                d.height = if (h == d.size) 0 else h;
                d.current = null;
            },
            'X' => {
                if (!d.active) return;
                const op = word(&fields);
                if (std.mem.startsWith(u8, op, "PI:") or std.mem.startsWith(u8, op, "PictureInclusion:")) {
                    try d.finishString();
                    try @import("postscript/picture.zig").include(d, op);
                } else if (eq(op, "PS") or eq(op, "PostScript")) {
                    try d.finishString();
                    try d.out.print("{s}\n", .{fields});
                } else if ((eq(op, "BeginPath") or eq(op, "BeginObject")) and !d.in_path) {
                    try d.finishString();
                    try d.out.print("gsave\nnewpath\n{d} {d} m\n/inpath true def\n", .{ d.pos.x, d.pos.y });
                    if (eq(op, "BeginObject")) try d.out.print("{s}\n", .{fields});
                    d.in_path = true;
                } else if ((eq(op, "DrawPath") or eq(op, "EndObject")) and d.in_path) {
                    if (eq(op, "EndObject")) try d.out.print("{s}\n", .{fields});
                    try d.out.writeAll("grestore\n/inpath false def\n");
                    d.in_path = false;
                }
            },
            else => {},
        }
    }
    fn convert(d: *Document, input: Str) !void {
        var lines = std.mem.splitScalar(u8, input, '\n');
        while (lines.next()) |line| {
            var rest = line;
            while (rest.len != 0) {
                const op = rest[0];
                rest = rest[1..];
                switch (op) {
                    's' => d.size = try number(&rest),
                    'f' => {
                        const n = try number(&rest);
                        if (n < 0 or n >= d.fonts.mounted.len) return error.InvalidFont;
                        d.face = @intCast(n);
                        _ = try d.fonts.get(d.face);
                    },
                    'c' => try d.glyph(try rune(&rest)),
                    'C' => try d.glyph(word(&rest)),
                    'N' => _ = try number(&rest),
                    '0'...'9' => {
                        if (rest.len == 0 or !std.ascii.isDigit(rest[0])) return error.InvalidMovement;
                        try d.move((op - '0') * 10 + rest[0] - '0');
                        rest = rest[1..];
                        try d.glyph(try rune(&rest));
                    },
                    'h' => try d.move(try number(&rest)),
                    'v', 'H', 'V' => {
                        try d.finishString();
                        const n = try number(&rest);
                        switch (op) {
                            'v' => d.pos.y += n,
                            'H' => d.pos.x = n,
                            else => d.pos.y = n,
                        }
                    },
                    'p' => {
                        _ = try number(&rest);
                        try d.startPage();
                    },
                    'w', ' ', '\t', '\r' => {},
                    'x' => {
                        try d.control(rest);
                        break;
                    },
                    'D' => {
                        try d.drawing(rest);
                        break;
                    },
                    'n', '#' => break,
                    else => return error.UnknownTroffFunction,
                }
            }
        }
        try d.endPage();
    }
    fn include(d: *Document, path: Str, name: Str) !void {
        const file = try std.fs.path.join(d.fonts.a, &.{ d.fonts.root, path, name });
        const f = try Io.Dir.cwd().openFile(d.fonts.io, file, .{});
        defer f.close(d.fonts.io);
        var buf: [8192]u8 = undefined;
        var reader = f.readerStreaming(d.fonts.io, &buf);
        _ = try reader.interface.streamRemaining(d.out);
    }
    pub fn param(d: *Document, name: Str, value: f64) !void {
        var buf: [600]u8 = undefined;
        const text = try (Format{}).render(&buf, @abs(value));
        try d.out.print("/{s} {s}{s} def\n", .{ name, if (value < 0) "-" else "", text });
    }
    fn output(d: *Document, out: *Io.Writer, body: Str) !void {
        d.out = out;
        const path = "postscript/prologues";
        try out.writeAll("%!PS-Adobe-2.0\n%%Version: 0.1\n%%DocumentFonts: (atend)\n%%Pages: (atend)\n%%EndComments\n");
        try d.include(path, "dpost.ps");
        if (d.draw) try d.include(path, "draw.ps");
        try d.include(path, "roundpage.ps");
        try out.writeAll("%%EndProlog\n%%BeginSetup\nmark\n");
        const opt = d.opt;
        if (opt.forms > 1) try out.print("%%FormsPerPage: {d}\n/formsperpage {d} def\n", .{ opt.forms, opt.forms });
        if (opt.aspect != 1) try d.param("aspectratio", opt.aspect);
        if (opt.copies != 1) try out.print("/#copies {d} store\n", .{opt.copies});
        if (opt.landscape) try out.writeAll("/landscape true def\n");
        if (opt.mag != 1) try d.param("magnification", opt.mag);
        if (opt.x != 0.25) try d.param("xoffset", opt.x);
        if (opt.y != 0.25) try d.param("yoffset", opt.y);
        try d.include(path, "Latin1.enc");
        if (opt.extra) |extra| try out.print("{s}\n", .{extra});
        try out.writeAll("setup\n");
        if (opt.forms > 1) {
            try d.include(path, "forms.ps");
            try out.print("{d} setupforms \n", .{opt.forms});
        }
        for (d.build.items) |name| {
            var encoded = Io.Writer.Allocating.init(d.fonts.a);
            var s = name;
            while (utf.decode(s)) |r| {
                s = s[r.width..];
                if (r.value >= 128) try encoded.writer.print("#{x:0>4}", .{r.value}) else {
                    const c: u8 = @intCast(r.value);
                    if (std.ascii.isLower(c) or c == '_') try encoded.writer.writeByte('_');
                    if (c == '#') try encoded.writer.writeByte('#');
                    try encoded.writer.writeByte(c);
                }
            }
            try d.include("troff/font/devutf/charlib", encoded.written());
        }
        try out.writeAll("%%EndSetup\n");
        try out.writeAll(body);
        try out.writeAll("%%Trailer\ndone\n%%DocumentFonts:");
        for (d.fonts.names.items) |f| if (f.used) {
            try out.print(" {s}", .{f.name});
        };
        try out.print("\n%%Pages: {d}\n", .{d.printed});
    }
};

pub fn convertInput(io: Io, a: std.mem.Allocator, root: Str, args: []const [:0]const u8, data: Str, out: *Io.Writer) !void {
    var opt: Options = .{};
    _ = try opt.parse(args);
    var body = Io.Writer.Allocating.init(a);
    var d: Document = .{ .out = &body.writer, .fonts = try Fonts.init(io, a, root), .opt = opt };
    try d.convert(data);
    try d.output(out, body.written());
}

pub fn run(io: Io, gpa: std.mem.Allocator, root: ?Str, args: []const [:0]const u8, out: *Io.Writer) !u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var body = Io.Writer.Allocating.init(a);
    var opt: Options = .{};
    const i = try opt.parse(args);
    var d: Document = .{ .out = &body.writer, .fonts = try Fonts.init(io, a, root orelse "."), .opt = opt };
    if (i == args.len) {
        var buf: [8192]u8 = undefined;
        var input = Io.File.stdin().readerStreaming(io, &buf);
        try d.convert(try input.interface.allocRemaining(a, .unlimited));
    }
    for (args[i..]) |file| {
        const data = Io.Dir.cwd().readFileAlloc(io, file, a, .unlimited) catch {
            std.debug.print("cannot open file {s}\n", .{file});
            continue;
        };
        try d.convert(data);
    }
    try d.output(out, body.written());
    return 0;
}

test "page ranges select logical pages and renumber printed pages" {
    try std.testing.expect(selected("-3,5,7-", 2));
    try std.testing.expect(!selected("-3,5,7-", 4));
    try std.testing.expect(selected("-3,5,7-", 9));
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var body = Io.Writer.Allocating.init(arena.allocator());
    var d: Document = .{ .out = &body.writer, .fonts = try Fonts.init(std.testing.io, arena.allocator(), "."), .opt = .{ .pages = "2" } };
    try d.convert("p1\ns10\nf1\ncX\np2\nH720\nV120\ncA\n72B\nDl 10 20 .\n");
    try std.testing.expectEqualStrings("%%Page: 2 1\n/saveobj save def\nmark\n1 pagesetup\n10 /Times-Roman f\n(AB) 720 120 w\n792 120 802 140 Dl\ncleartomark\nshowpage\nsaveobj restore\n%%EndPage: 2 1\n", body.written());
}
