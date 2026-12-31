const std = @import("std");
const Io = std.Io;
const Args = []const [:0]const u8;
const errorText = @import("metadata.zig").errorText;

fn usage() u8 {
    std.debug.print("usage: read [-m] [-n nlines] [files...]\n", .{});
    return 1;
}

pub fn read(io: Io, argv: Args, out: *Io.Writer) !u8 {
    var args = argv;
    var multi = false;
    var count: u32 = 1;
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        const flag = args[0];
        args = args[1..];
        if (std.mem.eql(u8, flag, "--")) break;
        for (flag[1..], 2..) |c, i| switch (c) {
            'm' => multi = true,
            'n' => {
                if (i < flag.len) {
                    count = lineCount(flag[i..]);
                } else {
                    if (args.len == 0) return usage();
                    count = lineCount(args[0]);
                    args = args[1..];
                }
                break;
            },
            else => return usage(),
        };
    }
    // The reference shares its remaining count across file operands.
    var status: u8 = 0;
    for (0..@max(args.len, 1)) |i| {
        const file = if (args.len == 0) Io.File.stdin() else Io.Dir.cwd().openFile(io, args[i], .{}) catch |err| {
            std.debug.print("read: can't open {s}: {s}\n", .{ args[i], errorText(err) });
            return 1;
        };
        defer if (args.len != 0) file.close(io);
        // Other commands in a shell sequence may share the same stdin.
        var buf: [8192]u8 = undefined;
        var input = file.readerStreaming(io, if (args.len == 0 and !multi) buf[0..1] else &buf);
        const eof = readLines(&input.interface, out, if (multi) null else &count) catch |err| {
            if (err != error.ReadFailed) return err;
            const path = if (args.len == 0) "<stdin>" else args[i];
            std.debug.print("read: error reading {s}: {s}\n", .{ path, errorText(input.err orelse err) });
            return 1;
        };
        if (eof) status = 1;
    }
    return status;
}

// EOF is an unsuccessful read only when no bytes remain for a requested line.
fn readLines(in: *Io.Reader, out: *Io.Writer, limit: ?*u32) !bool {
    while (true) {
        const n = try in.streamDelimiterEnding(out, '\n');
        if (in.seek != in.end) {
            in.toss(1);
            try out.writeByte('\n');
        } else if (n == 0) return true;
        try out.flush();
        if (limit) |l| {
            l.* -|= 1;
            if (l.* == 0) return false;
        }
    }
}

// lib9 atoi parses a signed long with strtol(..., 0), then narrows to
// int. A nonpositive count never enters either of uniq's skip loops.
fn lineCount(text: []const u8) u32 {
    var digits = std.mem.trimStart(u8, text, &std.ascii.whitespace);
    const negative = std.mem.startsWith(u8, digits, "-");
    if (negative or std.mem.startsWith(u8, digits, "+")) digits = digits[1..];
    if (digits.len == 0 or !std.ascii.isDigit(digits[0])) return 0;
    const n = @import("filesystem.zig").number64(digits, 0);
    const limit: u64 = @as(u64, std.math.maxInt(i64)) + @as(u64, @intFromBool(negative));
    const magnitude: u32 = @truncate(@min(n, limit));
    const count: i32 = @bitCast(if (negative) 0 -% magnitude else magnitude);
    return @intCast(@max(0, count));
}

const Options = struct {
    fields: usize = 0,
    letters: usize = 0,
    mode: u8 = 0,

    fn key(o: Options, line: []const u8) []const u8 {
        var rest = line;
        for (0..o.fields) |_| {
            rest = std.mem.trimStart(u8, rest, " \t");
            const end = std.mem.findAny(u8, rest, " \t") orelse return "";
            rest = rest[end..];
        }
        return rest[@min(rest.len, o.letters)..];
    }

    fn emit(o: Options, out: *Io.Writer, line: []const u8, count: usize) !void {
        switch (o.mode) {
            'c' => try out.print("{d:4} ", .{count}),
            'd' => if (count == 1) return,
            'u' => if (count != 1) return,
            else => {},
        }
        try out.print("{s}\n", .{line});
    }
};

pub fn uniq(io: Io, argv: Args, out: *Io.Writer) !u8 {
    var args = argv;
    var opts: Options = .{};
    while (args.len > 0) : (args = args[1..]) {
        const arg = args[0];
        switch (arg[0]) {
            '+' => opts.letters = lineCount(arg[1..]),
            '-' => if (std.ascii.isDigit(arg[1])) {
                opts.fields = lineCount(arg[1..]);
            } else {
                opts.mode = arg[1];
            },
            else => break,
        }
    }
    const file = if (args.len == 0) Io.File.stdin() else Io.Dir.cwd().openFile(io, args[0], .{}) catch {
        std.debug.print("cannot open {s}\n", .{args[0]});
        return 1;
    };
    defer if (args.len != 0) file.close(io);
    if (args.len > 1) {
        std.debug.print("unexpected argument {s}\n", .{args[1]});
        return 1;
    }
    var buf: [8192]u8 = undefined;
    var input = file.readerStreaming(io, &buf);
    return groups(&input.interface, out, opts);
}

fn groups(in: *Io.Reader, out: *Io.Writer, opts: Options) !u8 {
    var buffers: [2][8192]u8 = undefined;
    var index: u1 = 0;
    var first: []const u8 = "";
    var count: usize = 0;
    while (true) {
        var record = Io.Writer.fixed(&buffers[index]);
        // Brdline ends input both on read failure and when a record
        // fills the buffer without a delimiter.
        const len = in.streamDelimiterEnding(&record, '\n') catch break;
        // Brdline only returns complete records.
        if (in.seek == in.end or len >= 8192) break;
        in.toss(1);
        if (len >= 7998) {
            std.debug.print("line too long\n", .{});
            return 1;
        }
        const line = std.mem.sliceTo(record.buffered(), 0);
        if (count != 0) {
            const a = opts.key(first);
            const b = opts.key(line);
            if (if (opts.mode == 's') std.mem.startsWith(u8, b, a) else std.mem.eql(u8, a, b)) {
                count += 1;
                continue;
            }
            try opts.emit(out, first, count);
        }
        first = line;
        index ^= 1;
        count = 1;
    }
    if (count != 0) try opts.emit(out, first, count);
    return 0;
}

test "lib9 counts accept numeric prefixes and narrow to signed int" {
    const t = std.testing;
    try t.expectEqual(8, lineCount("010"));
    try t.expectEqual(0, lineCount("09"));
    try t.expectEqual(2, lineCount("\x0b+0x2suffix"));
    try t.expectEqual(0, lineCount("2147483648"));
    try t.expectEqual(1, lineCount("4294967297"));
    try t.expectEqual(0, lineCount("18446744073709551616"));
    try t.expectEqual(0, lineCount("-1"));
}

test "uniq retains first spelling and ignores incomplete records" {
    var input = Io.Reader.fixed("a x\nb x\nc y\nlast");
    var buf: [64]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    try std.testing.expectEqual(0, try groups(&input, &out, .{ .fields = 1, .mode = 'c' }));
    try std.testing.expectEqualStrings("   2 a x\n   1 c y\n", out.buffered());
}

test "read leaves following lines available and reports EOF on an empty read" {
    var input = Io.Reader.fixed("first\nlast");
    var out = Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    var remaining: u32 = 1;
    try std.testing.expect(!try readLines(&input, &out.writer, &remaining));
    try std.testing.expectEqualStrings("first\n", out.written());
    try std.testing.expect(!try readLines(&input, &out.writer, &remaining));
    try std.testing.expectEqualStrings("first\nlast", out.written());
    try std.testing.expect(try readLines(&input, &out.writer, &remaining));
}
