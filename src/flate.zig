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

pub fn flateerr(code: i32) Str {
    return switch (code) {
        0 => "no error",
        -1 => "out of memory",
        -2 => "input error",
        -3 => "output error",
        -4 => "corrupted data",
        -5 => "internal error",
        else => "unknown error",
    };
}

pub const Stats = struct { size: u64, crc: u32 };

fn encode(alloc: Allocator, in: *Io.Reader, out: *Io.Writer, level: usize, format: flate.Container) !Stats {
    const levels = [_]flate.Compress.Options{ .level_1, .level_2, .level_3, .level_4, .level_5, .level_6, .level_7, .level_8, .level_9 };
    if (level < 1 or level > 9) return error.InvalidLevel;
    if (out.buffer.len <= 8) return error.WriteFailed;
    const window = try alloc.alloc(u8, flate.max_window_len);
    defer alloc.free(window);
    const encoder = try alloc.create(flate.Compress);
    defer alloc.destroy(encoder);
    encoder.* = try .init(out, window, format, levels[level - 1]);
    var crc: std.hash.Crc32 = .init();
    var size: u64 = 0;
    var buf: [8192]u8 = undefined;
    while (true) {
        const n = try in.readSliceShort(&buf);
        crc.update(buf[0..n]);
        size += n;
        try encoder.writer.writeAll(buf[0..n]);
        if (n < buf.len) break;
    }
    try encoder.finish();
    return .{ .size = size, .crc = crc.final() };
}

fn decode(alloc: Allocator, in: *Io.Reader, out: ?*Io.Writer, format: flate.Container) !Stats {
    const window = try alloc.alloc(u8, flate.max_window_len);
    defer alloc.free(window);
    var decoder = flate.Decompress.init(in, format, window);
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
    if (format == .zlib and decoder.container_metadata.zlib.adler != adler) return error.BadChecksum;
    return .{ .size = size, .crc = crc.final() };
}

pub fn deflate(alloc: Allocator, in: *Io.Reader, out: *Io.Writer, level: usize) !Stats {
    return encode(alloc, in, out, level, .raw);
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
    return encode(alloc, in, out, level, .zlib);
}
pub fn inflatezlib(alloc: Allocator, in: *Io.Reader, out: ?*Io.Writer) !Stats {
    return decode(alloc, in, out, .zlib);
}

fn block(alloc: Allocator, dst: []u8, src: Str, level: ?usize, format: flate.Container) !usize {
    var in = Io.Reader.fixed(src);
    var out = Io.Writer.fixed(dst);
    if (level) |n| {
        // DEFLATE needs bit writer space in addition to the encoded length.
        var buf: [8192]u8 = undefined;
        if (dst.len < buf.len) {
            var scratch = Io.Writer.fixed(&buf);
            _ = try encode(alloc, &in, &scratch, n, format);
            try out.writeAll(scratch.buffered());
        } else _ = try encode(alloc, &in, &out, n, format);
    } else _ = try decode(alloc, &in, &out, format);
    return out.end;
}

pub fn deflateblock(alloc: Allocator, dst: []u8, src: Str, level: usize) !usize {
    return block(alloc, dst, src, level, .raw);
}
pub fn inflateblock(alloc: Allocator, dst: []u8, src: Str) !usize {
    return block(alloc, dst, src, null, .raw);
}
pub fn deflatezlibblock(alloc: Allocator, dst: []u8, src: Str, level: usize) !usize {
    return block(alloc, dst, src, level, .zlib);
}
pub fn inflatezlibblock(alloc: Allocator, dst: []u8, src: Str) !usize {
    return block(alloc, dst, src, null, .zlib);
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
