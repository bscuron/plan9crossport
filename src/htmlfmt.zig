const std = @import("std");
const Io = std.Io;
const html = @import("html.zig");
const utf = @import("utf.zig");
const Allocator = std.mem.Allocator;
const Str = []const u8;

const Options = struct {
    width: usize = 70,
    links: bool = false,
    base: Str = "",
    encoding: html.Encoding = .latin1,
};

// htmlfmt's baseurl accepts a fixed, case-sensitive set of schemes and
// a prefix of the authority. The last slash, even in a query, ends the base.
fn hostByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '@' or c == '-';
}

fn baseUrl(url: Str) ?Str {
    const scheme = std.mem.find(u8, url, "://") orelse return null;
    for ([_]Str{ "http", "https", "ftp", "file", "gopher", "mailto", "news", "nntp", "telnet", "wais", "prospero" }) |name| {
        if (std.mem.eql(u8, url[0..scheme], name)) break;
    } else return null;
    var end = scheme + 3;
    if (end == url.len or !hostByte(url[end])) return null;
    while (end < url.len) : (end += 1) {
        if (hostByte(url[end])) continue;
        if ((url[end] == '.' or url[end] == ':') and end + 1 < url.len and hostByte(url[end + 1])) continue;
        break;
    }
    const slash = std.mem.findScalarLast(u8, url, '/').?;
    return url[0..@max(end, slash)];
}

const List = struct {
    style: Str,
    count: i64,

    fn typeOf(item: html.Item, default: Str) Str {
        const value = item.attribute("type") orelse return default;
        if (value.len == 1 and std.mem.findScalar(u8, "aAiI1", value[0]) != null) return value;
        for ([_]Str{ "circle", "square", "disc" }) |kind| if (std.ascii.eqlIgnoreCase(value, kind)) return kind;
        return default;
    }

    fn counter(item: html.Item, attr: Str, default: i64) i64 {
        return std.fmt.parseInt(i64, item.attribute(attr) orelse return default, 10) catch default;
    }

    fn marker(list: *List, a: Allocator, item: html.Item) !Str {
        list.style = typeOf(item, list.style);
        const n = counter(item, "value", list.count);
        list.count = n +| 1;
        switch (list.style[0]) {
            '1' => return std.fmt.allocPrint(a, "{d}.", .{n}),
            'i', 'I' => {
                const roman = [_]Str{ "I.", "II.", "III.", "IV.", "V.", "VI.", "VII.", "VIII.", "IX.", "X.", "XI.", "XII.", "XIII.", "XIV.", "XV." };
                const value = roman[@intCast(std.math.clamp(n, 1, roman.len) - 1)];
                return if (list.style[0] == 'I') value else try std.ascii.allocLowerString(a, value);
            },
            'a', 'A' => {
                // libhtml listmark tests the sum as its condition instead
                // of adding the index to the character after the test.
                const lower = list.style[0] == 'a';
                if (n <= 26) return if (lower or n > 1) "a." else "A.";
                return if (lower or @mod(n - 1, 26) != 0) "aa." else "Aa.";
            },
            's' => return "∎",
            'c' => return "∘",
            else => return "•",
        }
    }
};

fn validInput(item: html.Item) bool {
    const kind = item.attribute("type") orelse return true;
    if (std.ascii.eqlIgnoreCase(kind, "checkbox")) return item.attribute("name") != null;
    if (std.ascii.eqlIgnoreCase(kind, "radio")) return item.attribute("name") != null and item.attribute("value") != null;
    if (std.ascii.eqlIgnoreCase(kind, "image")) return item.attribute("src") != null;
    return true;
}

fn floating(item: html.Item) bool {
    const alignment = item.attribute("align") orelse "";
    return std.ascii.eqlIgnoreCase(alignment, "left") or std.ascii.eqlIgnoreCase(alignment, "right");
}

// libhtml collects the cell contents separately, then places the entire
// table at its closing tag. Text outside cells stays in the parent flow.
const Table = struct {
    const Cell = struct {
        output: Io.Writer.Allocating,
        content: Render,
    };
    parent: *Render,
    aligned: bool,
    caption: bool = false,
    cells: std.ArrayList(*Cell) = .empty,

    fn beginCell(t: *Table) !*Render {
        const parent = t.parent;
        const cell = try parent.a.create(Cell);
        cell.output = Io.Writer.Allocating.init(parent.a);
        cell.content = .{ .a = parent.a, .out = &cell.output.writer, .opts = parent.opts, .anchor = parent.anchor };
        try t.cells.append(parent.a, cell);
        return &cell.content;
    }

    fn finish(t: Table, closed: bool) !*Render {
        const parent = t.parent;
        if (t.cells.items.len == 0) return parent;
        // Floats and tables implicitly closed at EOF omit the initial break.
        if (closed and !t.aligned) parent.newline(1);
        for (t.cells.items) |cell| {
            const text = cell.output.written();
            if (text.len == 0) {
                parent.newline(1);
                continue;
            }
            if (cell.content.leading_break) parent.breaks = @min(2, parent.breaks + 1);
            try parent.flushBreaks();
            try parent.out.writeAll(text);
            parent.column = cell.content.column;
            parent.newline(1);
        }
        if (parent.anchor != null) {
            try parent.link();
            parent.newline(1);
        } else if (closed) parent.newline(2);
        return parent;
    }
};

const Render = struct {
    a: Allocator,
    out: *Io.Writer,
    opts: Options,
    column: usize = 0,
    breaks: usize = 0,
    pre: bool = false,
    leading_break: bool = false,
    anchor: ?Str = null,
    lists: std.ArrayList(List) = .empty,

    fn newline(r: *Render, n: usize) void {
        r.breaks = @max(n, r.breaks);
    }
    fn flushBreaks(r: *Render) !void {
        if (r.breaks == 0) return;
        if (r.column != 0) {
            try r.out.splatByteAll('\n', r.breaks);
        } else r.leading_break = true;
        r.breaks = 0;
        r.column = 0;
    }
    fn word(r: *Render, text: Str) !void {
        if (text.len == 0) return;
        var width: usize = 0;
        var rest = text;
        while (utf.decode(rest)) |c| {
            rest = rest[c.width..];
            width += 1;
        }
        const spacing = std.mem.findScalar(u8, ".,:;'\") ]}>!?", text[0]) == null;
        if (r.column > 0 and r.column + @as(usize, @intFromBool(spacing)) + width > r.opts.width) r.newline(1);
        try r.flushBreaks();
        if (r.column > 0 and spacing) {
            try r.out.writeByte(' ');
            r.column += 1;
        }
        try r.out.writeAll(text);
        r.column += width;
    }
    fn textRun(r: *Render, s: Str) !void {
        var start: usize = 0;
        var i: usize = 0;
        while (i < s.len) {
            const c = utf.decode(s[i..]).?;
            if (c.value == 160 or (c.value < 128 and std.ascii.isWhitespace(@intCast(c.value)))) {
                try r.word(s[start..i]);
                if (c.value == '\n' and r.pre) r.newline(1);
                start = i + c.width;
            }
            i += c.width;
        }
        try r.word(s[start..]);
    }
    fn url(r: *Render, value: Str) !Str {
        const href = try html.decode(r.a, value, r.opts.encoding);
        const base = baseUrl(r.opts.base) orelse return href;
        if (baseUrl(href) != null) return href;
        const separator: Str = if (base[base.len - 1] == '/' or std.mem.startsWith(u8, href, "/")) "" else "/";
        return std.mem.concat(r.a, u8, &.{ base, separator, href });
    }
    fn link(r: *Render) !void {
        if (r.anchor) |href| {
            r.anchor = null;
            try r.textRun(try std.fmt.allocPrint(r.a, "[{s}]", .{try r.url(href)}));
        }
    }
    fn render(root: *Render, data: Str) !void {
        var r = root;
        if (utf.cistrstr(data, "<meta") != null and utf.cistrstr(data, "charset=") != null) r.opts.encoding = .utf8;
        // libhtml discards the page when the outer frameset closes.
        // Only buffer the document when that can actually happen.
        var pending = Io.Writer.Allocating.init(root.a);
        const destination = root.out;
        if (std.ascii.findIgnoreCase(data, "</frameset") != null) root.out = &pending.writer;
        defer root.out = destination;
        var framesets: usize = 0;
        var scanner = html.Scanner{ .rest = data };
        var hidden: ?Str = null;
        var tables: std.ArrayList(Table) = .empty;
        var form = false;
        while (scanner.next()) |item| {
            const end = item.kind == .end;
            if (hidden) |name| {
                if (end and item.is(name)) hidden = null;
                continue;
            }
            if (item.kind == .text) {
                const decoded = try html.decode(r.a, item.text, r.opts.encoding);
                try r.textRun(decoded);
                if (std.mem.trim(u8, decoded, " \t\r\n").len != 0) try r.link();
                continue;
            }
            if (item.is("frameset")) {
                if (!end) {
                    framesets += 1;
                } else if (framesets > 0) {
                    framesets -= 1;
                    if (framesets == 0) return;
                }
            } else if (item.is("table")) {
                if (end) {
                    if (tables.pop()) |t| r = try t.finish(true);
                } else try tables.append(root.a, .{ .parent = r, .aligned = floating(item) });
            } else if (item.is("tr") or item.is("td") or item.is("th")) {
                if (tables.items.len == 0) continue;
                const t = &tables.items[tables.items.len - 1];
                r = if (end or item.is("tr")) t.parent else try t.beginCell();
            } else if (item.is("caption")) {
                if (tables.items.len == 0 or end) continue;
                const t = &tables.items[tables.items.len - 1];
                if (!t.caption and !item.self_closing) hidden = item.text;
                t.caption = true;
            } else if (item.is("script") or item.is("style") or item.is("title") or item.is("noframes")) {
                if (!end and !item.self_closing) hidden = item.text;
            } else if (item.is("a")) {
                if (end) r.anchor = null else if (r.opts.links) {
                    r.anchor = item.attribute("href");
                }
            } else if (item.is("img") and !end) {
                const float = floating(item);
                const src = item.attribute("src") orelse continue;
                // Floating content runs through a nested render call, with
                // its own line width but sharing the outer text buffer.
                if (float and r.opts.links and r.breaks == 0) r.column = 0;
                if (r.opts.links) try r.textRun(try std.fmt.allocPrint(r.a, "[image {s}]", .{try r.url(src)}));
                try r.link();
                if (float) r.newline(1);
            } else if (item.is("isindex")) {
                r.newline(2);
                if (!end) {
                    const prompt = item.attribute("prompt") orelse "Index search terms:";
                    try r.textRun(try html.decode(r.a, prompt, r.opts.encoding));
                    try r.link();
                    if (r.opts.links) try r.word("[formfield]");
                    r.newline(2);
                }
            } else if (item.is("form")) {
                form = !end;
                r.newline(2);
            } else if (item.is("input") or item.is("select") or item.is("textarea")) {
                if (!end and form) {
                    if (!item.is("input") and !item.self_closing) hidden = item.text;
                    if (r.opts.links and (!item.is("input") or validInput(item))) {
                        try r.word("[formfield]");
                        try r.link();
                    }
                }
            } else if (item.is("hr")) {
                r.newline(1);
                if (!end) {
                    try r.word("=======");
                    r.newline(2);
                }
            } else if (item.is("ol") or item.is("ul") or item.is("dir") or item.is("menu")) {
                if (end) _ = r.lists.pop() else try r.lists.append(r.a, .{
                    .style = List.typeOf(item, if (item.is("ol")) "1" else "disc"),
                    .count = List.counter(item, "start", 1),
                });
                r.newline(2);
            } else if (item.is("li")) {
                r.newline(1);
                if (!end and r.lists.items.len != 0) {
                    const list = &r.lists.items[r.lists.items.len - 1];
                    try r.word(try list.marker(r.a, item));
                }
            } else if (item.is("pre")) {
                r.pre = !end;
                r.newline(2);
            } else if (item.is("p") or item.is("blockquote") or item.is("dl") or item.is("address") or (item.text.len == 2 and std.ascii.toLower(item.text[0]) == 'h' and item.text[1] >= '1' and item.text[1] <= '6')) {
                r.newline(2);
            } else if ((item.is("br") and !end) or item.is("center") or item.is("div") or item.is("dt") or item.is("dd")) r.newline(1);
        }
        while (tables.pop()) |t| r = try t.finish(false);
        if (r.column > 0) try r.out.writeByte('\n');
        if (root.out != destination) try destination.writeAll(pending.written());
    }
};

fn usage() u8 {
    std.debug.print("usage: htmlfmt [-c charset] [-u URL] [-a] [-l length] [file ...]\n", .{});
    return 1;
}

pub fn run(io: Io, alloc: Allocator, argv: []const [:0]const u8, out: *Io.Writer) !u8 {
    var opts = Options{};
    var args = argv;
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        const arg = args[0];
        args = args[1..];
        if (std.mem.eql(u8, arg, "--")) break;
        for (arg[1..], 2..) |flag, next| switch (flag) {
            'a' => opts.links = true,
            'w', 'l', 'u', 'c' => {
                const value = if (next < arg.len) arg[next..] else blk: {
                    if (args.len == 0) return usage();
                    const val = args[0];
                    args = args[1..];
                    break :blk val;
                };
                if (flag == 'u') {
                    opts.links = true;
                    opts.base = value;
                } else if (flag == 'c') opts.encoding = .utf8 else {
                    const width = @import("strtol.zig").atoi(value);
                    if (width <= 0) return usage();
                    opts.width = @intCast(width);
                }
                break;
            },
            else => return usage(),
        };
    }
    var buf: [8192]u8 = undefined;
    for (0..@max(1, args.len)) |i| {
        const f = if (args.len == 0) Io.File.stdin() else Io.Dir.cwd().openFile(io, args[i], .{}) catch |err| {
            std.debug.print("htmlfmt: processing {s}: {s}\n", .{ args[i], @import("metadata.zig").errorText(err) });
            return 1;
        };
        defer if (args.len != 0) f.close(io);
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        var input = f.readerStreaming(io, &buf);
        var r = Render{ .a = arena.allocator(), .out = out, .opts = opts };
        try r.render(try input.interface.allocRemaining(arena.allocator(), .unlimited));
    }
    return 0;
}

test "htmlfmt text wrapping, relative links and block boundaries" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var buf: [256]u8 = undefined;
    var w = Io.Writer.fixed(&buf);
    var r = Render{ .a = arena.allocator(), .out = &w, .opts = .{ .width = 20, .links = true, .base = "https://host/dir/page" } };
    try r.render("<h2>Title</h2><p>Sample <a href='link'>page</a>.</p>");
    try std.testing.expectEqualStrings("Title\n\nSample page\n[https://host/dir/link]\n.\n", w.buffered());
}

test "htmlfmt uses its legacy URL grammar for links and images" {
    const t = std.testing;
    try t.expect(baseUrl("custom://host/dir/file") == null);
    try t.expect(baseUrl("HTTP://host/") == null);
    try t.expect(baseUrl("file:///local") == null);
    try t.expectEqualStrings("https://user@host.name:8080", baseUrl("https://user@host.name:8080?arg").?);
    try t.expectEqualStrings("ftp://host/a/", baseUrl("ftp://host/a//file").?);
    try t.expectEqualStrings("news://host", baseUrl("news://host..part").?);
}
