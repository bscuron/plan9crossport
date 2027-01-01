const std = @import("std");
const Io = std.Io;
const Command = @import("command.zig").Command;
const Str = []const u8;
const Args = []const [:0]const u8;
const Options = struct {
    decode: bool = false,
    stdout: bool = false,
    header: bool = true,
    force: bool = false,
    block: bool = true,
    verbose: bool = false,
    bits: u5 = 16,
    fn first(o: Options) u32 {
        return if (o.block) 257 else 256;
    }
    fn limit(o: Options) u32 {
        return @as(u32, 1) << o.bits;
    }
};

// A group holds eight codes. Width changes and table resets pad to the
// end of the current group, while EOF rounds up only to the nearest byte.
const Codes = struct {
    width: u5 = 9,
    group: [18]u8 = @splat(0),
    bit: usize = 0,
    available: usize = 0,
    written: u64 = 3,

    fn wider(c: *Codes, opts: Options, next: u32) bool {
        return (c.width < opts.bits or c.width == 9) and next >= @as(u32, 1) << c.width;
    }
    fn flush(c: *Codes, out: *Io.Writer, final: bool) !void {
        if (c.bit == 0) return;
        const n = if (final) (c.bit + 7) / 8 else c.width;
        try out.writeAll(c.group[0..n]);
        c.written += n;
        c.bit = 0;
    }
    fn emit(c: *Codes, out: *Io.Writer, opts: Options, code: u16, next: u32, reset: bool) !void {
        const pos = c.bit / 8;
        const shift: u5 = @intCast(c.bit % 8);
        const bits = (@as(u32, code) << shift) | (c.group[pos] & ((@as(u32, 1) << shift) - 1));
        const bytes = (shift + c.width + 7) / 8;
        for (0..bytes) |i| c.group[pos + i] = @truncate(bits >> @intCast(8 * i));
        c.bit += c.width;
        const grow = c.wider(opts, next);
        if (c.bit / 8 == c.width or grow or reset) try c.flush(out, false);
        if (reset) c.width = 9 else if (grow) c.width += 1;
    }
    fn take(c: *Codes, in: *Io.Reader, opts: Options, next: u32) !?u16 {
        if (c.wider(opts, next)) {
            c.width += 1;
            c.available = 0;
        }
        if (c.bit + c.width > c.available) {
            c.available = 8 * try in.readSliceShort(c.group[0..c.width]);
            c.bit = 0;
            if (c.available < c.width) return null;
        }
        const bits = std.mem.readInt(u24, c.group[c.bit / 8 ..][0..3], .little);
        const code = (@as(u32, bits) >> @intCast(c.bit % 8)) & ((@as(u32, 1) << c.width) - 1);
        c.bit += c.width;
        return @intCast(code);
    }
};

pub fn encode(alloc: std.mem.Allocator, in: *Io.Reader, out: *Io.Writer, opts: Options) !u8 {
    if (opts.header) try out.writeAll(&.{ 0x1f, 0x9d, @as(u8, opts.bits) | @as(u8, if (opts.block) 0x80 else 0) });
    var table: std.AutoHashMapUnmanaged(u32, u16) = .empty;
    defer table.deinit(alloc);
    var next = opts.first();
    var codes: Codes = .{};
    var total: u64 = 1;
    var checkpoint: u64 = 10000;
    var ratio: u64 = 0;
    var prefix: ?u16 = null;
    while (true) {
        const b = in.takeByte() catch |err| if (err == error.EndOfStream) break else return err;
        const prev = prefix orelse {
            prefix = b;
            continue;
        };
        total += 1;
        const key = (@as(u32, prev) << 8) | b;
        if (table.get(key)) |entry| {
            prefix = entry;
            continue;
        }
        try codes.emit(out, opts, prev, next, false);
        prefix = b;
        if (next < opts.limit()) {
            try table.put(alloc, key, @intCast(next));
            next += 1;
        } else if (opts.block and total >= checkpoint) {
            checkpoint = total + 10000;
            const rate = if (total > 0x7fffff) total / @max(codes.written >> 8, 1) else (total << 8) / codes.written;
            if (rate > ratio) ratio = rate else {
                ratio = 0;
                table.clearRetainingCapacity();
                next = opts.first();
                try codes.emit(out, opts, 256, next, true);
            }
        }
    }
    if (prefix) |last| try codes.emit(out, opts, last, next, false);
    try codes.flush(out, true);
    if (opts.verbose and !opts.stdout) {
        const diff = @as(i128, total) - codes.written;
        const value = if (diff > 214748) @divTrunc(diff, @as(i128, total / 10000)) else @divTrunc(diff * 10000, @as(i128, total));
        const percent = @abs(value);
        std.debug.print("Compression: {s}{d}.{d:0>2}%", .{ if (value < 0) "-" else "", percent / 100, percent % 100 });
    }
    return if (codes.written > total) 2 else 0;
}

fn readHeader(in: *Io.Reader, opts: *Options) !void {
    if (!opts.header) return;
    const magic = in.take(2) catch return error.BadMagic;
    if (magic[0] != 0x1f or magic[1] != 0x9d) return error.BadMagic;
    // compress.c masks getchar() with BIT_MASK, including EOF (-1).
    const flags = in.takeByte() catch |err| if (err == error.EndOfStream) @as(u8, 0xff) else return err;
    opts.block = flags & 0x80 != 0;
    opts.bits = @truncate(flags);
    if (opts.bits > 16) return error.InvalidWidth;
    opts.header = false;
}

fn checkHeader(in: *Io.Reader, opts: *Options, src: Str) !bool {
    readHeader(in, opts) catch |err| {
        switch (err) {
            error.BadMagic => std.debug.print("{s}: not in compressed format\n", .{src}),
            error.InvalidWidth => std.debug.print("{s}: compressed with {d} bits, can only handle 16 bits\n", .{ src, opts.bits }),
            else => return err,
        }
        return false;
    };
    return true;
}

pub fn decodeFilter(alloc: std.mem.Allocator, in: *Io.Reader, out: *Io.Writer) !void {
    var opts: Options = .{};
    if (!try checkHeader(in, &opts, "stdin")) return error.Reported;
    try decode(alloc, in, out, opts);
}

pub fn decode(alloc: std.mem.Allocator, in: *Io.Reader, out: *Io.Writer, initial: Options) !void {
    var opts = initial;
    try readHeader(in, &opts);
    // Even a smaller declared dictionary starts with nine-bit literals.
    const capacity = @max(256, opts.limit());
    const Word = struct { prev: u16, byte: u8 };
    const words = try alloc.alloc(Word, capacity);
    defer alloc.free(words);
    const stack = try alloc.alloc(u8, capacity + 1);
    defer alloc.free(stack);
    var codes: Codes = .{};
    var next = opts.first();
    var previous: ?u16 = null;
    var first: u8 = 0;
    while (try codes.take(in, opts, next)) |code| {
        if (opts.block and code == 256) {
            codes = .{};
            next = opts.first();
            previous = null;
            continue;
        }
        if (code > next or (code > 255 and (previous == null or code >= opts.limit()))) return error.InvalidCode;
        var idx = stack.len;
        var current = code;
        if (current == next) {
            idx -= 1;
            stack[idx] = first;
            current = previous.?;
        }
        while (current >= 256) {
            if (current >= next or idx == 0) return error.InvalidCode;
            idx -= 1;
            stack[idx] = words[current].byte;
            current = words[current].prev;
        }
        first = @intCast(current);
        idx -= 1;
        stack[idx] = first;
        try out.writeAll(stack[idx..]);
        if (previous) |prev| if (next < opts.limit()) {
            words[next] = .{ .prev = prev, .byte = first };
            next += 1;
        };
        previous = code;
    }
}

const os = @import("builtin").os.tag;

fn foreground(io: Io) !bool {
    const err = Io.File.stderr();
    if (!try err.isTty(io)) return false;
    switch (os) {
        .windows => return Io.File.stdin().isTty(io),
        .linux => {
            const linux = std.os.linux;
            var group: linux.pid_t = undefined;
            if (linux.tcgetpgrp(err.handle, &group) != 0 or group <= 0) return false;
            return linux.getpgid(0) == @as(usize, @intCast(group));
        },
        .macos, .openbsd, .netbsd, .freebsd, .dragonfly => {
            const c = struct {
                extern "c" fn tcgetpgrp(fd: c_int) c_int;
                extern "c" fn getpgrp() c_int;
            };
            return c.tcgetpgrp(err.handle) == c.getpgrp();
        },
        else => return false,
    }
}

fn response(r: *Io.Reader) !bool {
    const first = r.takeByte() catch |err| if (err == error.EndOfStream) return false else return err;
    if (first != '\n') _ = r.discardDelimiterInclusive('\n') catch |err| if (err == error.EndOfStream) return false else return err;
    return first == 'y';
}

fn confirm(io: Io, dest: Str) !bool {
    std.debug.print("{s} already exists;", .{dest});
    if (try foreground(io)) {
        std.debug.print(" do you wish to overwrite {s} (y or n)? ", .{dest});
        const tty = if (os == .windows) Io.File.stdin() else Io.File.stderr();
        var byte: [1]u8 = undefined;
        var r = tty.readerStreaming(io, &byte);
        if (response(&r.interface) catch false) return true;
    }
    std.debug.print("\tnot overwritten\n", .{});
    return false;
}

// Read identity from the open file, even if its name has since changed.
fn copyOwner(io: Io, src: Io.File, dest: Io.File) void {
    switch (os) {
        .linux => {
            const linux = std.os.linux;
            var info: linux.Statx = undefined;
            if (linux.statx(src.handle, "", linux.AT.EMPTY_PATH, .{ .UID = true, .GID = true }, &info) != 0) return;
            if (info.mask.UID and info.mask.GID) dest.setOwner(io, info.uid, info.gid) catch {};
        },
        .macos, .openbsd, .netbsd, .freebsd, .dragonfly => {
            var info: std.c.Stat = undefined;
            if (std.c.fstat(src.handle, &info) == 0) dest.setOwner(io, info.uid, info.gid) catch {};
        },
        else => {},
    }
}

test "compress prompts accept lowercase y and consume exactly one complete line" {
    var r = Io.Reader.fixed("no\nyes\nY\n\ny");
    const t = std.testing;
    try t.expect(!try response(&r));
    try t.expect(try response(&r));
    try t.expect(!try response(&r));
    try t.expect(!try response(&r));
    try t.expect(!try response(&r));
}

fn process(io: Io, alloc: std.mem.Allocator, opts: Options, path: ?Str, out: *Io.Writer) !u8 {
    var src: Str = path orelse "stdin";
    const cwd = Io.Dir.cwd();
    var buf: [Io.Dir.max_path_bytes + 2]u8 = undefined;
    var dest: Str = "";
    if (path) |name| {
        const has_suffix = std.mem.endsWith(u8, name, ".Z");
        if (!opts.decode and has_suffix) {
            std.debug.print("{s}: already has .Z suffix -- no change\n", .{src});
            return 0;
        }
        const z = if (has_suffix) name else try std.fmt.bufPrint(&buf, "{s}.Z", .{name});
        if (opts.decode) src = z;
        dest = if (opts.decode) z[0 .. z.len - 2] else z;
    }
    const file = if (path != null) cwd.openFile(io, src, .{}) catch |err| {
        std.debug.print("{s}: {s}\n", .{ src, @import("metadata.zig").errorText(err) });
        return 0;
    } else Io.File.stdin();
    defer if (path != null) file.close(io);
    var inbuf: [8192]u8 = undefined;
    var reader = file.readerStreaming(io, &inbuf);
    var decoding = opts;
    if (opts.decode and !try checkHeader(&reader.interface, &decoding, src)) return @intFromBool(path == null);
    var atomic: ?Io.File.Atomic = null;
    defer if (atomic) |*a| a.deinit(io);
    var outbuf: [8192]u8 = undefined;
    var writer: Io.File.Writer = undefined;
    var overwrite = opts.force;
    var info: Io.File.Stat = undefined;
    if (path != null and !opts.stdout) {
        info = try file.stat(io);
        if (info.kind != .file) {
            std.debug.print("{s}:  -- not a regular file: unchanged\n", .{src});
            return 1;
        }
        if (!overwrite) {
            if (cwd.statFile(io, dest, .{})) |_| {
                if (!try confirm(io, dest)) return 0;
                overwrite = true;
            } else |_| {}
        }
        atomic = try cwd.createFileAtomic(io, dest, .{ .replace = overwrite, .permissions = if (os == .windows) .default_file else .fromMode(0o600) });
        writer = atomic.?.file.writerStreaming(io, &outbuf);
        if (opts.verbose) std.debug.print("{s}: ", .{src});
    }
    const target = if (atomic != null) &writer.interface else out;
    var status: u8 = 0;
    if (opts.decode) {
        try decode(alloc, &reader.interface, target, decoding);
    } else status = try encode(alloc, &reader.interface, target, opts);
    try target.flush();
    if (atomic) |*a| {
        if (status == 2 and !opts.force) {
            if (opts.verbose) std.debug.print(" -- file unchanged", .{});
        } else {
            try a.file.setTimestamps(io, .{ .access_timestamp = .init(info.atime), .modify_timestamp = .{ .new = info.mtime } });
            a.file.setPermissions(io, if (os == .windows) info.permissions else .fromMode(info.permissions.toMode() & 0o777)) catch {};
            copyOwner(io, file, a.file);
            if (overwrite) try a.replace(io) else try a.link(io);
            status = 0;
        }
    }
    if (opts.verbose and (atomic != null or (path == null and !opts.decode))) std.debug.print("\n", .{});
    return status;
}

pub fn run(io: Io, alloc: std.mem.Allocator, cmd: Command, argv: Args, out: *Io.Writer) !u8 {
    var opts: Options = .{ .decode = cmd != .compress, .stdout = cmd == .zcat };
    var paths: std.ArrayList(Str) = .empty;
    defer paths.deinit(alloc);
    var args = argv;
    while (args.len != 0) {
        const arg = args[0];
        args = args[1..];
        if (!std.mem.startsWith(u8, arg, "-")) {
            try paths.append(alloc, arg);
            continue;
        }
        for (arg[1..], 2..) |flag, i| switch (flag) {
            'C' => opts.block = false,
            'c' => opts.stdout = true,
            'd' => opts.decode = true,
            'n' => opts.header = false,
            'f', 'F' => opts.force = true,
            'q' => opts.verbose = false,
            'v' => opts.verbose = true,
            'V' => std.debug.print("$Header: compress.c,v 4.0 85/07/30 12:50:00 joe Release $\nOptions: BITS = 16\n", .{}),
            'b' => {
                var value: Str = arg[i..];
                if (value.len == 0) {
                    if (args.len == 0) return error.Usage;
                    value = args[0];
                    args = args[1..];
                }
                opts.bits = @intCast(std.math.clamp(@import("filesystem.zig").number(value, 10), 9, 16));
                break;
            },
            else => {
                std.debug.print("Unknown flag: '{c}'; Usage: compress [-cdfvV] [-b maxbits] [file ...]\n", .{flag});
                return 1;
            },
        };
    }
    if (paths.items.len == 0) return process(io, alloc, opts, null, out);
    var status: u8 = 0;
    for (paths.items) |path| status = try process(io, alloc, opts, path, out);
    return status;
}

test "compress emits little-endian nine-bit codes and handles KwKwK" {
    var buf: [64]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    var input = Io.Reader.fixed("abc");
    try std.testing.expectEqual(2, try encode(std.testing.allocator, &input, &out, .{}));
    try std.testing.expectEqualStrings("\x1f\x9d\x90\x61\xc4\x8c\x01", out.buffered());
    input = Io.Reader.fixed("ABABABA");
    out = Io.Writer.fixed(&buf);
    _ = try encode(std.testing.allocator, &input, &out, .{});
    input = Io.Reader.fixed(out.buffered());
    var decoded: [16]u8 = undefined;
    out = Io.Writer.fixed(&decoded);
    try decode(std.testing.allocator, &input, &out, .{});
    try std.testing.expectEqualStrings("ABABABA", out.buffered());
}

test "compress header uses the low five bits of the width byte including EOF" {
    const t = std.testing;
    var opts: Options = .{};
    var in = Io.Reader.fixed("\x1f\x9d");
    try t.expectError(error.InvalidWidth, readHeader(&in, &opts));
    try t.expectEqual(31, opts.bits);
    in = Io.Reader.fixed("\x1f\x9d\x91");
    try t.expectError(error.InvalidWidth, readHeader(&in, &opts));
    try t.expectEqual(17, opts.bits);
    in = Io.Reader.fixed("\x1f\x9d\x00\x61\xc4\x8c\x01");
    var buf: [8]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    try decode(t.allocator, &in, &out, .{});
    try t.expectEqualStrings("abc", out.buffered());
}
