const std = @import("std");
const Io = std.Io;
const Str = []const u8;

const Options = struct {
    tab: i64 = 8,
    width: i64 = 70,
    extra: i64 = 0,
    join: bool = true,
};

const Paragraph = struct {
    options: Options,
    out: *Io.Writer,
    indent: ?i64 = null,
    column: i64 = 0,
    after_blank: bool = false,

    fn word(p: *Paragraph, text: Str, indent: i64, first: bool) !void {
        const o = p.options;
        var width: i64 = 0;
        var bytes = text;
        while (@import("utf.zig").decode(bytes)) |r| {
            bytes = bytes[r.width..];
            width += 1;
        }
        if (p.indent != null and (indent != p.indent.? or p.column + 1 + width > o.width or (first and !o.join))) {
            try p.out.writeByte('\n');
            p.indent = null;
        }
        if (p.indent != null) {
            try p.out.writeByte(' ');
            p.column += 1;
        } else if (indent == -1 and !p.after_blank) {
            // fmt consumes the first blank before starting a new output line.
            try p.out.writeByte('\n');
            p.after_blank = true;
            return;
        } else {
            const padding = @max(0, indent + o.extra);
            try p.out.splatByteAll('\t', @intCast(@divTrunc(padding, o.tab)));
            try p.out.splatByteAll(' ', @intCast(@mod(padding, o.tab)));
            p.indent = indent;
            p.column = indent;
            p.after_blank = false;
        }
        try p.out.writeAll(text);
        p.column += width;
    }

    fn line(p: *Paragraph, text: Str) !void {
        var indent: i64 = 0;
        for (text) |c| switch (c) {
            ' ' => indent += 1,
            '\t' => indent += p.options.tab - @mod(indent, p.options.tab),
            else => break,
        };
        var words = std.mem.tokenizeAny(u8, text, " \t");
        var first = true;
        while (words.next()) |s| {
            try p.word(s, indent, first);
            first = false;
        }
        if (first) try p.word("", -1, true);
    }
};

fn format(alloc: std.mem.Allocator, input: *Io.Reader, out: *Io.Writer, opts: Options) !void {
    var p = Paragraph{ .options = opts, .out = out };
    var line = Io.Writer.Allocating.init(alloc);
    defer line.deinit();
    while (true) {
        line.clearRetainingCapacity();
        const n = try input.streamDelimiterEnding(&line.writer, '\n');
        if (input.bufferedLen() != 0) input.toss(1) else if (n == 0) break;
        try p.line(std.mem.sliceTo(line.written(), 0));
    }
    if (p.indent != null) try out.writeByte('\n');
}

fn usage() u8 {
    std.debug.print("usage: fmt [-j] [-i indent] [-l length] [file...]\n", .{});
    return 1;
}

// The original options use atoi, which stops at the first non-digit.
fn decimal(text: Str) i32 {
    const s = std.mem.trimStart(u8, text, &std.ascii.whitespace);
    var end: usize = if (s.len > 0 and (s[0] == '-' or s[0] == '+')) 1 else 0;
    while (end < s.len and std.ascii.isDigit(s[end])) end += 1;
    return std.fmt.parseInt(i32, s[0..end], 10) catch 0;
}

pub fn run(io: Io, alloc: std.mem.Allocator, tabstop: ?Str, argv: []const [:0]const u8, out: *Io.Writer) !u8 {
    var args = argv;
    var o = Options{};
    if (tabstop) |s| {
        const n = decimal(s);
        if (n > 0) o.tab = n;
    }
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        const arg = args[0];
        args = args[1..];
        if (std.mem.eql(u8, arg, "--")) break;
        for (arg[1..], 2..) |flag, next| switch (flag) {
            'j' => o.join = false,
            'i', 'l', 'w' => {
                const text = if (next < arg.len) arg[next..] else blk: {
                    if (args.len == 0) return usage();
                    const val = args[0];
                    args = args[1..];
                    break :blk val;
                };
                const n = decimal(text);
                if (flag == 'i') o.extra = n else o.width = n;
                break;
            },
            else => return usage(),
        };
    }
    if (o.width <= 0) {
        std.debug.print("fmt: line length<=indentation\n", .{});
        return 1;
    }
    var status: u8 = 0;
    for (0..@max(1, args.len)) |i| {
        const f = if (args.len == 0) Io.File.stdin() else Io.Dir.cwd().openFile(io, args[i], .{}) catch |err| {
            std.debug.print("fmt: can't open {s}: {s}\n", .{ args[i], @import("metadata.zig").errorText(err) });
            status = 1;
            continue;
        };
        defer if (args.len != 0) f.close(io);
        var buf: [8192]u8 = undefined;
        var input = f.readerStreaming(io, &buf);
        try format(alloc, &input.interface, out, o);
        if (i + 1 < args.len) try out.writeByte('\n');
    }
    return status;
}

test "fmt joins only matching indents and counts runes" {
    var r = Io.Reader.fixed("日 本\n語 text\n\n\ta\n    b");
    var buf: [100]u8 = undefined;
    var w = Io.Writer.fixed(&buf);
    try format(std.testing.allocator, &r, &w, .{ .width = 7, .tab = 4 });
    try std.testing.expectEqualStrings("日 本 語\ntext\n\n\ta b\n", w.buffered());
}
