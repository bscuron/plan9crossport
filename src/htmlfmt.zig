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

const Render = struct {
    a: Allocator,
    out: *Io.Writer,
    opts: Options,
    column: usize = 0,
    breaks: usize = 0,
    pre: bool = false,
    form: bool = false,
    anchor: ?Str = null,
    lists: std.ArrayList(usize) = .empty,

    fn newline(r: *Render, n: usize) void {
        r.breaks = @max(n, r.breaks);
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
        if (r.breaks > 0) {
            if (r.column != 0) try r.out.splatByteAll('\n', r.breaks);
            r.breaks = 0;
            r.column = 0;
        }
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
        const base = r.opts.base;
        const prefix = std.mem.find(u8, base, "://") orelse return href;
        if (std.mem.find(u8, href, "://") != null) return href;
        const end = std.mem.findScalarLast(u8, base, '/') orelse base.len;
        return std.mem.concat(r.a, u8, &.{ if (end < prefix + 3) base else base[0..end], if (std.mem.startsWith(u8, href, "/")) "" else "/", href });
    }
    fn link(r: *Render) !void {
        if (r.anchor) |href| {
            r.anchor = null;
            try r.textRun(try std.fmt.allocPrint(r.a, "[{s}]", .{try r.url(href)}));
        }
    }
    fn render(r: *Render, data: Str) !void {
        if (std.ascii.findIgnoreCase(data, "<meta") != null and std.ascii.findIgnoreCase(data, "charset=") != null) r.opts.encoding = .utf8;
        var scanner = html.Scanner{ .rest = data };
        var hidden: ?Str = null;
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
            if (item.is("script") or item.is("style") or item.is("title")) {
                if (!end and !item.self_closing) hidden = item.text;
            } else if (item.is("a")) {
                if (end) r.anchor = null else if (r.opts.links) {
                    r.anchor = item.attribute("href");
                }
            } else if (item.is("img") and !end and r.opts.links) {
                if (item.attribute("src")) |src| try r.textRun(try std.fmt.allocPrint(r.a, "[image {s}]", .{try r.url(src)}));
                try r.link();
            } else if (item.is("form")) {
                r.form = !end;
                r.newline(2);
            } else if (item.is("input") or item.is("select") or item.is("textarea")) {
                if (!end and r.form and r.opts.links and !std.ascii.eqlIgnoreCase(item.attribute("type") orelse "", "hidden")) try r.word("[formfield]");
            } else if (item.is("hr")) {
                r.newline(1);
                try r.word("=======");
                r.newline(2);
            } else if (item.is("ol") or item.is("ul")) {
                if (end) _ = r.lists.pop() else try r.lists.append(r.a, if (item.is("ol")) 1 else 0);
                r.newline(2);
            } else if (item.is("li")) {
                r.newline(1);
                if (!end) {
                    if (r.lists.items.len != 0 and r.lists.getLast() != 0) {
                        const n = &r.lists.items[r.lists.items.len - 1];
                        try r.word(try std.fmt.allocPrint(r.a, "{d}.", .{n.*}));
                        n.* += 1;
                    } else try r.word("•");
                }
            } else if (item.is("pre")) {
                r.pre = !end;
                r.newline(2);
            } else if (item.is("p") or item.is("blockquote") or item.is("dl") or item.is("address") or (item.text.len == 2 and std.ascii.toLower(item.text[0]) == 'h' and item.text[1] >= '1' and item.text[1] <= '6')) {
                r.newline(2);
            } else if (item.is("table")) r.newline(if (end) 2 else 1) else if (item.is("br") or item.is("div") or item.is("tr") or item.is("td") or item.is("th") or item.is("dt") or item.is("dd")) r.newline(1);
        }
        if (r.column > 0) try r.out.writeByte('\n');
    }
};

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
                    if (args.len == 0) return error.Usage;
                    const val = args[0];
                    args = args[1..];
                    break :blk val;
                };
                if (flag == 'u') {
                    opts.links = true;
                    opts.base = value;
                } else if (flag == 'c') opts.encoding = .utf8 else {
                    opts.width = @import("filesystem.zig").number(value, 10);
                    if (opts.width == 0) return error.Usage;
                }
                break;
            },
            else => return error.Usage,
        };
    }
    var buf: [8192]u8 = undefined;
    for (0..@max(1, args.len)) |i| {
        const f = if (args.len == 0) Io.File.stdin() else Io.Dir.cwd().openFile(io, args[i], .{}) catch |err| {
            std.debug.print("htmlfmt: processing {s}: {s}\n", .{ args[i], @errorName(err) });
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
