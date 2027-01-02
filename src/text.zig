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
// A failed flush disables further output while the command continues.
pub const RuneOutput = struct {
    io: Io,
    out: Io.Writer,
    active: bool = true,

    pub fn init(io: Io, buf: []u8) RuneOutput {
        std.debug.assert(buf.len >= utf.UTFmax);
        return .{ .io = io, .out = .{ .buffer = buf, .vtable = &.{ .drain = drain } } };
    }

    fn drain(out: *Io.Writer, data: []const Str, splat: usize) Io.Writer.Error!usize {
        const self: *RuneOutput = @fieldParentPtr("out", out);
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
    var output = RuneOutput.init(io, &buf);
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

fn stringSpan(out: *Io.Writer, start: u64, values: []const u21) !void {
    if (values.len < 6) return;
    try out.print("{d:>8}: ", .{start});
    for (values) |v| try utf.write(out, v);
    try out.writeAll(if (values.len == 69) " ...\n" else "\n");
}

fn scanStrings(io: Io, file: Io.File, out: *Io.Writer) !void {
    const block = @import("bio.zig").buffer_size;
    var buf: [block + utf.UTFmax - 1]u8 = undefined;
    var pending: usize = 0;
    var values: [69]u21 = undefined;
    var count: usize = 0;
    var pos: u64 = 0;
    var start: u64 = 0;

    // Bgetrune refills a whole block after partial lookahead. EOF and
    // read errors discard any incomplete rune but preserve the final span.
    while (true) {
        const n = @import("byteio.zig").read(io, file, buf[pending..][0..block]) catch break;
        var rest = buf[0 .. pending + n];
        while (utf.fullrune(rest)) {
            const rune = utf.decode(rest).?;
            rest = rest[rune.width..];
            defer pos += rune.width;
            const value = rune.value;
            if ((value >= ' ' and value < 0x7f) or value > 0xa0) {
                // Upstream uses byte offset zero as the unset marker.
                if (start == 0) start = pos;
                values[count] = value;
                count += 1;
                if (count < values.len) continue;
            }
            try stringSpan(out, start, values[0..count]);
            count = 0;
            start = 0;
        }
        pending = rest.len;
        std.mem.copyForwards(u8, buf[0..pending], rest);
    }
    try stringSpan(out, start, values[0..count]);
}

fn stringsFile(io: Io, path: [:0]const u8, out: *Io.Writer) !void {
    const builtin = @import("builtin");
    if (builtin.os.tag == .windows and std.mem.eql(u8, path, "/dev/stdin"))
        return scanStrings(io, .stdin(), out);

    // Bopen reopens /dev/stdin, which can have an independent offset on Linux.
    const file = @import("byteio.zig").openInput(io, path) catch |err| {
        _ = @import("format.zig").fprint(io, .stderr(), "open: %s\n", &.{.{ .str = @import("metadata.zig").errorText(err) }}) catch {};
        return;
    };
    defer file.close(io);
    try scanStrings(io, file, out);
}

pub fn strings(io: Io, args: Args) !u8 {
    @import("byteio.zig").restorePipe(io);
    @import("streams.zig").restoreSigio(io);

    // File titles are unbuffered relative to the shared span Biobuf.
    var buf: [@import("bio.zig").buffer_size]u8 = undefined;
    var spans = RuneOutput.init(io, &buf);
    if (args.len == 0) try stringsFile(io, "/dev/stdin", &spans.out);
    for (args) |name| {
        if (args.len > 1) _ = @import("format.zig").print(io, "%s:\n", &.{.{ .str = name }}) catch {};
        try stringsFile(io, name, &spans.out);
    }
    try spans.out.flush();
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
