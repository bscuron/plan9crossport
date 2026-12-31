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
    x: usize = 0,
    y: usize = 0,
    high: usize = 0,
    origin: usize = 0,
    written: usize = 0,
    printed: bool = false,
    offset: usize = 0,
    col: usize = 0,

    fn emit(p: *Page, row: usize, text: []const u8) !void {
        if (text.len == 0) return;
        while (p.written + 2 <= row) : (p.written += 2) {
            try p.out.writeByte('\n');
            p.printed = false;
        }
        if (p.written < row) {
            try p.out.writeAll("\x1b9");
            p.written += 1;
        }
        if (p.printed) try p.out.writeByte('\r');
        var column: usize = 0;
        var target: usize = 0;
        for (text) |c| {
            if (c == ' ') {
                target += 1;
                if (!p.spaces and target % 8 == 0) {
                    try p.out.writeByte('\t');
                    column = target;
                }
                continue;
            }
            try p.out.splatByteAll(' ', target - column);
            try p.out.writeByte(c);
            column = if (c == '\x08') target -| 1 else target + 1;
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
            p.line.clearRetainingCapacity();
            try p.line.appendSlice(p.alloc, new.items);
            p.offset = 0;
            p.col = 0;
        }
    }

    fn put(p: *Page, c: u21) !void {
        if (p.x < p.col) {
            p.offset = 0;
            p.col = 0;
        }
        while (p.col < p.x) {
            if (p.offset == p.line.items.len) try p.line.append(p.alloc, ' ');
            if (p.line.items[p.offset] == 0) p.line.items[p.offset] = ' ';
            if (p.line.items[p.offset] == '\x08') p.col -|= 1 else p.col += 1;
            p.offset += 1;
        }
        while (p.offset + 1 < p.line.items.len and p.line.items[p.offset] == '\x08') p.offset += 2;
        var buf: [4]u8 = undefined;
        const n = try std.unicode.wtf8Encode(c, &buf);
        if (p.offset == p.line.items.len) {
            try p.line.appendSlice(p.alloc, buf[0..n]);
        } else if (p.last or p.line.items[p.offset] == ' ' or p.line.items[p.offset] == 0) {
            if (p.offset + n > p.line.items.len) try p.line.resize(p.alloc, p.offset + n);
            @memcpy(p.line.items[p.offset..][0..n], buf[0..n]);
        } else {
            // Plan 9's outc stores an overstrike as one char, unlike
            // ordinary runes and -b replacements which use runetochar.
            // A zero low byte terminates the row when it is stored.
            try p.line.insert(p.alloc, p.offset + 1, '\x08');
            try p.line.insert(p.alloc, p.offset + 2, @truncate(c));
            p.offset = 0;
            p.col = 0;
            p.x += 1;
            return;
        }
        p.x += n;
    }

    fn filter(p: *Page, in: *Io.Reader) !void {
        defer p.line.deinit(p.alloc);
        defer for (&p.rows) |*r| r.deinit(p.alloc);
        var half = false;
        while (try utf.read(in)) |r| switch (r.value) {
            '\n' => {
                try p.move(true, 2);
                p.x = 0;
            },
            11 => try p.move(false, 2),
            27 => {
                const c = (try utf.read(in)) orelse break;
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
            '\t' => p.x += 8 - p.x % 8,
            8 => p.x -|= 1,
            ' ' => p.x += 1,
            33...126, 128...0x10ffff => try p.put(r.value),
            else => {},
        };
        // Only vertical movement saves the current line in the source filter.
        for (p.origin..p.high + 1) |y| try p.emit(y, p.rowAt(y).items);
        try p.emit(p.high + p.high % 2, " ");
    }
};

pub fn run(io: Io, alloc: std.mem.Allocator, args: []const [:0]const u8, out: *Io.Writer) !u8 {
    var p = Page{ .alloc = alloc, .out = out };
    for (args) |arg| {
        if (arg.len < 2 or arg[0] != '-' or std.mem.eql(u8, arg, "--")) break;
        for (arg[1..]) |flag| switch (flag) {
            'b' => p.last = true,
            'x' => p.spaces = true,
            'f' => p.fine = true,
            else => {
                std.debug.print("usage: col [-bfx]\n", .{});
                return 1;
            },
        };
    }
    var buf: [8192]u8 = undefined;
    var input = Io.File.stdin().readerStreaming(io, &buf);
    try p.filter(&input.interface);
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
