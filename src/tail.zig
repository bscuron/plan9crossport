const std = @import("std");
const Io = std.Io;
const Args = []const [:0]const u8;

const Options = struct {
    bytes: bool = false,
    from_start: bool = false,
    reverse: bool = false,
    follow: bool = false,
    count: u64 = 10,
    path: ?[]const u8 = null,
};

fn hasCount(arg: []const u8) bool {
    if (arg.len == 0) return false;
    const index: usize = @intFromBool(arg[0] == '+' or arg[0] == '-');
    return index < arg.len and std.ascii.isDigit(arg[index]);
}

fn parse(argv: Args) !Options {
    var args = argv;
    var opts: Options = .{};
    var numbered = false;
    while (args.len > 0) {
        const arg = args[0];
        if (arg.len < 2 or (arg[0] != '+' and arg[0] != '-')) break;
        const rest = args;
        args = args[1..];
        if (arg[0] == '-' and arg[1] == '-') break;
        var number: []const u8 = arg;
        const legacy = std.ascii.isDigit(arg[1]);
        if (!legacy) {
            if (arg[0] != '-') {
                args = rest;
                break;
            }
            switch (arg[1]) {
                'f' => {
                    opts.follow = true;
                    continue;
                },
                'r' => {
                    opts.reverse = true;
                    continue;
                },
                'c', 'n' => {
                    opts.bytes = arg[1] == 'c';
                    number = arg[2..];
                    if (!hasCount(number)) {
                        if (args.len == 0 or !hasCount(args[0])) return error.Usage;
                        number = args[0];
                        args = args[1..];
                    }
                },
                else => {
                    args = rest;
                    break;
                },
            }
        }
        if (numbered) return error.ExcessOption;
        numbered = true;
        opts.from_start = number[0] == '+';
        if (opts.from_start or number[0] == '-') number = number[1..];
        opts.count = @import("filesystem.zig").number64(number, 0);
        if (opts.count > std.math.maxInt(i64)) return error.LongOverflow;
        if (opts.count > std.math.maxInt(i32)) return error.TooBig;
        if (legacy) {
            var suffix = std.mem.trimStart(u8, number, "+-0123456789");
            if (suffix.len > 0 and std.mem.findScalar(u8, "bcl", suffix[0]) != null) {
                if (suffix[0] == 'b') opts.count *= 1024;
                opts.bytes = suffix[0] != 'l';
                suffix = suffix[1..];
            }
            if (suffix.len != 0) switch (suffix[0]) {
                'r' => opts.reverse = true,
                'f' => opts.follow = true,
                else => return error.Usage,
            };
        }
    }
    if (opts.reverse and (opts.bytes or opts.follow or opts.from_start)) return error.IncompatibleOptions;
    if (opts.reverse and !numbered) opts.count = std.math.maxInt(u64);
    if (opts.from_start and !opts.bytes) opts.count -|= 1;
    if (args.len > 1) return error.Usage;
    if (args.len == 1) opts.path = args[0];
    return opts;
}

// Ignore a single terminating newline, but retain empty lines before it.
fn lastLines(data: []const u8, n: u64) usize {
    var end = data.len;
    if (end == 0 or n == 0) return end;
    if (data[end - 1] == '\n') end -= 1;
    var remaining = n;
    while (std.mem.findScalarLast(u8, data[0..end], '\n')) |index| {
        remaining -= 1;
        if (remaining == 0) return index + 1;
        end = index;
    }
    return 0;
}

fn startOffset(file: Io.File, io: Io, len: u64, n: u64) !u64 {
    var pos = len;
    var remaining = n;
    var block: [8192]u8 = undefined;
    while (pos > 0 and remaining != 0) {
        const size: usize = @intCast(@min(pos, block.len));
        pos -= size;
        if (try file.readPositionalAll(io, block[0..size], pos) != size) return error.LengthChanged;
        var i = size;
        if (pos + size == len and block[i - 1] == '\n') i -= 1;
        while (std.mem.findScalarLast(u8, block[0..i], '\n')) |j| {
            remaining -= 1;
            // reverse() in tail.c seeks to zero when its reverse scan
            // stops on the first byte of an 8 KiB block.
            if (remaining == 0) return if (j == 0) 0 else pos + j + 1;
            i = j;
        }
    }
    return 0;
}

// Walk regular files backwards without retaining the entire output. A line
// crossing a block boundary is emitted by re-reading its suffix forwards.
fn reverseFile(file: Io.File, io: Io, len: u64, count: u64, out: *Io.Writer) !void {
    var pos = len;
    var end = len;
    var remaining = count;
    var block: [8192]u8 = undefined;
    var spill: [8192]u8 = undefined;
    while (pos != 0 and remaining != 0) {
        const size: usize = @intCast(@min(pos, block.len));
        pos -= size;
        if (try file.readPositionalAll(io, block[0..size], pos) != size) return error.LengthChanged;
        var cursor = size;
        if (end == len and pos + size == len and block[cursor - 1] == '\n') {
            cursor -= 1;
            end -= 1;
        }
        while (remaining != 0) {
            const newline = std.mem.findScalarLast(u8, block[0..cursor], '\n');
            if (newline == null and pos != 0) break;
            const start = if (newline) |i| i + 1 else 0;
            try out.writeAll(block[start..cursor]);
            var offset = pos + cursor;
            while (offset < end) {
                const n: usize = @intCast(@min(spill.len, end - offset));
                if (try file.readPositionalAll(io, spill[0..n], offset) != n) return error.LengthChanged;
                try out.writeAll(spill[0..n]);
                offset += n;
            }
            try out.writeByte('\n');
            remaining -= 1;
            cursor = newline orelse return;
            end = pos + cursor;
        }
    }
}

fn writeReverse(data: []const u8, out: *Io.Writer) !void {
    var end = data.len;
    while (end > 0) {
        if (data[end - 1] == '\n') end -= 1;
        const start = if (std.mem.findScalarLast(u8, data[0..end], '\n')) |i| i + 1 else 0;
        try out.writeAll(data[start..end]);
        try out.writeByte('\n');
        end = start;
    }
}

fn trim(data: []const u8, opts: Options) []const u8 {
    const offset = if (opts.bytes) data.len -| @as(usize, @intCast(@min(opts.count, data.len))) else lastLines(data, opts.count);
    return data[offset..];
}

extern "c" fn strerror(code: c_int) [*:0]const u8;

fn zeroError() []const u8 {
    const builtin = @import("builtin");
    if (builtin.link_libc) return std.mem.span(strerror(0));
    return if (builtin.os.tag == .linux) "Success" else "No error";
}

fn rangeError() []const u8 {
    const builtin = @import("builtin");
    if (builtin.link_libc and builtin.os.tag != .windows)
        return std.mem.span(strerror(@backingInt(std.c.E.RANGE)));
    return if (builtin.os.tag == .linux) "Numerical result out of range" else "Result too large";
}

pub fn run(io: Io, alloc: std.mem.Allocator, argv: Args, out: *Io.Writer) !u8 {
    const opts = parse(argv) catch |err| {
        if (err == error.Usage) {
            std.debug.print("usage: tail [-n N] [-c N] [-f] [-r] [+-N[bc][fr]] [file]\n", .{});
        } else std.debug.print("tail: {s}: {s}\n", .{ switch (err) {
            error.IncompatibleOptions => "incompatible options",
            error.ExcessOption => "excess option",
            error.TooBig, error.LongOverflow => "too big",
            error.Usage => unreachable,
        }, if (err == error.LongOverflow) rangeError() else zeroError() });
        return 1;
    };
    const file = if (opts.path) |path| Io.Dir.cwd().openFile(io, path, .{}) catch |err| {
        std.debug.print("tail: {f}: {s}\n", .{ @import("utf.zig").fmtString(path), @import("metadata.zig").errorText(err) });
        return 1;
    } else Io.File.stdin();
    defer if (opts.path != null) file.close(io);
    const stat = try file.stat(io);
    if (stat.kind == .directory) {
        // lib9 allows SEEK_SET on a directory but rejects SEEK_END.
        // fatal("") reports the error and exits with an empty status.
        std.debug.print("tail: : {s}\n", .{if (opts.from_start) "Is a directory" else "bad seek in directory"});
        return 0;
    }
    const regular = stat.kind == .file;
    var skip: u64 = if (opts.from_start) opts.count else 0;
    if (regular) {
        if (opts.reverse) {
            try reverseFile(file, io, stat.size, opts.count, out);
            return 0;
        }
        var offset: u64 = 0;
        if (opts.bytes) {
            if (!opts.from_start and opts.count > stat.size) {
                std.debug.print("tail: : Invalid argument\n", .{});
                return 0;
            }
            offset = if (opts.from_start) opts.count else stat.size - opts.count;
            skip = 0;
        } else if (!opts.from_start) offset = try startOffset(file, io, stat.size, opts.count);
        try io.vtable.fileSeekTo(io.userdata, file, offset);
    }
    const retain = !regular and !opts.from_start;
    var kept: std.ArrayList(u8) = .empty;
    defer kept.deinit(alloc);
    var threshold: usize = 16384;
    var length = stat.size;
    var buf: [8192]u8 = undefined;
    while (true) {
        const size = if (opts.bytes and skip > 0) @min(skip, buf.len) else buf.len;
        const n = file.readStreaming(io, &.{buf[0..@intCast(size)]}) catch |err| {
            if (err != error.EndOfStream) return err;
            if (!opts.follow or !regular) break;
            // An empty copy() pass does not flush skip()'s suffix.
            try Io.sleep(io, .fromSeconds(5), .awake);
            const new_length = try file.length(io);
            if (new_length < length) try io.vtable.fileSeekTo(io.userdata, file, 0);
            length = new_length;
            skip = 0;
            continue;
        };
        if (retain) {
            try kept.appendSlice(alloc, buf[0..n]);
            if (kept.items.len >= threshold) {
                const rest = trim(kept.items, opts);
                @memmove(kept.items[0..rest.len], rest);
                kept.items.len = rest.len;
                threshold = @max(rest.len *| 2, 16384);
            }
        } else {
            // skip() buffers the suffix of the block containing the last
            // skipped newline. Only copy() flushes after each later read.
            const skipping_lines = !opts.bytes and skip > 0;
            var start: usize = 0;
            while (start < n and skip > 0) : (start += 1) {
                if (opts.bytes or buf[start] == '\n') skip -= 1;
            }
            try out.writeAll(buf[start..n]);
            if (!skipping_lines) try out.flush();
        }
    }
    if (retain) {
        const rest = trim(kept.items, opts);
        if (opts.reverse) try writeReverse(rest, out) else try out.writeAll(rest);
    }
    return 0;
}

test "tail line boundaries and reverse partial line" {
    const data = "a\nb\n\nc";
    try std.testing.expectEqualStrings("\nc", data[lastLines(data, 2)..]);
    var buffer: [32]u8 = undefined;
    var out = Io.Writer.fixed(&buffer);
    try writeReverse(data, &out);
    try std.testing.expectEqualStrings("c\n\nb\na\n", out.buffered());
    try std.testing.expectEqual(2048, (try parse(&.{"+2b"})).count);
    try std.testing.expectError(error.IncompatibleOptions, parse(&.{ "-r", "-c2" }));
}
