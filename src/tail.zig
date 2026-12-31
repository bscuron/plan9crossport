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

fn parse(argv: Args) !Options {
    var args = argv;
    var opts: Options = .{};
    var numbered = false;
    while (args.len > 0) {
        const arg = args[0];
        if (arg.len < 2 or (arg[0] != '+' and arg[0] != '-')) break;
        const rest = args;
        args = args[1..];
        if (std.mem.eql(u8, arg, "--")) break;
        var number: []const u8 = arg;
        const legacy = std.ascii.isDigit(arg[1]);
        if (!legacy) {
            if (arg[0] != '-') return error.Usage;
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
                    if (number.len == 0) {
                        if (args.len == 0) return error.Usage;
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
        if (number.len == 0) return error.Usage;
        opts.from_start = number[0] == '+';
        if (opts.from_start or number[0] == '-') number = number[1..];
        var end: usize = 0;
        while (end < number.len and std.ascii.isDigit(number[end])) end += 1;
        if (end == 0) return error.Usage;
        opts.count = std.fmt.parseInt(u31, number[0..end], 10) catch return error.TooBig;
        if (legacy) {
            var suffix = number[end..];
            if (suffix.len > 0 and std.mem.findScalar(u8, "bcl", suffix[0]) != null) {
                if (suffix[0] == 'b') opts.count *= 1024;
                opts.bytes = suffix[0] != 'l';
                suffix = suffix[1..];
            }
            if (std.mem.eql(u8, suffix, "r")) opts.reverse = true else if (std.mem.eql(u8, suffix, "f")) opts.follow = true else if (suffix.len != 0) return error.Usage;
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
            if (remaining == 0) return pos + j + 1;
            i = j;
        }
    }
    return 0;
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

pub fn run(io: Io, alloc: std.mem.Allocator, argv: Args, out: *Io.Writer) !u8 {
    const opts = parse(argv) catch |err| {
        std.debug.print("{s}\n", .{switch (err) {
            error.IncompatibleOptions => "tail: incompatible options: No error",
            error.ExcessOption => "tail: excess option: No error",
            error.TooBig => "tail: too big: No error",
            error.Usage => "usage: tail [-n N] [-c N] [-f] [-r] [+-N[bc][fr]] [file]",
        }});
        return 1;
    };
    const file = if (opts.path) |path| Io.Dir.cwd().openFile(io, path, .{}) catch |err| {
        std.debug.print("tail: {s}: {s}\n", .{ path, @errorName(err) });
        return 1;
    } else Io.File.stdin();
    defer if (opts.path != null) file.close(io);
    const stat = try file.stat(io);
    const regular = stat.kind == .file;
    var skip: u64 = if (opts.from_start) opts.count else 0;
    if (regular) {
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
    const retain = (!regular and !opts.from_start) or opts.reverse;
    var kept: std.ArrayList(u8) = .empty;
    defer kept.deinit(alloc);
    var threshold: usize = 16384;
    var length = stat.size;
    var buf: [8192]u8 = undefined;
    while (true) {
        const n = file.readStreaming(io, &.{&buf}) catch |err| {
            if (err != error.EndOfStream) return err;
            if (!opts.follow or !regular) break;
            try out.flush();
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
            var start: usize = 0;
            while (start < n and skip > 0) : (start += 1) {
                if (opts.bytes or buf[start] == '\n') skip -= 1;
            }
            try out.writeAll(buf[start..n]);
            try out.flush();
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
