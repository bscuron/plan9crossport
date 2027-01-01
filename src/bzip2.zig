const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Str = []const u8;
const Args = []const [:0]const u8;
const Crc = std.hash.crc.@"CRC-32/BZIP2";
const block_magic = 0x314159265359;
const end_magic = 0x177245385090;

const Bits = struct {
    reader: *Io.Reader,
    bits: u64 = 0,
    len: u6 = 0,
    fn read(b: *Bits, n: u6) !u64 {
        while (b.len < n) {
            b.bits = (b.bits << 8) | try b.reader.takeByte();
            b.len += 8;
        }
        b.len -= n;
        return (b.bits >> b.len) & ((@as(u64, 1) << n) - 1);
    }
    fn bit(b: *Bits) !bool {
        return try b.read(1) != 0;
    }
};

fn move(list: []u8, i: usize) u8 {
    const c = list[i];
    @memmove(list[1 .. i + 1], list[0..i]);
    list[0] = c;
    return c;
}

const Table = struct {
    first: [21]u32 = @splat(0),
    counts: [21]u32 = @splat(0),
    symbols: [258]u16 = undefined,

    fn init(lengths: []const u8) !Table {
        var table: Table = .{};
        var next: u32 = 0;
        var cursor: usize = 0;
        for (1..21) |width| {
            next <<= 1;
            table.first[width] = next;
            for (lengths, 0..) |n, symbol| {
                if (n != width) continue;
                table.symbols[cursor] = @intCast(symbol);
                cursor += 1;
                table.counts[width] += 1;
                next += 1;
            }
            if (next > @as(u32, 1) << @intCast(width)) return error.BadCode;
        }
        if (cursor != lengths.len) return error.BadCode;
        return table;
    }

    fn decode(table: *const Table, b: *Bits) !u16 {
        var code: u32 = 0;
        var start: usize = 0;
        for (1..21) |width| {
            code = (code << 1) | @as(u32, @intFromBool(try b.bit()));
            const index = code -% table.first[width];
            if (index < table.counts[width]) return table.symbols[start + index];
            start += table.counts[width];
        }
        return error.BadCode;
    }
};

fn decodeBlock(alloc: Allocator, b: *Bits, out: *Io.Writer, limit: usize) !u32 {
    const crc = try b.read(32);
    const randomized = try b.bit();
    var mask: @import("bziprand.zig") = .{};
    const origin = try b.read(24);
    var alphabet: [256]u8 = undefined;
    var n: usize = 0;
    const used = try b.read(16);
    for (0..16) |i| {
        if (used & (@as(u64, 0x8000) >> @intCast(i)) == 0) continue;
        for (0..16) |j| if (try b.bit()) {
            alphabet[n] = @intCast(16 * i + j);
            n += 1;
        };
    }
    if (n == 0) return error.EmptyAlphabet;
    const groups = try b.read(3);
    const ns: usize = @intCast(try b.read(15));
    if (groups < 2 or groups > 6 or ns == 0 or ns > 18002) return error.BadGroups;
    const selectors = try alloc.alloc(u8, ns);
    defer alloc.free(selectors);
    var order = [_]u8{ 0, 1, 2, 3, 4, 5 };
    for (selectors) |*s| {
        var idx: usize = 0;
        while (try b.bit()) {
            idx += 1;
            if (idx >= groups) return error.BadSelector;
        }
        s.* = move(&order, idx);
    }
    var tables: [6]Table = undefined;
    for (tables[0..@intCast(groups)]) |*table| {
        var lengths: [258]u8 = undefined;
        var width: i8 = @intCast(try b.read(5));
        for (lengths[0 .. n + 2]) |*len| {
            while (true) {
                if (width < 1 or width > 20) return error.BadCode;
                if (!try b.bit()) break;
                if (try b.bit()) width -= 1 else width += 1;
            }
            len.* = @intCast(width);
        }
        table.* = try Table.init(lengths[0 .. n + 2]);
    }
    const block = try alloc.alloc(u8, limit);
    defer alloc.free(block);
    var size: usize = 0;
    var weight: usize = 1;
    var index: usize = 0;
    while (true) : (index += 1) {
        if (index / 50 >= ns) return error.MissingSelector;
        const symbol = try tables[selectors[index / 50]].decode(b);
        if (symbol == n + 1) break;
        if (symbol < 2) {
            const len = weight * (1 + symbol);
            if (len > limit - size) return error.BlockTooLong;
            @memset(block[size .. size + len], alphabet[0]);
            size += len;
            weight *= 2;
        } else {
            if (size == limit) return error.BlockTooLong;
            block[size] = move(alphabet[0..n], symbol - 1);
            size += 1;
            weight = 1;
        }
    }
    if (origin >= size) return error.BadOrigin;
    // Stable counting sort reconstructs the permutation between BWT columns.
    var starts: [257]usize = @splat(0);
    for (block[0..size]) |c| starts[@as(usize, c) + 1] += 1;
    for (1..257) |i| starts[i] += starts[i - 1];
    const next = try alloc.alloc(u32, size);
    defer alloc.free(next);
    for (block[0..size], 0..) |c, i| {
        next[starts[c]] = @intCast(i);
        starts[c] += 1;
    }
    var row: usize = @intCast(origin);
    var last: u8 = 0;
    var repeats: usize = 0;
    var check: Crc = .init();
    for (0..size) |_| {
        row = next[row];
        const c = if (randomized) mask.undo(block[row]) else block[row];
        if (repeats == 4) {
            var repeat: [255]u8 = undefined;
            @memset(repeat[0..c], last);
            check.update(repeat[0..c]);
            try out.writeAll(repeat[0..c]);
            repeats = 0;
        } else {
            try out.writeByte(c);
            check.update(&.{c});
            repeats = if (c == last) repeats + 1 else 1;
            last = c;
        }
    }
    if (repeats == 4 or check.final() != crc) return error.BadBlockCrc;
    return @intCast(crc);
}

pub fn decode(alloc: Allocator, in: *Io.Reader, out: *Io.Writer) !void {
    const magic = try in.take(4);
    if (!std.mem.eql(u8, magic[0..3], "BZh") or magic[3] < '1' or magic[3] > '9') return error.InvalidHeader;
    const limit = @as(usize, magic[3] - '0') * 100000;
    var b: Bits = .{ .reader = in };
    var crc: u32 = 0;
    while (true) {
        const marker = try b.read(48);
        if (marker == end_magic) break;
        if (marker != block_magic) return error.InvalidHeader;
        crc = std.math.rotl(u32, crc, 1) ^ try decodeBlock(alloc, &b, out, limit);
    }
    if (try b.read(32) != crc) return error.BadCrc;
}

// bunzip2 uses an 8192-byte Biobuf for each named file. On failure it
// skips Bterm, so the last buffer survives until exit unless another
// input passes the BZh check and reinitializes it.
const MemberOutput = struct {
    out: *Io.Writer,
    writer: Io.Writer,

    fn drain(w: *Io.Writer, data: []const Str, splat: usize) Io.Writer.Error!usize {
        const self: *MemberOutput = @fieldParentPtr("writer", w);
        // A full buffer remains pending until another byte arrives.
        if (w.end < w.buffer.len) {
            for (data, 0..) |bytes, i| {
                if (bytes.len == 0 or (i == data.len - 1 and splat == 0)) continue;
                return w.write(bytes[0..@min(bytes.len, w.buffer.len - w.end)]);
            }
        }
        try self.out.writeAll(w.buffered());
        try self.out.flush();
        w.end = 0;
        return 0;
    }
};

const CommandState = struct {
    pending: MemberOutput,
    stdout_closed: bool = false,
    // bunzipf reports %r after decode errors, even if the last system
    // error came from a previous named file.
    last_error: Str = switch (@import("builtin").os.tag) {
        .openbsd, .netbsd, .freebsd, .macos => "Undefined error: 0",
        else => "Success",
    },

    fn createError(state: *CommandState, unpack: bool, name: Str, err: anyerror) bool {
        state.last_error = @import("metadata.zig").errorText(err);
        const prefix = if (unpack) "bunzip2: can't create" else "bzip2: can't open";
        std.debug.print("{s} {s}: {s}\n", .{ prefix, name, state.last_error });
        return false;
    }
};

fn process(state: *CommandState, io: Io, alloc: Allocator, path: ?Str, stdout: bool, level: u8, verbose: bool, out: *Io.Writer) !bool {
    const cwd = Io.Dir.cwd();
    const unpack = level == 0;
    const src = path orelse "<stdin>";
    const file = if (path != null) cwd.openFile(io, src, .{}) catch |err| {
        state.last_error = @import("metadata.zig").errorText(err);
        std.debug.print("{s}: can't open {s}: {s}\n", .{ if (unpack) "gunzip" else "bzip2", src, state.last_error });
        return false;
    } else Io.File.stdin();
    defer if (path != null) file.close(io);
    var inbuf: [8192]u8 = undefined;
    var reader = file.readerStreaming(io, &inbuf);
    if (unpack and path != null and !std.mem.eql(u8, reader.interface.peek(3) catch "", "BZh")) {
        std.debug.print("bunzip2: {s} is not a bzip2 file\n", .{src});
        return false;
    }
    var buf: [Io.Dir.max_path_bytes + 8]u8 = undefined;
    var dest: ?Io.File.Atomic = null;
    defer if (dest) |*d| d.deinit(io);
    var outbuf: [8192]u8 = undefined;
    var writer: Io.File.Writer = undefined;
    if (!unpack and path != null and (try file.stat(io)).kind == .directory) {
        std.debug.print("bzip2: can't compress a directory\n", .{});
        return false;
    }
    var display: Str = src;
    if (!stdout and path != null) {
        const base = std.fs.path.basename(src);
        var target = base;
        if (!unpack) {
            if (std.mem.endsWith(u8, base, ".tar")) {
                target = try std.fmt.bufPrint(&buf, "{s}.tbz", .{base[0 .. base.len - 4]});
                display = src[0 .. src.len - 4];
            } else target = try std.fmt.bufPrint(&buf, "{s}.bz2", .{base});
        } else if (base.len > 4 and std.mem.endsWith(u8, base, ".bz2")) target = base[0 .. base.len - 4] else if (std.mem.endsWith(u8, base, ".tbz") or std.mem.endsWith(u8, base, ".tbz2")) {
            target = try std.fmt.bufPrint(&buf, "{s}.tar", .{std.fs.path.stem(base)});
        } else if (std.mem.eql(u8, src, base)) {
            std.debug.print("bunzip2: can't overwrite {s}\n", .{src});
            return false;
        }
        if (cwd.statFile(io, target, .{})) |existing| {
            if (existing.kind == .directory) return state.createError(unpack, target, error.IsDir);
        } else |_| {}
        dest = cwd.createFileAtomic(io, target, .{ .replace = true }) catch |err| return state.createError(unpack, target, err);
        writer = dest.?.file.writerStreaming(io, &outbuf);
    }
    var output = if (dest != null) &writer.interface else out;
    if (unpack and stdout and path != null) {
        state.pending.writer.end = 0;
        output = &state.pending.writer;
    }
    if (!unpack) {
        if (verbose and path != null) std.debug.print("compressing {s} to {s}\n", .{ display, if (dest) |d| d.dest_sub_path else "<stdout>" });
        if (path != null and stdout) {
            // bzipf closes fd 1 after each input. A later Bflush fails
            // without changing the compressor's success status.
            if (state.stdout_closed) {
                var discard = Io.Writer.Discarding.init(&outbuf);
                try @import("bzip_encode.zig").encode(alloc, &reader.interface, &discard.writer, level);
                std.debug.print("bzip2: error writing <stdout>: Bad file descriptor\n", .{});
                return true;
            }
            state.stdout_closed = true;
        }
        try @import("bzip_encode.zig").encode(alloc, &reader.interface, output, level);
    } else decode(alloc, &reader.interface, output) catch {
        std.debug.print("bunzip2: decompress failed\n", .{});
        if (path != null) std.debug.print("bunzip2: can't write {s}: {s}\n", .{ if (dest) |d| d.dest_sub_path else "<stdout>", state.last_error });
        return false;
    };
    try output.flush();
    if (dest) |*d| d.replace(io) catch |err| return state.createError(unpack, d.dest_sub_path, err);
    return true;
}

pub fn run(io: Io, alloc: Allocator, unpack: bool, argv: Args, out: *Io.Writer) !u8 {
    var args = argv;
    var stdout = false;
    var verbose = false;
    var level: u8 = if (unpack) 0 else 6;
    while (args.len != 0 and args[0].len > 1 and args[0][0] == '-') {
        const flag = args[0];
        args = args[1..];
        if (std.mem.eql(u8, flag, "--")) break;
        for (flag[1..]) |c| switch (c) {
            'c' => stdout = true,
            'v' => verbose = true,
            'D' => {},
            'd' => level = 0,
            'f' => {},
            '1'...'9' => if (level != 0) {
                level = c - '0';
            },
            else => {
                // bunzip2's ARGBEGIN has no default case.
                if (level == 0) continue;
                std.debug.print("usage: bzip2 [-vcD] [-1-9] [file ...]\n", .{});
                return 1;
            },
        };
    }
    var buf: [8192]u8 = undefined;
    var state: CommandState = .{ .pending = .{
        .out = out,
        .writer = .{ .buffer = &buf, .vtable = &.{ .drain = MemberOutput.drain } },
    } };
    var status: u8 = 0;
    for (0..@max(1, args.len)) |i| {
        if (!try process(&state, io, alloc, if (args.len == 0) null else args[i], stdout, level, verbose, out)) status = 1;
    }
    try state.pending.writer.flush();
    return status;
}

test "bunzip2 checks combined CRC" {
    var in = Io.Reader.fixed("BZh1\x17\x72\x45\x38\x50\x90\x00\x00\x00\x01");
    var out = Io.Writer.fixed(&.{});
    try std.testing.expectError(error.BadCrc, decode(std.testing.allocator, &in, &out));
}

test "bzip2 cyclic rows, long repeats and binary bytes" {
    var data: [313]u8 = @splat(0);
    @memcpy(data[0..8], "babababa");
    @memcpy(data[308..], "\xffabc\xfe");
    var raw = Io.Reader.fixed(&data);
    var compressed: [1024]u8 = undefined;
    var dest = Io.Writer.fixed(&compressed);
    try @import("bzip_encode.zig").encode(std.testing.allocator, &raw, &dest, 1);
    var source = Io.Reader.fixed(dest.buffered());
    var decoded: [data.len]u8 = undefined;
    var out = Io.Writer.fixed(&decoded);
    try decode(std.testing.allocator, &source, &out);
    try std.testing.expectEqualStrings(&data, out.buffered());
}

test "bunzip2 reverses legacy block randomisation before expanding runs" {
    // Alternating AB with the legacy mask applied, compressed independently
    // and verified against libbzip2 with the randomisation flag enabled.
    var encoded: [57]u8 = undefined;
    _ = try std.fmt.hexToBytes(&encoded, "425a6839314159265359067cd33c80025384007800200050669a09a94d3c05d9485b44ad808e844eca364aa6ca917c5dc914e1424019f34cf0");
    var input = Io.Reader.fixed(&encoded);
    var bytes: [4096]u8 = undefined;
    var out = Io.Writer.fixed(&bytes);
    try decode(std.testing.allocator, &input, &out);
    try std.testing.expectEqual(bytes.len, out.buffered().len);
    for (0..bytes.len / 2) |i| try std.testing.expectEqualStrings("AB", bytes[2 * i ..][0..2]);
}
