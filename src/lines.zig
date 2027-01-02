const std = @import("std");
const Io = std.Io;
const byteio = @import("byteio.zig");
const bio = @import("bio.zig");
const Args = []const [:0]const u8;
const errorText = @import("metadata.zig").errorText;

fn usage() u8 {
    std.debug.print("usage: read [-m] [-n nlines] [files...]\n", .{});
    return 1;
}

pub fn read(io: Io, alloc: std.mem.Allocator, argv: Args, out: *Io.Writer) !u8 {
    byteio.restorePipe(io);
    @import("streams.zig").restoreSigio(io);
    var args = argv;
    var multi = false;
    var count: i32 = 0;
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        const flag = args[0];
        args = args[1..];
        if (std.mem.eql(u8, flag, "--")) break;
        for (flag[1..], 2..) |c, i| switch (c) {
            'm' => multi = true,
            'n' => {
                if (i < flag.len) {
                    count = @import("strtol.zig").atoi(flag[i..]);
                } else {
                    if (args.len == 0) return usage();
                    count = @import("strtol.zig").atoi(args[0]);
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
        const path = if (args.len == 0) "<stdin>" else args[i];
        const file = if (args.len == 0) Io.File.stdin() else byteio.openInput(io, args[i]) catch |err| {
            const action = if (err == error.IsDir) "error reading" else "can't open";
            std.debug.print("read: {s} {f}: {s}\n", .{ action, @import("utf.zig").fmtString(path), errorText(err) });
            return 1;
        };
        defer if (args.len != 0) file.close(io);
        var input = ReadInput{ .io = io, .file = file };
        const eof = readLines(alloc, &input, out, if (multi) null else &count) catch |err| {
            if (err == error.OutOfMemory) {
                std.debug.print("read: malloc error: {s}\n", .{errorText(err)});
            } else {
                std.debug.print("read: error reading {f}: {s}\n", .{ @import("utf.zig").fmtString(path), errorText(input.err orelse err) });
            }
            return 1;
        };
        if (eof) status = 1;
    }
    return status;
}

// read.c issues one-byte reads even under -m. This preserves shared file
// offsets and also matters for message-oriented inherited descriptors.
const ReadInput = struct {
    io: Io,
    file: Io.File,
    err: ?anyerror = null,

    fn takeByte(input: *ReadInput) error{ ReadFailed, EndOfStream }!u8 {
        var b: [1]u8 = undefined;
        _ = byteio.read(input.io, input.file, &b) catch |err| {
            if (err == error.EndOfStream) return error.EndOfStream;
            input.err = err;
            return error.ReadFailed;
        };
        return b[0];
    }
};

// EOF is an unsuccessful read only when no bytes remain for a requested line.
fn readLines(alloc: std.mem.Allocator, in: anytype, out: *Io.Writer, limit: ?*i32) !bool {
    while (true) {
        // Wait for newline or EOF before writing. A failed read discards
        // only the unfinished line, including after a buffer expansion.
        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(alloc);
        while (true) {
            const c = in.takeByte() catch |err| switch (err) {
                error.EndOfStream => if (line.items.len == 0) return true else break,
                else => return err,
            };
            if (line.items.len == line.capacity) try line.ensureTotalCapacityPrecise(alloc, line.capacity + 1024);
            line.appendAssumeCapacity(c);
            if (c == '\n') break;
        }
        // lib9 write retries short writes. Its result does not affect status.
        out.writeAll(line.items) catch {};
        out.flush() catch {
            out.end = 0;
        };
        if (limit) |l| {
            l.* -%= 1;
            if (l.* <= 0) return false;
        }
    }
}

// lib9 atoi parses a signed long with strtol(..., 0), then narrows to
// int. A nonpositive count never enters either of uniq's skip loops.
fn lineCount(text: []const u8) u32 {
    const count = @import("strtol.zig").atoi(text);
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

    fn emit(o: Options, out: *bio.Writer, line: []const u8, count: i32) void {
        // pline ignores Bprint failures. Continue scanning so that a later
        // overlong line still affects the status and diagnostic.
        switch (o.mode) {
            'c' => _ = out.print("%4d ", &.{.{ .int = count }}) catch return,
            'd' => if (count == 1) return,
            'u' => if (count != 1) return,
            else => {},
        }
        _ = out.print("%s\n", &.{.{ .str = line }}) catch return;
    }
};

pub fn uniq(io: Io, argv: Args) !u8 {
    // Ignoring Bprint errors does not suppress the inherited SIGPIPE.
    @import("byteio.zig").restorePipe(io);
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
    // NT can open the current directory for an empty relative path.
    // The reference always treats an empty file operand as a failed open.
    const file = if (args.len == 0) Io.File.stdin() else (if (args[0].len == 0)
        error.FileNotFound
    else
        Io.Dir.cwd().openFile(io, args[0], .{})) catch {
        std.debug.print("cannot open {f}\n", .{@import("utf.zig").fmtString(args[0])});
        return 1;
    };
    defer if (args.len != 0) file.close(io);
    if (args.len > 1) {
        std.debug.print("unexpected argument {f}\n", .{@import("utf.zig").fmtString(args[1])});
        return 1;
    }
    var buf: [8192]u8 = undefined;
    var input = file.readerStreaming(io, &buf);
    var out = bio.Writer{ .io = io, .file = .stdout() };
    defer out.term() catch {};
    return groups(&input.interface, &out, opts);
}

fn groups(in: *Io.Reader, out: *bio.Writer, opts: Options) u8 {
    var input = bio.Biobuf{ .reader = in };
    var saved: [8000]u8 = undefined;
    // linec and the duplicate counter are C ints. A wrapped zero is
    // still a live group, so track the presence of its first line separately.
    var first: ?[]const u8 = null;
    var count: i32 = 0;
    while (input.rdline('\n') catch null) |record| {
        if (record.len >= saved.len - 1) {
            std.debug.print("line too long\n", .{});
            return 1;
        }
        const line = std.mem.sliceTo(record[0 .. record.len - 1], 0);
        if (first) |group| {
            const a = opts.key(group);
            const b = opts.key(line);
            if (if (opts.mode == 's') std.mem.startsWith(u8, b, a) else std.mem.eql(u8, a, b)) {
                count +%= 1;
                continue;
            }
            opts.emit(out, group, count);
        }
        @memcpy(saved[0..line.len], line);
        first = saved[0..line.len];
        count = 1;
    }
    if (first) |group| opts.emit(out, group, count);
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
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var out = try bio.Writer.open(std.testing.io, tmp.dir, "groups");
    defer out.term() catch unreachable;
    try std.testing.expectEqual(0, groups(&input, &out, .{ .fields = 1, .mode = 'c' }));
    try std.testing.expectEqualStrings("   2 a x\n   1 c y\n", out.buffer[0..out.buffered()]);
}

test "read leaves following lines available and reports EOF on an empty read" {
    var input = Io.Reader.fixed("first\nlast");
    var out = Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    var remaining: i32 = 1;
    try std.testing.expect(!try readLines(std.testing.allocator, &input, &out.writer, &remaining));
    try std.testing.expectEqualStrings("first\n", out.written());
    try std.testing.expect(!try readLines(std.testing.allocator, &input, &out.writer, &remaining));
    try std.testing.expectEqualStrings("first\nlast", out.written());
    try std.testing.expect(try readLines(std.testing.allocator, &input, &out.writer, &remaining));
}

test "read discards partial lines on a read error" {
    var input = Io.Reader.failing;
    var bytes = "complete\nunfinished".*;
    input.buffer = &bytes;
    input.end = bytes.len;
    var out = Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    try std.testing.expectError(error.ReadFailed, readLines(std.testing.allocator, &input, &out.writer, null));
    try std.testing.expectEqualStrings("complete\n", out.written());
}

test "read allocation failure leaves the failed line unprinted" {
    var storage: [1024]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&storage);
    var input = Io.Reader.fixed("ok\n" ++ @as([1024]u8, @splat('x')) ++ "\ntail");
    var out = Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    try std.testing.expectError(error.OutOfMemory, readLines(fixed.allocator(), &input, &out.writer, null));
    try std.testing.expectEqualStrings("ok\n", out.written());
    try std.testing.expectEqualStrings("tail", input.buffered());
}
