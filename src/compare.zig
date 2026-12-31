const std = @import("std");
const Io = std.Io;
const Command = @import("command.zig").Command;
const Args = []const [:0]const u8;
const Str = []const u8;

fn usage(cmd: Command) u8 {
    if (cmd == .cmp)
        std.debug.print("Usage: cmp [-lsL] file1 file2 [offset1 [offset2] ]\n", .{})
    else
        std.debug.print("usage: comm [-123] file1 file2\n", .{});
    return 1;
}

pub fn run(io: Io, cmd: Command, argv: Args, out: *Io.Writer) !u8 {
    const options: Str = if (cmd == .cmp) "lsL" else "123";
    var flags: [3]bool = @splat(false);
    var args = argv;
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        const arg = args[0];
        args = args[1..];
        if (std.mem.eql(u8, arg, "--")) break;
        for (arg[1..]) |c| flags[std.mem.findScalar(u8, options, c) orelse return usage(cmd)] = true;
    }
    if (args.len < 2) return usage(cmd);
    const silent = cmd == .cmp and flags[1];
    var files: [2]Io.File = undefined;
    var owned = [2]bool{ false, false };
    defer for (owned, 0..) |close, i| {
        if (close) files[i].close(io);
    };
    for (args[0..2], 0..) |path, i| {
        if (cmd == .comm and std.mem.eql(u8, path, "-")) {
            files[i] = .stdin();
            continue;
        }
        files[i] = Io.Dir.cwd().openFile(io, path, .{}) catch |err| {
            if (!silent) {
                const msg: Str = switch (err) {
                    error.FileNotFound => "No such file or directory",
                    error.AccessDenied => "Permission denied",
                    else => @errorName(err),
                };
                std.debug.print("{s}{s}: {s}\n", .{ if (cmd == .comm) "comm: cannot open " else "", path, msg });
            }
            return 1;
        };
        owned[i] = true;
    }
    if (cmd == .cmp) {
        for (args[2..], 0..) |offset, i| {
            if (i >= 2) return usage(cmd);
            const digits = std.mem.trimStart(u8, offset, " \t\r\n");
            const negative = std.mem.startsWith(u8, digits, "-");
            const n = @import("filesystem.zig").number64(digits[@intFromBool(negative)..], 0);
            if (negative and n != 0) {
                if (!silent) std.debug.print("cmp: seek by offset{d}: Invalid argument\n", .{i + 1});
                return 1;
            }
            io.vtable.fileSeekTo(io.userdata, files[i], @min(std.math.maxInt(i64), n)) catch |err| {
                if (!silent) std.debug.print("cmp: seek by offset{d}: {s}\n", .{ i + 1, @errorName(err) });
                return 1;
            };
        }
    }
    var buffers: [2][16384]u8 = undefined;
    var a = files[0].readerStreaming(io, &buffers[0]);
    var b = files[1].readerStreaming(io, &buffers[1]);
    if (cmd == .comm) return merge(&a.interface, &b.interface, flags, out);
    return compare(&a.interface, &b.interface, args, flags, out) catch |err| {
        if (!silent) std.debug.print("cmp: {s}\n", .{@errorName(err)});
        return 1;
    };
}

fn chunk(reader: *Io.Reader) !Str {
    return reader.peekGreedy(1) catch |err| switch (err) {
        error.EndOfStream => "",
        else => return err,
    };
}

fn compare(a: *Io.Reader, b: *Io.Reader, paths: Args, flags: [3]bool, out: *Io.Writer) !u8 {
    const list, const silent, const lines = flags;
    var pos: u64 = 1;
    var line: u64 = 1;
    while (true) {
        const x = try chunk(a);
        const y = try chunk(b);
        const n = @min(x.len, y.len);
        if (n == 0) {
            // Upstream -l succeeds for equal lengths even if bytes differed.
            if (x.len == y.len) return 0;
            if (!silent) try out.print("EOF on {s}\n", .{paths[@intFromBool(y.len == 0)]});
            return 1;
        }
        if (!std.mem.eql(u8, x[0..n], y[0..n])) {
            if (silent) return 1;
            for (x[0..n], y[0..n], 0..) |left, right, i| {
                if (left == right) continue;
                if (list) {
                    try out.print("{d:>6} 0x{x:0>2} 0x{x:0>2}\n", .{ pos + i, left, right });
                } else {
                    try out.print("{s} {s} differ: char {d}", .{ paths[0], paths[1], pos + i });
                    if (lines) try out.print(" line {d}", .{line + std.mem.countScalar(u8, x[0 .. i + 1], '\n')});
                    try out.writeByte('\n');
                    return 1;
                }
            }
        }
        if (lines and !list) line += std.mem.countScalar(u8, x[0..n], '\n');
        a.toss(n);
        b.toss(n);
        pos += n;
    }
}

// comm.c replaces every 2048th byte with a terminator and discards
// unterminated records at EOF. Embedded NUL ends the visible text.
fn record(reader: *Io.Reader, buf: *[2048]u8) !?Str {
    for (buf, 0..) |*c, i| {
        c.* = reader.takeByte() catch |err| switch (err) {
            error.EndOfStream => return null,
            else => return err,
        };
        if (c.* == '\n' or i == buf.len - 1) return std.mem.sliceTo(buf[0..i], 0);
    }
    unreachable;
}

fn order(x: Str, y: Str) std.math.Order {
    const Char = if (comptime @import("builtin").target.cCharSignedness() == .signed) i8 else u8;
    for (0..@min(x.len, y.len) + 1) |i| {
        const left: Char = if (i == x.len) 0 else @bitCast(x[i]);
        const right: Char = if (i == y.len) 0 else @bitCast(y[i]);
        if (left != right) return std.math.order(left, right);
    }
    return .eq;
}

fn merge(a: *Io.Reader, b: *Io.Reader, hide: [3]bool, out: *Io.Writer) !u8 {
    var buf: [2][2048]u8 = undefined;
    var x = try record(a, &buf[0]);
    var y = try record(b, &buf[1]);
    while (x != null or y != null) {
        const col: usize = if (x == null) 1 else if (y == null) 0 else switch (order(x.?, y.?)) {
            .lt => 0,
            .gt => 1,
            .eq => 2,
        };
        if (!hide[col]) {
            for (hide[0..col]) |skip| if (!skip) try out.writeByte('\t');
            try out.writeAll(if (col == 1) y.? else x.?);
            try out.writeByte('\n');
        }
        if (col != 1) x = try record(a, &buf[0]);
        if (col != 0) y = try record(b, &buf[1]);
    }
    return 0;
}

test "cmp counts differing newline and lists byte values" {
    const cases = [_]struct { [3]bool, u8, Str }{
        .{ .{ false, false, true }, 1, "a b differ: char 3 line 3\n" },
        .{ .{ true, false, false }, 0, "     3 0x0a 0xff\n     4 0x01 0x02\n" },
        .{ .{ true, true, false }, 1, "" },
    };
    for (cases) |case| {
        var a = Io.Reader.fixed("a\n\n\x01");
        var b = Io.Reader.fixed("a\n\xff\x02");
        var buf: [128]u8 = undefined;
        var out = Io.Writer.fixed(&buf);
        try std.testing.expectEqual(case[1], try compare(&a, &b, &.{ "a", "b" }, case[0], &out));
        try std.testing.expectEqualStrings(case[2], out.buffered());
    }
}

test "comm preserves duplicate rows, column indentation and record boundaries" {
    var a = Io.Reader.fixed("a\na\x00x\nc\nunfinished");
    var b = Io.Reader.fixed("a\nb\nc\nd\n");
    var buf: [128]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    try std.testing.expectEqual(0, try merge(&a, &b, .{ false, false, false }, &out));
    try std.testing.expectEqualStrings("\t\ta\na\n\tb\n\t\tc\n\td\n", out.buffered());
}
