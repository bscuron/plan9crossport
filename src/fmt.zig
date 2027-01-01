const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const utf = @import("utf.zig");
const atoi = @import("strtol.zig").atoi;

const Options = struct {
    tab: i32 = 8,
    width: i32 = 70,
    extra: i32 = 0,
    join: bool = true,
};

const Paragraph = struct {
    options: Options,
    out: *Io.Writer,
    indent: ?i32 = null,
    column: i32 = 0,
    after_blank: bool = false,

    fn word(p: *Paragraph, text: Str, indent: i32, first: bool) !void {
        const o = p.options;
        const width: i32 = @bitCast(@as(u32, @truncate(utf.utflen(text))));
        // printwords includes extraindent on both sides of this test.
        // Cancelling it would change the result when either sum wraps.
        if (p.indent != null and (indent != p.indent.? or p.column +% 1 +% width > o.extra +% o.width or (first and !o.join))) {
            try p.out.writeByte('\n');
            p.indent = null;
        }
        if (p.indent != null) {
            try p.out.writeByte(' ');
            p.column +%= 1;
        } else if (indent == -1 and !p.after_blank) {
            // fmt consumes the first blank before starting a new output line.
            try p.out.writeByte('\n');
            p.after_blank = true;
            return;
        } else {
            p.column = indent +% o.extra;
            const padding = @max(0, p.column);
            try p.out.splatByteAll('\t', @intCast(@divTrunc(padding, o.tab)));
            try p.out.splatByteAll(' ', @intCast(@mod(padding, o.tab)));
            p.indent = indent;
            p.after_blank = false;
        }
        // The original counts with utflen, then prints through lib9 %s.
        // The latter drops incomplete trailing runes and replaces bad bytes.
        try utf.writeFmtString(p.out, text);
        p.column +%= width;
    }

    fn line(p: *Paragraph, text: Str) !void {
        var indent: i32 = 0;
        for (text) |c| switch (c) {
            ' ' => indent +%= 1,
            '\t' => {
                indent +%= p.options.tab;
                indent -= @rem(indent, p.options.tab);
            },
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
    // fmt.c parses the entire file before printwords can produce output.
    // Retain the original bytes instead of allocating a node for every word.
    var file = Io.Writer.Allocating.init(alloc);
    defer file.deinit();
    _ = input.streamRemaining(&file.writer) catch |err| switch (err) {
        error.ReadFailed => 0, // Brdstr keeps the partial final line.
        error.WriteFailed => return error.OutOfMemory,
    };
    var p = Paragraph{ .options = opts, .out = out };
    var lines = std.mem.splitScalar(u8, file.written(), '\n');
    while (lines.next()) |line| {
        if (line.len == 0 and lines.index == null) break;
        try p.line(std.mem.sliceTo(line, 0));
    }
    if (p.indent != null) try out.writeByte('\n');
}

fn usage() u8 {
    std.debug.print("usage: fmt [-j] [-i indent] [-l length] [file...]\n", .{});
    return 1;
}

pub fn run(io: Io, alloc: std.mem.Allocator, tabstop: ?Str, argv: []const [:0]const u8, out: *Io.Writer) !u8 {
    var args = argv;
    var o = Options{};
    if (tabstop) |s| {
        const n = atoi(s);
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
                const n = atoi(text);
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
    var inactive = false;
    for (0..@max(1, args.len)) |i| {
        const f = if (args.len == 0) Io.File.stdin() else Io.Dir.cwd().openFile(io, args[i], .{}) catch |err| {
            std.debug.print("fmt: can't open {f}: {s}\n", .{ utf.fmtString(args[i]), @import("metadata.zig").errorText(err) });
            status = 1;
            continue;
        };
        defer if (args.len != 0) f.close(io);
        var buf: [8192]u8 = undefined;
        var input = f.readerStreaming(io, &buf);
        // Bprint and Bputc return values are ignored, including at exit.
        // Continue consuming input and reporting open errors after failure.
        if (inactive) {
            _ = input.interface.discardRemaining() catch {};
            continue;
        }
        format(alloc, &input.interface, out, o) catch |err| {
            if (err != error.WriteFailed) return err;
            out.end = 0;
            inactive = true;
            continue;
        };
        if (i + 1 < args.len) out.writeByte('\n') catch {
            out.end = 0;
            inactive = true;
        };
    }
    out.flush() catch {
        out.end = 0;
    };
    return status;
}

test "fmt joins only matching indents and counts runes" {
    var r = Io.Reader.fixed("日 本\n語 text\n\n\ta\n    b");
    var buf: [100]u8 = undefined;
    var w = Io.Writer.fixed(&buf);
    try format(std.testing.allocator, &r, &w, .{ .width = 7, .tab = 4 });
    try std.testing.expectEqualStrings("日 本 語\ntext\n\n\ta b\n", w.buffered());
}

test "fmt keeps a final partial line after a failed read" {
    var input = Io.Reader.failing;
    var bytes = "one\ntwo".*;
    input.buffer = &bytes;
    input.end = bytes.len;
    var buf: [16]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    try format(std.testing.allocator, &input, &out, .{});
    try std.testing.expectEqualStrings("one two\n", out.buffered());
}
