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

extern "c" fn perror(name: [*:0]const u8) void;

pub fn run(io: Io, cmd: Command, argv: Args, _: *Io.Writer) !u8 {
    byteio.restorePipe(io);
    @import("streams.zig").restoreSigio(io);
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
        files[i] = byteio.openInput(io, path) catch |err| {
            if (builtin.link_libc and builtin.os.tag != .windows) {
                if (cmd == .comm) {
                    _ = format.fprint(io, .stderr(), "comm: cannot open %s: %r\n", &.{.{ .str = path }}) catch {};
                } else if (!silent) perror(path.ptr);
                return 1;
            }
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
    // Both commands use print, with a fresh 256-byte vfprint buffer
    // for each call, and ignore failed or short writes.
    var block: [256]u8 = undefined;
    var output = format.fmtfdinit(io, .stdout(), &block);
    if (cmd == .comm) {
        var left = CommInput{ .io = io, .file = files[0] };
        var right = CommInput{ .io = io, .file = files[1] };
        return merge(&left, &right, flags, &output.out);
    }
    for (args[2..], 0..) |offset, i| {
        if (i >= 2) return usage(cmd);
        if (!cmpSeek(io, files[i], @import("strtol.zig").atol(offset), i, silent)) return 1;
    }
    var a = CmpInput{ .source = .{ .io = io, .file = files[0] } };
    var b = CmpInput{ .source = .{ .io = io, .file = files[1] } };
    return compare(&a, &b, args, flags, &output.out);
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

// p9seek routes directories through seekdir, which has no failure result.
// For other files preserve the native error, including ESPIPE for a
// negative offset on a pipe and host limits on large regular file offsets.
fn cmpSeek(io: Io, file: Io.File, offset: i64, which: usize, silent: bool) bool {
    if (file.stat(io)) |info| {
        if (info.kind == .directory) return true;
    } else |_| {}
    const label: [:0]const u8 = if (which == 0) "cmp: seek by offset1" else "cmp: seek by offset2";
    if (builtin.link_libc and builtin.os.tag != .windows) {
        if (std.c.lseek(file.handle, offset, std.posix.SEEK.SET) >= 0) return true;
        if (!silent) perror(label.ptr);
        return false;
    }
    const message: Str = blk: {
        if (builtin.os.tag == .linux) {
            const linux = std.os.linux;
            var result: i64 = undefined;
            const err = if (@sizeOf(linux.syscall_arg_t) == 4)
                std.posix.errno(linux.llseek(file.handle, offset, &result, std.posix.SEEK.SET))
            else
                std.posix.errno(linux.lseek(file.handle, offset, std.posix.SEEK.SET));
            break :blk switch (err) {
                .SUCCESS => return true,
                .SPIPE => "Illegal seek",
                .OVERFLOW => "Value too large for defined data type",
                else => "Invalid argument",
            };
        }
        if (offset < 0) break :blk "Invalid argument";
        io.vtable.fileSeekTo(io.userdata, file, @intCast(offset)) catch |err|
            break :blk if (err == error.Unseekable) "Illegal seek" else @import("metadata.zig").errorText(err);
        return true;
    };
    if (!silent) std.debug.print("{s}: {s}\n", .{ label, message });
    return false;
}

// cmp.c appends short reads to the unused tail until the 64 KiB buffer
// wraps around. Its -L count depends on exactly where those reads end.
const CmpInput = struct {
    source: ?struct { io: Io, file: Io.File } = null,
    block: [65536]u8 = undefined,
    next: usize = 0,
    unread: Str = "",

    fn chunk(input: ?*CmpInput) isize {
        const r = input orelse return -1;
        if (r.unread.len == 0) {
            const src = r.source orelse return 0;
            if (r.next == r.block.len) r.next = 0;
            const n = byteio.read(src.io, src.file, r.block[r.next..]) catch |err|
                return if (err == error.EndOfStream) 0 else -1;
            r.unread = r.block[r.next..][0..n];
            r.next += n;
        }
        return @intCast(r.unread.len);
    }
};

fn compare(a: ?*CmpInput, b: ?*CmpInput, paths: Args, flags: [3]bool, out: *Io.Writer) !u8 {
    const list, const silent, const lines = flags;
    var pos: u64 = 1;
    var line: u64 = 1;
    while (true) {
        const nx = CmpInput.chunk(a);
        const ny = CmpInput.chunk(b);
        if (nx <= 0 or ny <= 0) {
            // Upstream -l succeeds for equal lengths even if bytes differed.
            if (nx == ny) return 0;
            if (!silent) print(out, "EOF on {f}\n", .{utf.fmtString(paths[@intFromBool(ny < nx)])});
            return 1;
        }
        const n: usize = @intCast(@min(nx, ny));
        const x = a.?.unread[0..n];
        const y = b.?.unread[0..n];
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
        if (lines and !list) line += std.mem.countScalar(u8, a.?.unread, '\n');
        a.?.unread = a.?.unread[n..];
        b.?.unread = b.?.unread[n..];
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
        var a = CmpInput{ .unread = "a\n\n\x01" };
        var b = CmpInput{ .unread = "a\n\xff\x02" };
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
    var empty = CmpInput{};
    var buf: [128]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    const flags: [3]bool = @splat(false);
    try std.testing.expectEqual(0, try compare(null, null, &.{ "a", "b" }, flags, &out));
    try std.testing.expectEqual(1, try compare(null, &empty, &.{ "a", "b" }, flags, &out));
    try std.testing.expectEqual(1, try compare(&empty, null, &.{ "a", "b" }, flags, &out));
    try std.testing.expectEqualStrings("EOF on a\nEOF on b\n", out.buffered());
}
