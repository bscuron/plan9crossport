const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const utf = @import("utf.zig");
const format = @import("format.zig");
const byteio = @import("byteio.zig");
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
    if (cmd == .comm) {
        byteio.restorePipe(io);
        @import("streams.zig").restoreSigio(io);
    }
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
    for (args[0..2], 0..) |arg, i| {
        // comm opens #d/0 for each dash, giving each input its own
        // Bio buffer and, on Linux regular files, an independent offset.
        const dash = cmd == .comm and std.mem.eql(u8, arg, "-");
        if (dash and builtin.os.tag == .windows) {
            files[i] = .stdin();
            continue;
        }
        const path: [:0]const u8 = if (dash) "/dev/fd/0" else arg;
        // Opening /dev/fd/N (including a closed stdin) on BSD can
        // legitimately return EBADF. Zig's general open wrapper treats
        // this as a bug in its directory handle. Keep the host errno
        // available for lib9's %r, including for symlinks to these paths.
        if (builtin.link_libc and builtin.os.tag != .windows and cmd == .comm) {
            const fd = std.c.openat(std.posix.AT.FDCWD, path.ptr, .{ .ACCMODE = .RDONLY });
            if (fd < 0) {
                _ = format.fprint(io, .stderr(), "comm: cannot open %s: %r\n", &.{.{ .str = path }}) catch {};
                return 1;
            }
            files[i] = .{ .handle = fd, .flags = .{ .nonblocking = false } };
            owned[i] = true;
            continue;
        }
        // An empty path can open the working directory on Windows.
        const name = if (cmd == .comm) byteio.nullDevice(path) orelse path else path;
        files[i] = (if (cmd == .comm and path.len == 0) error.FileNotFound else Io.Dir.cwd().openFile(io, name, .{})) catch |err| {
            if (!silent) {
                const msg = @import("metadata.zig").errorText(err);
                if (cmd == .comm)
                    std.debug.print("comm: cannot open {f}: {s}\n", .{ utf.fmtString(path), msg })
                else if (path.len == 0)
                    std.debug.print("{s}\n", .{msg})
                else
                    std.debug.print("{s}: {s}\n", .{ path, msg });
            }
            return 1;
        };
        owned[i] = true;
    }
    var overflow: [2]bool = @splat(false);
    if (cmd == .cmp) {
        for (args[2..], 0..) |offset, i| {
            if (i >= 2) return usage(cmd);
            const n = @import("strtol.zig").atol(offset);
            if (n < 0) {
                if (!silent) std.debug.print("cmp: seek by offset{d}: Invalid argument\n", .{i + 1});
                return 1;
            }
            // cmp.c reads 64 KiB after seeking. If the resulting end
            // offset would overflow off_t, model the failed read without
            // issuing a system call with an unrepresentable range.
            overflow[i] = n > std.math.maxInt(i64) - 65536;
            io.vtable.fileSeekTo(io.userdata, files[i], if (overflow[i]) 0 else @intCast(n)) catch |err| {
                if (!silent) std.debug.print("cmp: seek by offset{d}: {s}\n", .{ i + 1, if (err == error.Unseekable) "Illegal seek" else @import("metadata.zig").errorText(err) });
                return 1;
            };
        }
    }
    if (cmd == .comm) {
        var left = CommInput{ .io = io, .file = files[0] };
        var right = CommInput{ .io = io, .file = files[1] };
        // comm.c calls print once per visible record. vfprint flushes
        // 256-byte blocks without splitting the next encoded rune.
        var block: [256]u8 = undefined;
        var output = format.fmtfdinit(io, .stdout(), &block);
        return merge(&left, &right, flags, &output.out);
    }
    var buffers: [2][65536]u8 = undefined;
    var a = files[0].readerStreaming(io, &buffers[0]);
    var b = files[1].readerStreaming(io, &buffers[1]);
    const left = if (overflow[0]) null else &a.interface;
    const right = if (overflow[1]) null else &b.interface;
    return compare(left, right, args, flags, out);
}

// Both commands call print directly and ignore short or failed writes.
fn print(out: *Io.Writer, comptime fmt: Str, args: anytype) void {
    out.print(fmt, args) catch {
        out.end = 0;
        return;
    };
    out.flush() catch {
        out.end = 0;
    };
}

// cmp.c compares the signed read lengths, including -1 on failure.
// A failed read is shorter than a successful read at EOF.
fn chunk(input: ?*Io.Reader) isize {
    const reader = input orelse return -1;
    const bytes = reader.peekGreedy(1) catch |err| switch (err) {
        error.EndOfStream => return 0,
        error.ReadFailed => return -1,
    };
    return @intCast(bytes.len);
}

fn compare(a: ?*Io.Reader, b: ?*Io.Reader, paths: Args, flags: [3]bool, out: *Io.Writer) !u8 {
    const list, const silent, const lines = flags;
    var pos: u64 = 1;
    var line: u64 = 1;
    while (true) {
        const nx = chunk(a);
        const ny = chunk(b);
        if (nx <= 0 or ny <= 0) {
            // Upstream -l succeeds for equal lengths even if bytes differed.
            if (nx == ny) return 0;
            if (!silent) print(out, "EOF on {f}\n", .{utf.fmtString(paths[@intFromBool(ny < nx)])});
            return 1;
        }
        const n: usize = @intCast(@min(nx, ny));
        const x = a.?.buffered()[0..n];
        const y = b.?.buffered()[0..n];
        if (!std.mem.eql(u8, x, y)) {
            if (silent) return 1;
            for (x, y, 0..) |left, right, i| {
                if (left == right) continue;
                if (list) {
                    print(out, "{d:>6} 0x{x:0>2} 0x{x:0>2}\n", .{ pos + i, left, right });
                } else {
                    print(out, "{f} {f} differ: char {d}", .{ utf.fmtString(paths[0]), utf.fmtString(paths[1]), pos + i });
                    if (lines)
                        print(out, " line {d}\n", .{line + std.mem.countScalar(u8, x[0 .. i + 1], '\n')})
                    else
                        print(out, "\n", .{});
                    return 1;
                }
            }
        }
        // cmp.c counts through b1e, including still-uncompared bytes
        // when the right input delivered a shorter block.
        if (lines and !list) line += std.mem.countScalar(u8, a.?.buffered(), '\n');
        a.?.toss(n);
        b.?.toss(n);
        pos += n;
    }
}

// Bgetc refills a full Bio block, even for a one-byte request. Use
// the byte backend for arbitrary inherited descriptors and handles.
const CommInput = struct {
    io: Io,
    file: Io.File,
    block: [8192]u8 = undefined,
    unread: Str = "",

    fn takeByte(input: *CommInput) !u8 {
        if (input.unread.len == 0) {
            const n = try byteio.read(input.io, input.file, &input.block);
            input.unread = input.block[0..n];
        }
        const c = input.unread[0];
        input.unread = input.unread[1..];
        return c;
    }
};

// comm.c replaces every 2048th byte with a terminator and discards
// unterminated records at EOF. Embedded NUL ends the visible text.
fn record(reader: anytype, buf: *[2048]u8) ?Str {
    for (buf, 0..) |*c, i| {
        // Bgetc reports Beof on read errors as well as at end of input.
        c.* = reader.takeByte() catch return null;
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

fn merge(a: anytype, b: anytype, hide: [3]bool, out: *Io.Writer) !u8 {
    var buf: [2][2048]u8 = undefined;
    var x = record(a, &buf[0]);
    var y = record(b, &buf[1]);
    while (x != null or y != null) {
        const col: usize = if (x == null) 1 else if (y == null) 0 else switch (order(x.?, y.?)) {
            .lt => 0,
            .gt => 1,
            .eq => 2,
        };
        if (!hide[col]) {
            const tabs = std.mem.countScalar(bool, hide[0..col], false);
            print(out, "{s}{f}\n", .{ "\t\t"[0..tabs], utf.fmtString(if (col == 1) y.? else x.?) });
        }
        if (col != 1) x = record(a, &buf[0]);
        if (col != 0) y = record(b, &buf[1]);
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

test "cmp distinguishes a failed read from EOF" {
    var empty = Io.Reader.fixed("");
    var buf: [128]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    const flags: [3]bool = @splat(false);
    try std.testing.expectEqual(0, try compare(null, null, &.{ "a", "b" }, flags, &out));
    try std.testing.expectEqual(1, try compare(null, &empty, &.{ "a", "b" }, flags, &out));
    try std.testing.expectEqual(1, try compare(&empty, null, &.{ "a", "b" }, flags, &out));
    try std.testing.expectEqualStrings("EOF on a\nEOF on b\n", out.buffered());
}
