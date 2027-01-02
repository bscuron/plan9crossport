const std = @import("std");
const Io = std.Io;
const utf = @import("utf.zig");
const Str = []const u8;
const Args = []const [:0]const u8;

fn hex(arg: Str) ?u21 {
    // strchr(hex, 0) finds the terminator, so an empty argument is
    // accepted as zero. A bare "0x" still has an unparsed suffix.
    if (arg.len == 0) return 0;
    const digits = if (std.mem.startsWith(u8, arg, "0x") or std.mem.startsWith(u8, arg, "0X")) arg[2..] else arg;
    if (digits.len == 0) return null;
    for (digits) |c| if (!std.ascii.isHex(c)) return null;
    // unicode.c assigns strtoul's result to int before checking Runemax.
    const parsed = std.fmt.parseInt(u64, digits, 16) catch return null;
    const value: u32 = @truncate(parsed);
    return if (value > utf.max) null else @intCast(value);
}
fn invalid(arg: Str, range: bool) u8 {
    std.debug.print("unicode: bad {s} {f}\n", .{ if (range) "range" else "unicode value", utf.fmtString(arg) });
    return 1;
}
// Bprint flushes before a rune would cross the Bio buffer boundary.
// A failed flush disables output while unicode keeps checking operands.
const UnicodeOutput = struct {
    io: Io,
    out: Io.Writer,
    active: bool = true,

    fn drain(out: *Io.Writer, data: []const Str, splat: usize) Io.Writer.Error!usize {
        const self: *UnicodeOutput = @fieldParentPtr("out", out);
        const n = @import("format.zig").fillRunes(out, data, splat);
        if (self.active) {
            @import("byteio.zig").writeAll(self.io, .stdout(), out.buffered()) catch {
                self.active = false;
            };
        }
        out.end = 0;
        return n;
    }
};

pub fn unicodeCommand(io: Io, argv: Args) !u8 {
    @import("byteio.zig").restorePipe(io);
    @import("streams.zig").restoreSigio(io);
    var buf: [@import("bio.zig").buffer_size]u8 = undefined;
    var output = UnicodeOutput{ .io = io, .out = .{ .buffer = &buf, .vtable = &.{ .drain = UnicodeOutput.drain } } };
    const status = try unicode(argv, &output.out);
    try output.out.flush();
    return status;
}

pub fn unicode(argv: Args, out: *Io.Writer) !u8 {
    var args = argv;
    var numbers = false;
    var text = false;
    while (args.len != 0 and args[0].len > 1 and args[0][0] == '-') {
        const arg = args[0];
        args = args[1..];
        if (std.mem.eql(u8, arg, "--")) break;
        for (arg[1..]) |flag| switch (flag) {
            'n' => numbers = true,
            't' => text = true,
            else => {},
        };
    }
    if (args.len == 0) {
        std.debug.print("usage: unicode {{ [-t] hex hex ... | hexmin-hexmax ... | [-n] char ... }}\n", .{});
        return 1;
    }
    const range = !numbers and std.mem.findScalar(u8, args[0], '-') != null;
    if (args[0].len != 0 and !std.ascii.isHex(args[0][0])) numbers = true;
    for (args) |arg| {
        if (range) {
            const pair = std.mem.cutScalar(u8, arg, '-') orelse return invalid(arg, true);
            // The first character before '-' must itself be hexadecimal.
            if (pair[0].len == 0) return invalid(arg, true);
            const lo = hex(pair[0]) orelse return invalid(arg, true);
            const hi = hex(pair[1]) orelse return invalid(arg, true);
            if (lo > hi) return invalid(arg, true);
            var value = lo;
            while (value <= hi) : (value += 1) {
                try out.print("{x:0>4} ", .{value});
                try utf.write(out, value);
                try out.writeByte(if (value == hi or (value - lo) % 8 == 7) '\n' else '\t');
            }
        } else if (numbers) {
            var rest: Str = arg;
            while (utf.decode(rest)) |rune| {
                if (rune.value == 0x80 and rest[0] != 0x80) {
                    std.debug.print("unicode: invalid utf string {f}\n", .{utf.fmtString(arg)});
                    return 1;
                }
                try out.print("{x:0>4}\n", .{rune.value});
                rest = rest[rune.width..];
            }
        } else {
            const value = hex(arg) orelse return invalid(arg, false);
            try utf.write(out, value);
            if (!text) try out.writeByte('\n');
        }
    }
    return 0;
}
pub fn unutf(io: Io) u8 {
    const byteio = @import("byteio.zig");
    byteio.restorePipe(io);
    @import("streams.zig").restoreSigio(io);

    // Bgetc refills a full Bio block even when Bgetrune has consumed
    // the first bytes of a rune. At EOF it drops that incomplete tail.
    const block = 8192;
    var buf: [block + utf.UTFmax - 1]u8 = undefined;
    var pending: usize = 0;
    while (true) {
        const n = byteio.read(io, .stdin(), buf[pending..][0..block]) catch break;
        var rest = buf[0 .. pending + n];
        while (utf.fullrune(rest)) {
            const rune = utf.decode(rest).?;
            rest = rest[rune.width..];
            // print issues one write per rune. Its caller ignores both
            // short counts and errors and still attempts the next rune.
            var line: ["0x10ffff\n".len]u8 = undefined;
            const text = std.fmt.bufPrint(&line, "0x{x}\n", .{rune.value}) catch unreachable;
            _ = byteio.write(io, .stdout(), text) catch {};
        }
        pending = rest.len;
        std.mem.copyForwards(u8, buf[0..pending], rest);
    }
    return 0;
}
// Upstream writes filenames directly, while spans share an 8 KiB Biobuf.
const Spans = struct {
    dest: *Io.Writer,
    buf: [8192]u8 = undefined,
    used: usize = 0,
    inactive: bool = false,

    fn flush(self: *Spans) void {
        if (self.used == 0) return;
        defer self.used = 0;
        self.writeBlock() catch {
            // Bprint errors disable the Biobuf but leave direct title
            // prints and open diagnostics for later files active.
            self.dest.end = 0;
            self.inactive = true;
        };
    }

    fn writeBlock(self: *Spans) !void {
        try self.dest.writeAll(self.buf[0..self.used]);
        try self.dest.flush();
    }

    fn span(self: *Spans, start: u64, values: []const u21) !void {
        if (self.inactive or values.len < 6) return;
        var bytes: [320]u8 = undefined;
        var out = Io.Writer.fixed(&bytes);
        try out.print("{d:>8}: ", .{start});
        for (values) |v| try utf.write(&out, v);
        try out.writeAll(if (values.len == 69) " ...\n" else "\n");
        var rest = out.buffered();
        while (rest.len != 0) {
            // Bvprint flushes before a rune that would straddle buffers.
            var n = @min(rest.len, self.buf.len - self.used);
            while (n > 0 and n < rest.len and rest[n] & 0xc0 == 0x80) n -= 1;
            if (n == 0) {
                self.flush();
                if (self.inactive) return;
                continue;
            }
            @memcpy(self.buf[self.used..][0..n], rest[0..n]);
            self.used += n;
            rest = rest[n..];
        }
    }
};
fn scan(io: Io, file: Io.File, out: *Spans) !void {
    var buf: [8192]u8 = undefined;
    var input = file.readerStreaming(io, &buf);
    var values: [69]u21 = undefined;
    var count: usize = 0;
    var pos: u64 = 0;
    var start: u64 = 0;
    // Bgetrune terminates the current file on read failure, retaining
    // its final span and allowing subsequent files to be processed.
    while (utf.read(&input.interface) catch null) |rune| {
        const value = rune.value;
        if ((value >= ' ' and value < 0x7f) or value > 0xa0) {
            // Upstream uses byte offset zero as the unset marker.
            if (start == 0) start = pos;
            values[count] = value;
            count += 1;
            pos += rune.width;
            if (count < values.len) continue;
        } else pos += rune.width;
        try out.span(start, values[0..count]);
        count = 0;
        start = 0;
    }
    try out.span(start, values[0..count]);
}
fn title(out: *Io.Writer, name: Str) !void {
    try utf.writeFmtString(out, name);
    try out.writeAll(":\n");
    try out.flush();
}

pub fn strings(io: Io, args: Args, out: *Io.Writer) !u8 {
    var spans = Spans{ .dest = out };
    if (args.len == 0) try scan(io, .stdin(), &spans);
    for (args) |name| {
        if (args.len > 1) {
            title(out, name) catch {
                out.end = 0;
            };
        }
        const file = Io.Dir.cwd().openFile(io, name, .{}) catch |err| {
            std.debug.print("open: {s}\n", .{@import("metadata.zig").errorText(err)});
            continue;
        };
        defer file.close(io);
        try scan(io, file, &spans);
    }
    spans.flush();
    return 0;
}

test "unicode narrows hexadecimal code points and ranges before validation" {
    var buf: [128]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    try std.testing.expectEqual(0, try unicode(&.{ "-t", "100000041", "", "42" }, &out));
    try std.testing.expectEqualStrings("A\x00B", out.buffered());
    out.end = 0;
    try std.testing.expectEqual(0, try unicode(&.{ "0-", "100000041-100000042" }, &out));
    try std.testing.expectEqualStrings("0000 \x00\n0041 A\t0042 B\n", out.buffered());
    try std.testing.expectEqual(null, hex("0x"));
    try std.testing.expectEqual(null, hex("110000"));
    try std.testing.expectEqual(null, hex("10000000000000041"));
}
