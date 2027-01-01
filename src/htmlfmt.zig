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

const h = html.items;
const Render = struct {
    a: Allocator,
    out: *Io.Writer,
    opts: Options,
    column: usize = 0,
    // The output is shared by recursive render calls. Each call resets
    // its column counter, but consults the same trailing bytes for breaks.
    started: bool = false,
    breaks: usize = 0,
    space: bool = false,

    fn newline(r: *Render) !void {
        r.column = 0;
        if (!r.started or r.breaks == 2) return;
        try r.out.writeByte('\n');
        r.breaks += 1;
        r.space = true;
    }

    fn finish(r: *Render) !void {
        if (r.breaks == 0) try r.newline();
    }

    fn word(r: *Render, text: Str) !void {
        if (text.len == 0) return;
        var width: usize = 0;
        var rest = text;
        while (utf.decode(rest)) |c| {
            rest = rest[c.width..];
            width += 1;
        }
        // closingpunct uses strchr, comparing the low byte of a rune.
        const first: u8 = @truncate(utf.decode(text).?.value);
        const spacing = r.started and !r.space and first != 0 and std.mem.findScalar(u8, ".,:;'\")]}>!?", first) == null;
        if (r.column > 0 and r.column + @as(usize, @intFromBool(spacing)) + width > r.opts.width) try r.newline();
        if (r.column > 0 and spacing) {
            try r.out.writeByte(' ');
            r.column += 1;
        }
        try r.out.writeAll(text);
        r.column += width;
        r.started = true;
        r.breaks = 0;
        r.space = std.ascii.isWhitespace(text[text.len - 1]);
    }

    fn textRun(r: *Render, s: Str) !void {
        var start: usize = 0;
        for (s, 0..) |c, i| {
            if (c == ' ' or c == '\n') {
                try r.word(s[start..i]);
                if (c == '\n') try r.newline();
                start = i + 1;
            }
        }
        try r.word(s[start..]);
    }

    fn url(r: *Render, href: Str) !Str {
        const base = baseUrl(r.opts.base) orelse return href;
        if (baseUrl(href) != null) return href;
        const separator: Str = if (base[base.len - 1] == '/' or std.mem.startsWith(u8, href, "/")) "" else "/";
        return std.mem.concat(r.a, u8, &.{ base, separator, href });
    }

    fn items(r: *Render, doc: *const html.Docinfo, head: ?*const h.Item, inherited: usize) (Allocator.Error || Io.Writer.Error)!void {
        r.column = 0;
        var anchor = inherited;
        var current = head;
        while (current) |item| : (current = item.next) {
            if (item.state & h.IFbrk != 0) try r.newline();
            if (item.state & h.IFbrksp != 0) try r.newline();
            switch (item.data) {
                .text => |text| try r.textRun(text.s),
                .rule => {
                    try r.finish();
                    try r.textRun("=======\n");
                },
                .image, .float => |img| {
                    if (item.data == .float) r.column = 0;
                    if (r.opts.links) try r.textRun(try std.fmt.allocPrint(r.a, "[image {s}]", .{try r.url(img.imsrc)}));
                    if (item.data == .float) try r.finish();
                },
                .formfield => if (r.opts.links) try r.word("[formfield]"),
                .table, .float_table => |table| {
                    if (item.data == .float_table) r.column = 0;
                    var cell = table.cells;
                    while (cell) |c| : (cell = c.next) try r.items(doc, c.content, anchor);
                    try r.finish();
                },
                .spacer => {},
            }
            if (r.opts.links and item.anchorid != 0 and item.anchorid != anchor) {
                var link = doc.anchors;
                while (link) |entry| : (link = entry.next) {
                    if (entry.index == item.anchorid) {
                        const href = if (entry.href) |value| try r.url(value) else "NULL URL";
                        try r.textRun(try std.fmt.allocPrint(r.a, "[{s}]", .{href}));
                        break;
                    }
                }
                anchor = item.anchorid;
            }
        }
        try r.finish();
    }

    fn render(r: *Render, data: Str) !void {
        const encoding = if (utf.cistrstr(data, "<meta") != null and utf.cistrstr(data, "charset=") != null) html.Encoding.utf8 else r.opts.encoding;
        var doc = try html.parsehtml(r.a, data, r.opts.base, encoding);
        defer doc.deinit();
        try r.items(&doc, doc.items, 0);
    }
};

/// Render an already decoded UTF-8 body, as htmlfmt -cutf-8 does.
/// A null width selects the command's normal line length.
pub fn renderUtf8(a: Allocator, data: Str, width: ?usize, out: *Io.Writer) !void {
    var opts = Options{ .encoding = .utf8 };
    if (width) |n| opts.width = n;
    var r = Render{ .a = a, .out = out, .opts = opts };
    try r.render(data);
}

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
