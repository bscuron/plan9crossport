const std = @import("std");
const Io = std.Io;
const byteio = @import("byteio.zig");
const utf = @import("utf.zig");
const Args = []const [:0]const u8;
const Base = enum { oct, dec, hex };
const Format = struct {
    address: Base = .hex,
    base: Base = .hex,
    size: u4 = 4,
    kind: enum { number, ascii, rune } = .number,
};
const Options = struct {
    repeats: bool = false,
    swap4: bool = false,
    swap8: bool = false,
    flush: bool = false,
    address: Base = .hex,
    formats: [9]Format = @splat(.{}),
    len: usize = 0,

    fn add(opts: *Options, arg: []const u8) !void {
        // Standalone flags are checked before allocating a format slot.
        if (arg.len > 0 and std.mem.findScalar(u8, "rsSu", arg[0]) != null and arg.len != 1) return error.Usage;
        if (arg.len == 1) switch (arg[0]) {
            'r' => {
                opts.repeats = true;
                return;
            },
            's' => {
                opts.swap4 = true;
                return;
            },
            'S' => {
                opts.swap8 = true;
                return;
            },
            'u' => {
                opts.flush = true;
                return;
            },
            else => {},
        };
        if (arg.len > 0 and arg[0] == 'a') {
            if (arg.len != 2) return error.Usage;
            opts.address = try base(arg[1]);
            return;
        }
        if (opts.len >= opts.formats.len) return error.TooMany;
        var fmt: Format = .{ .address = opts.address };
        for (arg) |c| switch (c) {
            'o', 'd', 'x' => fmt.base = try base(c),
            'b', '1' => fmt.size = 1,
            'w', '2' => fmt.size = 2,
            'l', '4' => fmt.size = 4,
            'v', '8' => fmt.size = 8,
            'c', 'R' => {
                if (arg.len != 1) return error.Usage;
                fmt.kind = if (c == 'R') .rune else .ascii;
            },
            else => return error.Usage,
        };
        opts.formats[opts.len] = fmt;
        opts.len += 1;
    }
};

fn base(c: u8) !Base {
    return switch (c) {
        'o' => .oct,
        'd' => .dec,
        'x' => .hex,
        else => error.Usage,
    };
}

fn number(out: *Io.Writer, value: u64, radix: Base, width: usize, fill: u8) !void {
    var buf: [22]u8 = undefined;
    const digits = switch (radix) {
        .oct => try std.fmt.bufPrint(&buf, "{o}", .{value}),
        .dec => try std.fmt.bufPrint(&buf, "{d}", .{value}),
        .hex => try std.fmt.bufPrint(&buf, "{x}", .{value}),
    };
    try out.splatByteAll(fill, width -| digits.len);
    try out.writeAll(digits);
}

fn words(out: *Io.Writer, data: []const u8, n: usize, fmt: Format) !void {
    const widths = [4][3]u8{ .{ 3, 3, 2 }, .{ 6, 5, 4 }, .{ 11, 10, 8 }, .{ 22, 20, 16 } };
    const width = widths[@ctz(fmt.size)][@backingInt(fmt.base)];
    var i: usize = 0;
    while (i < n) : (i += fmt.size) {
        var value: u64 = 0;
        for (data[i..][0..fmt.size]) |b| value = (value << 8) | b;
        // The reference sign-extends the low 32-bit word before ORing it.
        if (fmt.size == 8 and value & 0x80000000 != 0) value |= 0xffffffff00000000;
        try out.writeByte(' ');
        try number(out, value, fmt.base, width, '0');
    }
}

fn chars(out: *Io.Writer, data: []const u8, n: usize, runes: bool, carry: *usize) !void {
    var i: usize = if (runes) carry.* else 0;
    try out.splatByteAll(' ', 3 * i);
    while (i < n) {
        const c = data[i];
        if (runes and c >= 128) {
            const r = utf.decode(data[i..]).?;
            if (r.width > 1) {
                try out.writeAll("  ");
                try utf.write(out, r.value);
                try out.splatByteAll(' ', @max(1, 3 * @as(usize, @min(n - i, r.width) - 1)));
                i += r.width;
                continue;
            }
        }
        switch (c) {
            '\t' => try out.writeAll(" \\t"),
            '\r' => try out.writeAll(" \\r"),
            '\n' => try out.writeAll(" \\n"),
            8 => try out.writeAll(" \\b"),
            32...126 => try out.print("  {c}", .{c}),
            else => try out.print(" {x:0>2}", .{c}),
        }
        i += 1;
    }
    if (runes) carry.* = i - n;
}

fn dump(in: *Io.Reader, opts: *const Options, carry: *usize, out: *Io.Writer) !void {
    var addr: u64 = 0;
    var data: [32]u8 = undefined;
    var prev: [16]u8 = undefined;
    var left: usize = 0;
    var star = false;
    var ended = false;
    while (true) {
        // Bread keeps all bytes already copied when read fails. Its
        // subsequent calls on the same input return zero.
        var read = left;
        while (read < data.len and !ended) {
            const bytes = in.peekGreedy(1) catch {
                ended = true;
                break;
            };
            const take = @min(bytes.len, data.len - read);
            @memcpy(data[read..][0..take], bytes[0..take]);
            in.toss(take);
            read += take;
        }
        left = 0;
        const n = @min(16, read);
        @memset(data[n..16], 0);
        if (opts.swap4) for (0..4) |i| {
            std.mem.reverse(u8, data[4 * i ..][0..4]);
        };
        if (opts.swap8) for (0..2) |i| {
            std.mem.reverse(u8, data[8 * i ..][0..8]);
        };
        if (opts.repeats and n == 16) {
            if (addr != 0 and std.mem.eql(u8, &prev, data[0..16])) {
                addr += 16;
                if (!star) try out.writeAll("*\n");
                star = true;
                // Upstream discards the lookahead after a repeated row.
                continue;
            }
            prev = data[0..16].*;
            star = false;
        }
        for (opts.formats[0..opts.len], 0..) |fmt, idx| {
            try number(out, addr, fmt.address, 7, if (idx == 0) '0' else ' ');
            try out.writeByte(' ');
            if (fmt.kind == .number) try words(out, &data, n, fmt) else try chars(out, data[0..read], n, fmt.kind == .rune, carry);
            try out.writeByte('\n');
            if (opts.flush) try out.flush();
        }
        addr += n;
        if (n != 16) {
            try number(out, addr, opts.address, 7, '0');
            try out.writeAll(" \n");
            break;
        }
        left = read - n;
        @memcpy(data[0..left], data[16..read]);
    }
}

// Bvprint fills a Bio block without splitting a rune. A normal file
// writer can send the overflowing field along with the filled buffer.
const Output = struct {
    io: Io,
    writer: Io.Writer,

    fn drain(out: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const self: *Output = @fieldParentPtr("writer", out);
        const n = @import("format.zig").fillRunes(out, data, splat);
        byteio.writeAll(self.io, .stdout(), out.buffered()) catch return error.WriteFailed;
        out.end = 0;
        return n;
    }
};

pub fn run(io: Io, argv: Args, buf: []u8) !u8 {
    byteio.restorePipe(io);
    @import("streams.zig").restoreSigio(io);
    var output: Output = .{
        .io = io,
        .writer = .{ .buffer = buf, .vtable = &.{ .drain = Output.drain } },
    };
    return execute(io, argv, &output.writer) catch |err| {
        if (err != error.WriteFailed) return err;
        std.debug.print("xd: i/o error\n", .{});
        return 1;
    };
}

fn execute(io: Io, argv: Args, out: *Io.Writer) !u8 {
    var args = argv;
    var opts: Options = .{};
    while (args.len != 0 and args[0].len > 1 and args[0][0] == '-') {
        opts.add(args[0][1..]) catch |err| {
            if (err == error.TooMany) std.debug.print("xd: too many formats (max 10)\n", .{}) else std.debug.print("usage: xd [-u] [-r] [-s] [-a{{odx}}] [-c|{{b1w2l4v8}}{{odx}}] ... file ...\n", .{});
            return 1;
        };
        args = args[1..];
    }
    if (opts.len == 0) try opts.add("");
    var status: u8 = 0;
    var inactive = false;
    // fmtr's static nstart is shared by all -R formats and files.
    // A repeated row may suppress the bytes that would clear it.
    var carry: usize = 0;
    for (0..@max(args.len, 1)) |i| {
        const file = if (args.len == 0) Io.File.stdin() else byteio.openInput(io, args[i]) catch {
            std.debug.print("xd: can't open {f}\n", .{utf.fmtString(args[i])});
            status = 1;
            continue;
        };
        defer if (args.len != 0) file.close(io);
        if (inactive) return error.WriteFailed;
        if (args.len > 1) {
            try utf.writeFmtString(out, args[i]);
            try out.writeByte('\n');
        }
        var buf: [8192]u8 = undefined;
        var reader = file.readerStreaming(io, &buf);
        try dump(&reader.interface, &opts, &carry, out);
        // xd ignores Bflush after the final address. A failed flush
        // deactivates Bio, so the next file title triggers xprint's error.
        if (opts.flush) out.flush() catch {
            out.end = 0;
            inactive = true;
        };
    }
    // Bio's exit handler does not propagate a final write failure.
    out.flush() catch {
        out.end = 0;
    };
    return status;
}

test "xd pads only the last word and prints the final byte offset" {
    var in = Io.Reader.fixed("abc");
    var buf: [64]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    var carry: usize = 0;
    try dump(&in, &.{ .len = 1 }, &carry, &out);
    try std.testing.expectEqualStrings("0000000  61626300\n0000003 \n", out.buffered());
}

test "xd checks malformed standalone flags before format capacity" {
    var opts: Options = .{};
    for (0..9) |_| try opts.add("8d");
    for ([_][]const u8{ "sS", "rS", "uu", "a", "ade" }) |arg|
        try std.testing.expectError(error.Usage, opts.add(arg));
    try opts.add("ao");
    try std.testing.expectError(error.TooMany, opts.add("R"));
}

test "xd preserves the bytes buffered before a read failure" {
    var input = Io.Reader.failing;
    var bytes = "abc".*;
    input.buffer = &bytes;
    input.end = bytes.len;
    var buf: [64]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    var carry: usize = 0;
    try dump(&input, &.{ .len = 1 }, &carry, &out);
    try std.testing.expectEqualStrings("0000000  61626300\n0000003 \n", out.buffered());
}
