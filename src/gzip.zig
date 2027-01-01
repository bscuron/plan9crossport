const std = @import("std");
const Io = std.Io;
const flate = @import("flate.zig");
const meta = @import("metadata.zig");
const Str = []const u8;
const Args = []const [:0]const u8;
const Options = struct {
    decode: bool,
    stdout: bool = false,
    table: bool = false,
    verbose: bool = false,
    debug: usize = 0,
    times: bool = false,
    level: usize = 6,
    zone: ?Str = null,
};

pub fn compress(alloc: std.mem.Allocator, in: *Io.Reader, out: *Io.Writer, name: ?Str, time: u32, level: usize) !void {
    return compressDebug(alloc, in, out, name, time, level, 0);
}

fn compressDebug(alloc: std.mem.Allocator, in: *Io.Reader, out: *Io.Writer, name: ?Str, time: u32, level: usize, debug: usize) !void {
    try out.writeAll("\x1f\x8b\x08");
    try out.writeByte(if (name != null) 8 else 0);
    try out.writeInt(u32, time, .little);
    try out.writeAll("\x00\x03");
    if (name) |n| {
        try out.writeAll(n);
        try out.writeByte(0);
    }
    const stats = try flate.deflateDebug(alloc, in, out, level, debug);
    try out.writeInt(u32, stats.crc, .little);
    try out.writeInt(u32, @truncate(stats.size), .little);
}

fn decompress(io: Io, alloc: std.mem.Allocator, in: *Io.Reader, out: *Io.Writer, opts: Options, dest: Str, file: ?Io.File) !void {
    while (true) {
        const first = in.takeByte() catch |err| if (err == error.EndOfStream) return else return err;
        if (first != 0x1f or try in.takeByte() != 0x8b) return error.BadMagic;
        if (try in.takeByte() != 8) return error.BadMethod;
        const flags = try in.takeByte();
        if (flags & 0xe0 != 0) std.debug.print("gunzip: reserved flags set, data may not be decompressed correctly\n", .{});
        const mtime = try in.takeInt(u32, .little);
        try in.discardAll(2);
        if (flags & 4 != 0) try in.discardAll(try in.takeInt(u16, .little));
        var namebuf: std.ArrayList(u8) = .empty;
        defer namebuf.deinit(alloc);
        if (flags & 8 != 0) while (true) {
            const c = try in.takeByte();
            if (c == 0) break;
            try namebuf.append(alloc, c);
        };
        const name = if (flags & 8 != 0) namebuf.items else "<unnamed file>";
        if (flags & 16 != 0) _ = try in.discardDelimiterInclusive(0);
        if (flags & 2 != 0) try in.discardAll(2);
        if (opts.verbose and !opts.table) std.debug.print("extracting {s} to {s}\n", .{ name, dest });
        const stats = flate.inflate(alloc, in, if (opts.table) null else out) catch |err| return switch (err) {
            error.EndOfStream, error.ReadFailed => error.InflateInput,
            error.WriteFailed => error.InflateOutput,
            error.OutOfMemory => error.InflateMemory,
            error.FlateInternal => error.FlateInternal,
            else => error.InflateCorrupted,
        };
        const count: u32 = @truncate(stats.size);
        if (try in.takeInt(u32, .little) != stats.crc) return error.BadCrc;
        if (try in.takeInt(u32, .little) != count) return error.BadLength;
        if (opts.table) {
            if (opts.verbose) {
                try out.print("{s:<32} {d:>10} ", .{ name, count });
                var seconds: [16]u8 = undefined;
                const stamp = try std.fmt.bufPrintSentinel(&seconds, "{d}", .{mtime}, 0);
                _ = try @import("calendar.zig").date(io, opts.zone, &.{stamp}, out);
            } else try out.print("{s}\n", .{name});
        } else if (opts.times and mtime != 0) {
            if (file) |f| {
                try out.flush();
                f.setTimestamps(io, .{ .modify_timestamp = .{ .new = .{ .nanoseconds = @as(i96, mtime) * std.time.ns_per_s } } }) catch {};
            }
        }
    }
}

fn process(io: Io, alloc: std.mem.Allocator, opts: Options, path: ?Str, out: *Io.Writer) !bool {
    const cwd = Io.Dir.cwd();
    const cmd = if (opts.decode) "gunzip" else "gzip";
    const src = path orelse "<stdin>";
    const input = if (path != null) cwd.openFile(io, src, .{}) catch |err| {
        std.debug.print("{s}: can't open {s}: {s}\n", .{ cmd, src, meta.errorText(err) });
        return false;
    } else Io.File.stdin();
    defer if (path != null) input.close(io);
    var inbuf: [8192]u8 = undefined;
    var reader = input.readerStreaming(io, &inbuf);
    const in = &reader.interface;
    if (opts.decode and path != null and !std.mem.eql(u8, in.peek(3) catch "", "\x1f\x8b\x08")) {
        std.debug.print("gunzip: {s} is not a gzip deflate file\n", .{src});
        return false;
    }
    var mtime: u32 = @truncate(@as(u64, @bitCast(Io.Timestamp.now(io, .real).toSeconds())));
    if (path != null and !opts.decode) {
        const info = try input.stat(io);
        if (info.kind == .directory) {
            std.debug.print("gzip: can't compress a directory\n", .{});
            return false;
        }
        mtime = meta.seconds(info, false);
    }
    var dest: Str = "<stdout>";
    var header_name = path;
    var file: ?Io.File = null;
    var destbuf: [Io.Dir.max_path_bytes + 8]u8 = undefined;
    if (path != null and !opts.stdout and !opts.table) {
        const base = std.fs.path.basename(src);
        if (opts.decode) {
            if (base.len > 3 and std.mem.endsWith(u8, base, ".gz")) dest = base[0 .. base.len - 3] else if (std.mem.endsWith(u8, base, ".tgz")) dest = try std.fmt.bufPrint(&destbuf, "{s}.tar", .{base[0 .. base.len - 4]}) else dest = base;
        } else if (std.mem.endsWith(u8, base, ".tar")) {
            dest = try std.fmt.bufPrint(&destbuf, "{s}.tgz", .{base[0 .. base.len - 4]});
            header_name = src[0 .. src.len - 4];
        } else dest = try std.fmt.bufPrint(&destbuf, "{s}.gz", .{base});
        if (cwd.statFile(io, dest, .{})) |existing| {
            if (existing.inode == (try input.stat(io)).inode) {
                std.debug.print("{s}: can't overwrite {s}\n", .{ cmd, src });
                return false;
            }
        } else |_| {}
        file = cwd.createFile(io, dest, .{}) catch |err| {
            std.debug.print("{s}: can't {s} {s}: {s}\n", .{ cmd, if (opts.decode) "create" else "open", dest, meta.errorText(err) });
            return false;
        };
    }
    defer if (file) |f| f.close(io);
    var outbuf: [8192]u8 = undefined;
    var writer: Io.File.Writer = undefined;
    if (file) |f| writer = f.writerStreaming(io, &outbuf);
    const target = if (file != null) &writer.interface else out;
    if (!opts.decode and opts.verbose and path != null) std.debug.print("compressing {s} to {s}\n", .{ header_name.?, dest });
    const result = if (opts.decode) decompress(io, alloc, in, target, opts, dest, file) else compressDebug(alloc, in, target, header_name, mtime, opts.level, opts.debug);
    result catch |err| {
        const text = switch (err) {
            error.InflateInput => "inflate failed: input error",
            error.InflateOutput => "inflate failed: output error",
            error.InflateMemory => "inflate failed: out of memory",
            error.FlateInternal => "inflate failed: internal error",
            error.InflateCorrupted => "inflate failed: corrupted data",
            error.BadMagic => "bad gzip file magic",
            error.BadMethod => "unknown compression type",
            error.BadCrc => "crc mismatch",
            error.BadLength => "bad output length",
            error.EndOfStream => "unexpected eof reading file information",
            else => @errorName(err),
        };
        std.debug.print("{s}: {s}: {s}\n", .{ cmd, src, text });
        if (file) |f| {
            f.close(io);
            file = null;
            std.debug.print("{s}: removing output file {s}\n", .{ cmd, dest });
            cwd.deleteFile(io, dest) catch {};
        }
        return false;
    };
    try target.flush();
    return true;
}

pub fn run(io: Io, alloc: std.mem.Allocator, zone: ?Str, decode: bool, argv: Args, out: *Io.Writer) !u8 {
    var args = argv;
    var opts: Options = .{ .decode = decode, .zone = zone };
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        const arg = args[0];
        args = args[1..];
        if (std.mem.eql(u8, arg, "--")) break;
        for (arg[1..]) |c| {
            if (std.mem.findScalar(u8, if (opts.decode) "ctvTD" else "vcDdftT123456789", c) == null) {
                std.debug.print("{s}\n", .{if (opts.decode) "usage: gunzip [-ctvTD] [file ....]" else "usage: gzip [-vcD] [-1-9] [file ...]"});
                return 1;
            }
            switch (c) {
                'd' => opts.decode = true,
                'c' => opts.stdout = true,
                'v' => opts.verbose = true,
                'D' => opts.debug += 1,
                't' => opts.table = true,
                'T' => opts.times = true,
                '1'...'9' => opts.level = c - '0',
                else => {},
            }
        }
    }
    if (!opts.decode and (opts.table or opts.times)) {
        std.debug.print("usage: gzip [-vcD] [-1-9] [file ...]\n", .{});
        return 1;
    }
    var status: u8 = 0;
    for (0..@max(args.len, 1)) |i| {
        if (!try process(io, alloc, opts, if (args.len == 0) null else args[i], out)) status = 1;
    }
    return status;
}

test "gzip members concatenate and validate their CRC" {
    var buffer: [1024]u8 = undefined;
    var encoded = Io.Writer.fixed(&buffer);
    for ([_]Str{ "abc", "def" }) |text| {
        var input = Io.Reader.fixed(text);
        try compress(std.testing.allocator, &input, &encoded, null, 0, 6);
    }
    var input = Io.Reader.fixed(encoded.buffered());
    var buf: [32]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    try decompress(std.testing.io, std.testing.allocator, &input, &out, .{ .decode = true }, "", null);
    try std.testing.expectEqualStrings("abcdef", out.buffered());
    buffer[encoded.end - 8] ^= 1;
    input = Io.Reader.fixed(encoded.buffered());
    try std.testing.expectError(error.BadCrc, decompress(std.testing.io, std.testing.allocator, &input, &out, .{ .decode = true }, "", null));
}
