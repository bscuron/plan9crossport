// Zig stream and bounded-buffer interfaces for Plan 9 libflate.
const std = @import("std");
const flate = std.compress.flate;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Str = []const u8;

pub fn mkcrctab(poly: u32) [256]u32 {
    @setEvalBranchQuota(5000);
    var table: [256]u32 = undefined;
    for (&table, 0..) |*entry, i| {
        var c: u32 = @intCast(i);
        for (0..8) |_| c = (c >> 1) ^ if (c & 1 != 0) poly else 0;
        entry.* = c;
    }
    return table;
}

pub fn blockcrc(table: *const [256]u32, previous: u32, bytes: Str) u32 {
    var c = ~previous;
    for (bytes) |b| c = (c >> 8) ^ table[(c ^ b) & 255];
    return ~c;
}

pub const adler32 = std.hash.Adler32.permute;

pub const FlateOk: i32 = 0;
pub const FlateNoMem: i32 = -1;
pub const FlateInputFail: i32 = -2;
pub const FlateOutputFail: i32 = -3;
pub const FlateCorrupted: i32 = -4;
pub const FlateInternal: i32 = -5;

pub fn flateerr(code: i32) Str {
    return switch (code) {
        FlateOk => "no error",
        FlateNoMem => "out of memory",
        FlateInputFail => "input error",
        FlateOutputFail => "output error",
        FlateCorrupted => "corrupted data",
        FlateInternal => "internal error",
        else => "unknown error",
    };
}

pub const Stats = struct { size: u64, crc: u32 };

pub fn deflate(alloc: Allocator, in: *Io.Reader, out: *Io.Writer, level: usize) !Stats {
    if (level < 1 or level > 9) return error.InvalidLevel;
    const encoder = try alloc.create(@import("deflate.zig"));
    defer alloc.destroy(encoder);
    return encoder.run(in, out, level);
}

fn decode(alloc: Allocator, in: *Io.Reader, out: ?*Io.Writer, format: flate.Container) !Stats {
    const window = try alloc.alloc(u8, flate.max_window_len);
    defer alloc.free(window);
    if (format == .zlib) {
        const header = try in.takeInt(u16, .big);
        if (header % 31 != 0 or header & 0x0f00 != 0x0800 or header > 0x7fff) return error.BadZlibHeader;
    }
    var decoder = flate.Decompress.init(in, .raw, window);
    var crc: std.hash.Crc32 = .init();
    var size: u64 = 0;
    var adler: u32 = 1;
    var buf: [8192]u8 = undefined;
    while (true) {
        const n = decoder.reader.readSliceShort(&buf) catch return decoder.err orelse error.ReadFailed;
        crc.update(buf[0..n]);
        if (format == .zlib) adler = adler32(adler, buf[0..n]);
        size += n;
        if (out) |w| try w.writeAll(buf[0..n]);
        if (n < buf.len) break;
    }
    if (format == .zlib and try in.takeInt(u32, .big) != adler) return error.BadChecksum;
    return .{ .size = size, .crc = crc.final() };
}

/// Trace the encoded blocks to stderr. At level three include literals and
/// distance/length pairs. The encoder and output stream remain unchanged.
pub fn deflateDebug(alloc: Allocator, in: *Io.Reader, out: *Io.Writer, level: usize, debug: usize) !Stats {
    if (debug == 0) return deflate(alloc, in, out, level);
    const trace = try alloc.create(@import("flatetrace.zig"));
    defer alloc.destroy(trace);
    trace.* = .{ .detail = debug >= 3, .encoded = debug >= 2 };
    var buf: [8192]u8 = undefined;
    var observed = out.hashed(trace, &buf);
    const stats = try deflate(alloc, in, &observed.writer, level);
    try observed.writer.flush();
    trace.finish();
    return stats;
}

pub fn inflate(alloc: Allocator, in: *Io.Reader, out: ?*Io.Writer) !Stats {
    return decode(alloc, in, out, .raw);
}
pub fn deflatezlib(alloc: Allocator, in: *Io.Reader, out: *Io.Writer, level: usize) !Stats {
    return deflatezlibDebug(alloc, in, out, level, 0);
}
pub fn deflatezlibDebug(alloc: Allocator, in: *Io.Reader, out: *Io.Writer, level: usize, debug: usize) !Stats {
    // The two high FLG bits encode Plan 9's compression level bands.
    // Each header includes the check bits making it divisible by 31.
    const header: u16 = switch (level) {
        1, 2 => 0x7801,
        3...5 => 0x785e,
        6...8 => 0x789c,
        9 => 0x78da,
        else => return error.InvalidLevel,
    };
    try out.writeInt(u16, header, .big);
    var adler: std.hash.Adler32 = .{};
    var buf: [8192]u8 = undefined;
    var observed = in.hashed(&adler, &buf);
    const stats = try deflateDebug(alloc, &observed.reader, out, level, debug);
    try out.writeInt(u32, adler.adler, .big);
    return stats;
}
pub fn inflatezlib(alloc: Allocator, in: *Io.Reader, out: ?*Io.Writer) !Stats {
    return decode(alloc, in, out, .zlib);
}

fn block(alloc: Allocator, dst: []u8, src: Str, level: ?usize, debug: usize, format: flate.Container) !usize {
    var in = Io.Reader.fixed(src);
    var out = Io.Writer.fixed(dst);
    if (level) |n| {
        const encode = if (format == .zlib) &deflatezlibDebug else &deflateDebug;
        // Stage small block outputs before copying into the caller’s buffer.
        var buf: [8192]u8 = undefined;
        if (dst.len < buf.len) {
            var scratch = Io.Writer.fixed(&buf);
            _ = try encode(alloc, &in, &scratch, n, debug);
            try out.writeAll(scratch.buffered());
        } else _ = try encode(alloc, &in, &out, n, debug);
    } else _ = try decode(alloc, &in, &out, format);
    return out.end;
}

pub fn deflateblock(alloc: Allocator, dst: []u8, src: Str, level: usize) !usize {
    return deflateblockDebug(alloc, dst, src, level, 0);
}
pub fn deflateblockDebug(alloc: Allocator, dst: []u8, src: Str, level: usize, debug: usize) !usize {
    return block(alloc, dst, src, level, debug, .raw);
}
pub fn inflateblock(alloc: Allocator, dst: []u8, src: Str) !usize {
    return block(alloc, dst, src, null, 0, .raw);
}
pub fn deflatezlibblock(alloc: Allocator, dst: []u8, src: Str, level: usize) !usize {
    return deflatezlibblockDebug(alloc, dst, src, level, 0);
}
pub fn deflatezlibblockDebug(alloc: Allocator, dst: []u8, src: Str, level: usize, debug: usize) !usize {
    return block(alloc, dst, src, level, debug, .zlib);
}
pub fn inflatezlibblock(alloc: Allocator, dst: []u8, src: Str) !usize {
    if (src.len < 6) return error.EndOfStream;
    return block(alloc, dst, src, null, 0, .zlib);
}

test "libflate CRC updates and bounded raw and zlib compression" {
    const t = std.testing;
    const table = comptime mkcrctab(0xedb88320);
    const src = "123456789";
    try t.expectEqual(0xcbf43926, blockcrc(&table, blockcrc(&table, 0, src[0..4]), src[4..]));
    try t.expectEqual(0x091e01de, adler32(1, src));
    var buf: [128]u8 = undefined;
    var dst: [9]u8 = undefined;
    const n = try deflateblock(t.allocator, &buf, src, 6);
    try t.expectEqual(src.len, try inflateblock(t.allocator, &dst, buf[0..n]));
    try t.expectEqualStrings(src, &dst);
    try t.expectError(error.WriteFailed, inflateblock(t.allocator, dst[0..8], buf[0..n]));
    const z = try deflatezlibblock(t.allocator, &buf, src, 1);
    try t.expectEqual(src.len, try inflatezlibblock(t.allocator, &dst, buf[0..z]));
    try t.expectEqualStrings(src, &dst);
    buf[z - 1] ^= 1;
    try t.expectError(error.BadChecksum, inflatezlibblock(t.allocator, &dst, buf[0..z]));
}

test "plan9port zlib level bands and header checks" {
    const t = std.testing;
    const flags = [_]u8{ 1, 1, 0x5e, 0x5e, 0x5e, 0x9c, 0x9c, 0x9c, 0xda };
    var buf: [128]u8 = undefined;
    var dst: [9]u8 = undefined;
    for (flags, 1..) |flag, level| {
        const n = try deflatezlibblock(t.allocator, &buf, "123456789", level);
        try t.expectEqualSlices(u8, &.{ 0x78, flag }, buf[0..2]);
        try t.expectEqualSlices(u8, &.{ 9, 0x1e, 1, 0xde }, buf[n - 4 .. n]);
        try t.expectEqual(9, try inflatezlibblock(t.allocator, &dst, buf[0..n]));
        buf[1] ^= 1;
        try t.expectError(error.BadZlibHeader, inflatezlibblock(t.allocator, &dst, buf[0..n]));
    }
}

test "inflatezlib consumes one member including its trailer" {
    const t = std.testing;
    // libflate deflatezlibblock at levels 1 and 9.
    const body = "\x33\x34\x32\x36\x31\x35\x33\xb7\xb0\x04\x00\x09\x1e\x01\xde";
    var in = Io.Reader.fixed("\x78\x01" ++ body ++ "\x78\xda" ++ body ++ "tail");
    var dst: [9]u8 = undefined;
    var out = Io.Writer.fixed(&dst);
    const stats = try inflatezlib(t.allocator, &in, &out);
    try t.expectEqualStrings("123456789", out.buffered());
    try t.expectEqual(stats, try inflatezlib(t.allocator, &in, null));
    try t.expectEqualStrings("tail", in.buffered());
    try t.expectError(error.EndOfStream, inflatezlibblock(t.allocator, &dst, "short"));
    var truncated = Io.Reader.fixed("\x78\x01" ++ body[0 .. body.len - 1]);
    try t.expectError(error.EndOfStream, inflatezlib(t.allocator, &truncated, null));
}

test "plan9port deflate block boundaries across stored and dynamic blocks" {
    const t = std.testing;
    const src = try t.allocator.alloc(u8, 200000);
    defer t.allocator.free(src);
    const dst = try t.allocator.alloc(u8, src.len + 20);
    defer t.allocator.free(dst);
    const restored = try t.allocator.alloc(u8, src.len);
    defer t.allocator.free(restored);
    // Size and CRC of the complete raw streams from libflate deflateblock.
    for ([_]struct { u32, usize, u32 }{
        .{ 256, 200020, 0x66dcb134 },
        .{ 4, 56230, 0x6ce33633 },
        .{ 35, 129680, 0x89e437da },
    }) |case| {
        var state: u32 = 17;
        for (src) |*b| {
            state = 1664525 *% state +% 1013904223;
            b.* = @intCast((state >> 24) % case[0]);
        }
        const n = try deflateblock(t.allocator, dst, src, 6);
        try t.expectEqual(case[1], n);
        try t.expectEqual(case[2], std.hash.Crc32.hash(dst[0..n]));
        try t.expectEqual(src.len, try inflateblock(t.allocator, restored, dst[0..n]));
        try t.expectEqualSlices(u8, src, restored);
    }
    // Exactly seven 8 KiB reads. The first block ends after 57,277
    // bytes and the remaining 67 bytes form a final fixed block.
    @memset(src, 'X');
    const n = try deflateblock(t.allocator, dst, src[0..57344], 6);
    try t.expectEqual(74, n);
    try t.expectEqual(0xad4fb1e9, std.hash.Crc32.hash(dst[0..n]));
}
