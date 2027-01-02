const std = @import("std");
const utf = @import("utf.zig");
const Io = std.Io;
const Buffer = std.ArrayList(u8);

const Page = struct {
    alloc: std.mem.Allocator,
    out: *Io.Writer,
    fine: bool = false,
    last: bool = false,
    spaces: bool = false,
    rows: [256]Buffer = @splat(.empty),
    line: Buffer = .empty,
    x: isize = 0,
    y: usize = 0,
    high: usize = 0,
    origin: usize = 0,
    written: usize = 0,
    printed: bool = false,
    offset: usize = 0,
    col: isize = 0,

    // Bputc flushes the previous block only when the next byte arrives.
    fn byte(p: *Page, c: u8) !void {
        if (p.out.end == p.out.buffer.len) try p.out.flush();
        try p.out.writeByte(c);
    }

    fn emit(p: *Page, row: usize, text: []const u8) !void {
        if (text.len == 0) return;
        while (p.written + 2 <= row) : (p.written += 2) {
            try p.byte('\n');
            p.printed = false;
        }
        if (p.written < row) {
            try p.byte(27);
            try p.byte('9');
            p.written += 1;
        }
        if (p.printed) try p.byte('\r');
        var column: isize = 0;
        var target: isize = 0;
        for (text) |c| {
            if (c == ' ') {
                target += 1;
                if (!p.spaces and target & 7 == 0) {
                    try p.byte('\t');
                    column = target;
                }
                continue;
            }
            while (column < target) : (column += 1) try p.byte(' ');
            try p.byte(c);
            column = if (c == '\x08') target - 1 else target + 1;
            target = column;
        }
        p.printed = column != 0;
    }

    fn rowAt(p: *Page, y: usize) *Buffer {
        return &p.rows[y % p.rows.len];
    }

    fn move(p: *Page, forward: bool, n: usize) !void {
        for (0..n) |_| {
            if (!forward and p.y == p.origin) return;
            const old = p.rowAt(p.y);
            old.clearRetainingCapacity();
            try old.appendSlice(p.alloc, std.mem.sliceTo(p.line.items, 0));
            p.y = if (forward) p.y + 1 else p.y - 1;
            p.high = @max(p.high, p.y);
            const new = p.rowAt(p.y);
            if (p.y == p.origin + p.rows.len) {
                try p.emit(p.origin, new.items);
                p.origin += 1;
                new.clearRetainingCapacity();
            }
            // fetch clears through the first NUL only. A zero low byte
            // in an overstrike can leave later bytes in the scratch line.
            @memset(std.mem.sliceTo(p.line.items, 0), 0);
            try p.ensure(new.items.len + 1);
            @memcpy(p.line.items[0..new.items.len], new.items);
            p.line.items[new.items.len] = 0;
            p.offset = 0;
            p.col = 0;
        }
    }

    // Match the zero-initialized scratch array without the 800-byte
    // limit. Keep internal NULs until store, which copies a C string.
    fn ensure(p: *Page, n: usize) !void {
        const old = p.line.items.len;
        if (n <= old) return;
        try p.line.resize(p.alloc, n);
        @memset(p.line.items[old..], 0);
    }

    fn put(p: *Page, c: u21) !void {
        if (p.x < p.col) {
            p.offset = 0;
            p.col = 0;
        }
        while (p.col < p.x) {
            try p.ensure(p.offset + 1);
            const cell = &p.line.items[p.offset];
            if (cell.* == 0) cell.* = ' ';
            // A rune whose low byte is backspace can move lp below zero.
            if (cell.* == '\x08') p.col -= 1 else p.col += 1;
            p.offset += 1;
        }
        while (p.offset < p.line.items.len and p.line.items[p.offset] == '\x08') p.offset += 2;
        try p.ensure(p.offset + utf.UTFmax);
        const cell = p.line.items[p.offset];
        if (p.last or cell == ' ' or cell == 0) {
            p.x += utf.runetochar(p.line.items[p.offset..][0..utf.UTFmax], c);
        } else {
            // outc shifts only the nonzero suffix. It writes the low
            // byte of the overstrike, even for a multibyte rune.
            const at = p.offset + 1;
            const len = std.mem.sliceTo(p.line.items[at..], 0).len;
            try p.ensure(at + 2 + len);
            const tail = p.line.items[at..];
            @memmove(tail[2..][0..len], tail[0..len]);
            tail[0] = '\x08';
            tail[1] = @truncate(c);
            p.offset = 0;
            p.col = 0;
            p.x += 1;
        }
    }

    fn filter(p: *Page, in: *Io.Reader) !void {
        defer p.line.deinit(p.alloc);
        defer for (&p.rows) |*r| r.deinit(p.alloc);
        var half = false;
        while (utf.read(in) catch null) |r| switch (r.value) {
            '\n' => {
                try p.move(true, 2);
                p.x = 0;
            },
            11 => try p.move(false, 2),
            27 => {
                const c = (utf.read(in) catch null) orelse break;
                switch (c.value) {
                    '7' => try p.move(false, 2),
                    '8', '9' => {
                        const forward = c.value == '9';
                        if (p.fine) try p.move(forward, 1) else {
                            if (forward != half) try p.move(forward, 2);
                            half = !half;
                        }
                    },
                    else => {},
                }
            },
            '\r' => p.x = 0,
            '\t' => p.x += 8 - (p.x & 7),
            8 => p.x = @max(0, p.x - 1),
            ' ' => p.x += 1,
            33...126, 128...0x10ffff => try p.put(r.value),
            else => {},
        };
        // Only vertical movement saves the current line in the source filter.
        for (p.origin..p.high + 1) |y| try p.emit(y, p.rowAt(y).items);
        try p.emit(p.high + p.high % 2, " ");
    }
};

pub fn run(io: Io, alloc: std.mem.Allocator, name: []const u8, args: []const [:0]const u8, out: *Io.Writer) !u8 {
    @import("byteio.zig").restorePipe(io);
    @import("streams.zig").restoreSigio(io);
    var p = Page{ .alloc = alloc, .out = out };
    for (args) |arg| {
        if (arg.len < 2 or arg[0] != '-' or std.mem.eql(u8, arg, "--")) break;
        for (arg[1..]) |flag| switch (flag) {
            'b' => p.last = true,
            'x' => p.spaces = true,
            'f' => p.fine = true,
            else => {
                std.debug.print("usage: {f} [-bfx]\n", .{utf.fmtString(name)});
                return 1;
            },
        };
    }
    var buf: [8192]u8 = undefined;
    var input = Io.File.stdin().readerStreaming(io, &buf);
    // The filter ignores Bio read and write errors. A failed output
    // becomes inactive but the input is still consumed through EOF.
    p.filter(&input.interface) catch |err| switch (err) {
        error.WriteFailed => {
            out.end = 0;
            _ = input.interface.discardRemaining() catch {};
            return 0;
        },
        error.OutOfMemory => {
            std.debug.print("{f}: out of memory\n", .{utf.fmtString(name)});
            return 1;
        },
    };
    out.flush() catch {
        out.end = 0;
    };
    return 0;
}

test "col reverse feed, overstrike and half line" {
    var buf: [100]u8 = undefined;
    var w = Io.Writer.fixed(&buf);
    var p = Page{ .alloc = std.testing.allocator, .out = &w, .fine = true };
    var r = Io.Reader.fixed("a\n\x1b7b\x1b9c\n");
    try p.filter(&r);
    try std.testing.expectEqualStrings("a\x08b\x1b9\r c\n\x1b9", w.buffered());
}

test "col grows the scratch row for wide columns and long piles" {
    const t = std.testing;
    var input = Io.Writer.Allocating.init(t.allocator);
    defer input.deinit();
    var expected = Io.Writer.Allocating.init(t.allocator);
    defer expected.deinit();
    try input.writer.splatByteAll('\t', 1024);
    try input.writer.writeAll("a\x08Z\n");
    try expected.writer.splatByteAll(' ', 8192);
    try expected.writer.writeAll("a\x08Z\n");
    for (0..512) |_| {
        try input.writer.writeAll("a\x08");
        try expected.writer.writeAll("a\x08");
    }
    try input.writer.writeAll("a\n");
    try expected.writer.writeAll("a\n");

    var output = Io.Writer.Allocating.init(t.allocator);
    defer output.deinit();
    var p = Page{ .alloc = t.allocator, .out = &output.writer, .spaces = true };
    var r = Io.Reader.fixed(input.written());
    try p.filter(&r);
    try t.expectEqualStrings(expected.written(), output.written());
}
