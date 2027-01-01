// libhttpd/hio.c. Readers and writers are borrowed. A body is a bounded
// view of its parent, leaving any pipelined bytes on the parent.
const std = @import("std");
const Io = std.Io;
const Hio = @This();
const Str = []const u8;
pub const size = 32 * 1024;
pub const State = enum { none, read, end, write, failed };
const Encoding = enum { identity, chunked, continuation };

state: State,
source: ?*Io.Reader = null,
sink: ?*Io.Writer = null,
registry: ?*const fmt.Registry = null,
parent: ?*Hio = null,
encoding: Encoding = .identity,
remaining: usize = std.math.maxInt(usize),
seek: u64 = 0,
pos: usize = 0,
stop: usize = 0,
buf: [size + 1]u8 = undefined,

pub fn reader(r: *Io.Reader) Hio {
    return .{ .state = .read, .source = r };
}

pub fn writer(w: *Io.Writer) Hio {
    return .{ .state = .write, .sink = w };
}

pub fn bodyPush(h: *Hio, len: usize, transfer: ?Str) !Hio {
    if (h.state != .read) return error.InvalidState;
    var body: Hio = .{ .state = .read, .parent = h, .remaining = len };
    if (transfer) |te| {
        if (std.ascii.eqlIgnoreCase(te, "chunked")) {
            body.encoding = .chunked;
            body.remaining = 0;
        } else if (!std.ascii.eqlIgnoreCase(te, "identity")) return error.UnsupportedEncoding;
    }
    return body;
}

/// Offset equivalent of hbuflen(h, h->start + offset).
pub fn bufLen(h: *const Hio, offset: usize) !usize {
    const end = switch (h.state) {
        .read, .end => h.stop,
        .write => size,
        else => return error.InvalidState,
    };
    if (offset > end) return error.InvalidOffset;
    return end - offset;
}

pub fn isError(h: *const Hio) bool {
    return h.state == .failed;
}

fn fail(h: *Hio) void {
    h.state = .failed;
    h.pos = h.stop;
}

pub fn getc(h: *Hio) ?u8 {
    if (h.pos == h.stop and h.readBuf(h.pos -| 4) == null) return null;
    defer h.pos += 1;
    return h.buf[h.pos];
}

pub fn ungetc(h: *Hio) !void {
    if (h.state == .end) {
        h.state = .read;
    } else if (h.state == .read and h.pos != 0) {
        h.pos -= 1;
    } else {
        h.fail();
        return error.InvalidState;
    }
}

fn nextChunk(h: *Hio, parent: *Hio) !usize {
    if (h.encoding == .continuation) {
        var c = parent.getc() orelse return error.Truncated;
        if (c == '\r') c = parent.getc() orelse return error.Truncated;
        if (c != '\n') return error.MissingDelimiter;
    }
    h.encoding = .continuation;
    var n: usize = 0;
    var extension = false;
    while (parent.getc()) |c| {
        if (c == '\n') return n;
        if (extension) continue;
        const digit = std.fmt.charToDigit(c, 16) catch {
            extension = true;
            continue;
        };
        n = try std.math.mul(usize, n, 16);
        n += digit;
    }
    return error.Truncated;
}

fn fill(h: *Hio, dest: []u8) !usize {
    if (h.state == .end or dest.len == 0) return 0;
    if (h.parent) |parent| {
        if (h.remaining == 0 and h.encoding != .identity)
            h.remaining = try h.nextChunk(parent);
        const n = @min(dest.len, h.remaining);
        while (parent.stop - parent.pos < n) {
            const before = parent.stop - parent.pos;
            _ = parent.readBuf(parent.pos) orelse return error.Truncated;
            if (parent.stop - parent.pos <= before) return error.Truncated;
        }
        @memcpy(dest[0..n], parent.buf[parent.pos..][0..n]);
        parent.pos += n;
        return n;
    }
    var vec = [_][]u8{dest[0..@min(dest.len, h.remaining)]};
    if (vec[0].len == 0) return 0;
    const r = h.source orelse return error.InvalidState;
    while (true) {
        const n = r.readVec(&vec) catch |err| switch (err) {
            error.EndOfStream => return 0,
            else => return err,
        };
        if (n != 0) return n;
    }
}

/// Preserve the suffix starting at save, or discard all previous bytes.
pub fn readBuf(h: *Hio, save: ?usize) ?Str {
    const start = save orelse h.stop;
    if (start > h.stop or (h.state != .read and h.state != .end)) {
        h.fail();
        return null;
    }
    const kept = h.stop - start;
    std.mem.copyForwards(u8, h.buf[0..kept], h.buf[start..h.stop]);
    h.seek += start;
    h.pos -|= start;
    const n = h.fill(h.buf[kept..size]) catch {
        h.fail();
        return null;
    };
    if (n == 0) h.state = .end;
    h.remaining -= n;
    h.stop = kept + n;
    h.buf[h.stop] = 0;
    return if (h.pos == h.stop) null else h.buf[0..h.stop];
}

fn emit(h: *Hio, force: bool, length: bool) !void {
    errdefer h.fail();
    if (h.state != .write) return error.InvalidState;
    if (h.pos == 0 and !force) return;
    const w = h.sink.?;
    var header: [20]u8 = undefined;
    const chunk = h.encoding != .identity;
    const prefix = if (chunk) try std.fmt.bufPrint(&header, "{x}\r\n", .{h.pos}) else "";
    const n = prefix.len + h.pos + @as(usize, if (chunk) 2 else 0);
    if (length) try w.print("Content-Length: {d}\r\n\r\n", .{n});
    try w.writeAll(prefix);
    try w.writeAll(h.buf[0..h.pos]);
    if (chunk) try w.writeAll("\r\n");
    try w.flush();
    h.seek += n;
    h.pos = 0;
}

pub fn flush(h: *Hio) !void {
    try h.emit(false, false);
}

pub fn lflush(h: *Hio) !void {
    try h.emit(false, true);
}

pub fn xferenc(h: *Hio, on: bool) !void {
    if (h.encoding != .identity and !on) try h.flush();
    try h.emit(true, false);
    h.encoding = if (on) .chunked else .identity;
}

pub fn close(h: *Hio) !void {
    if (h.state == .write) try h.xferenc(false);
    h.* = .{ .state = .none };
}

pub fn putc(h: *Hio, byte: u8) !void {
    if (h.state != .write or h.pos == size) try h.flush();
    h.buf[h.pos] = byte;
    h.pos += 1;
}

pub fn write(h: *Hio, data: Str) !usize {
    if (h.state != .write or data.len >= size - h.pos) try h.flush();
    var rest = data;
    while (rest.len >= size) : (rest = rest[size..]) {
        @memcpy(h.buf[0..size], rest[0..size]);
        h.pos = size;
        try h.flush();
    }
    @memcpy(h.buf[h.pos..][0..rest.len], rest);
    h.pos += rest.len;
    return data.len;
}

test "Hio decodes extensions and leaves trailers on the parent" {
    var input = Io.Reader.fixed("3;ext\r\na\x00b\r\n2\ncd\n0\r\nZ");
    var root = reader(&input);
    var body = try root.bodyPush(99, "CHUNKED");
    for ("a\x00bcd") |c| try std.testing.expectEqual(c, body.getc().?);
    try std.testing.expectEqual(null, body.getc());
    try std.testing.expect(!body.isError());
    try std.testing.expectEqual('Z', root.getc().?);
}

test "Hio bounds identity bodies and reports invalid framing" {
    var input = Io.Reader.fixed("ab1\na!0\n");
    var root = reader(&input);
    try std.testing.expectError(error.UnsupportedEncoding, root.bodyPush(0, "gzip"));
    var first = try root.bodyPush(2, null);
    try std.testing.expectEqualStrings("ab", first.readBuf(null).?);
    try std.testing.expectEqual('a', first.getc().?);
    try first.ungetc();
    try std.testing.expectEqual('a', first.getc().?);
    try std.testing.expectEqual('b', first.getc().?);
    try std.testing.expectEqual(null, first.getc());
    try first.ungetc();
    try std.testing.expectEqual(null, first.getc());
    var second = try root.bodyPush(0, "chunked");
    try std.testing.expectEqual('a', second.getc().?);
    try std.testing.expectEqual(null, second.getc());
    try std.testing.expect(second.isError());
}

test "Hio separates chunked flushes and terminates on close" {
    var buf: [100]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    var h = writer(&out);
    _ = try h.write("abc");
    try h.lflush();
    try h.xferenc(true);
    try h.putc('x');
    try h.flush();
    try h.flush();
    _ = try h.write("yz");
    try h.close();
    try std.testing.expectEqualStrings("Content-Length: 3\r\n\r\nabc1\r\nx\r\n2\r\nyz\r\n0\r\n\r\n", out.buffered());
}

const fmt = @import("format.zig");
const utf = @import("utf.zig");

pub fn print(h: *Hio, a: std.mem.Allocator, pattern: Str, args: []const fmt.Arg) !usize {
    var text = Io.Writer.Allocating.init(a);
    defer text.deinit();
    if (h.registry) |registry| {
        try registry.print(&text.writer, pattern, args);
    } else {
        try fmt.fmtprint(&text.writer, pattern, args);
    }
    // fmtvprint fills the current block one rune at a time and returns
    // zero on success. A rune never straddles two output chunks.
    var rest = text.written();
    while (utf.decode(rest)) |rune| {
        if (h.state != .write or rune.width > size - h.pos) try h.flush();
        @memcpy(h.buf[h.pos..][0..rune.width], rest[0..rune.width]);
        h.pos += rune.width;
        rest = rest[rune.width..];
    }
    return 0;
}

const states = "nrewE";

/// Serialize unread bytes using the original Hio 0x80 escape convention.
/// A continuation chunk has no printable transfer code in libhttpd.
pub fn unload(h: *const Hio, a: std.mem.Allocator) ![:0]u8 {
    if (h.state != .read and h.state != .end) return error.InvalidState;
    if (h.encoding == .continuation) return error.UnsupportedEncoding;
    const unread = h.buf[h.pos..h.stop];
    var result = try a.allocSentinel(u8, 2 + unread.len + std.mem.countScalar(u8, unread, 0x80), 0);
    result[0] = states[@backingInt(h.state)];
    result[1] = if (h.encoding == .chunked) 'x' else ' ';
    var n: usize = 2;
    for (unread) |c| {
        if (c == 0x80) {
            result[n] = 0x80;
            n += 1;
        }
        result[n] = if (c == 0) 0x80 else c;
        n += 1;
    }
    return result;
}

pub fn load(h: *Hio, dump: Str) !void {
    if (dump.len < 2) return error.InvalidState;
    const state: State = switch (dump[0]) {
        'r' => .read,
        'e' => .end,
        else => return error.InvalidState,
    };
    const encoding: Encoding = switch (dump[1]) {
        'x' => .chunked,
        ' ' => .identity,
        else => return error.UnsupportedEncoding,
    };
    var i: usize = 2;
    var n: usize = 0;
    while (i < dump.len and dump[i] != 0) : (i += 1) {
        if (n >= size - 1) {
            h.fail();
            return error.BufferTooLong;
        }
        var c = dump[i];
        if (c == 0x80) {
            if (i + 1 < dump.len and dump[i + 1] == 0x80) i += 1 else c = 0;
        }
        h.buf[n] = c;
        n += 1;
    }
    h.buf[n] = 0;
    h.state = state;
    h.encoding = encoding;
    h.seek = 0;
    h.pos = 0;
    h.stop = n;
}

test "Hio snapshots contain unread bytes with literal and escaped NULs" {
    var input = Io.Reader.fixed("!a\x00b\x80c");
    var h = reader(&input);
    try std.testing.expectEqual('!', h.getc().?);
    const dump = try h.unload(std.testing.allocator);
    defer std.testing.allocator.free(dump);
    try std.testing.expectEqualStrings("r a\x80b\x80\x80c", dump);
    try h.load(dump);
    for ("a\x00b\x80c") |c| try std.testing.expectEqual(c, h.getc().?);
    try std.testing.expectEqual(null, h.getc());
}

test "Hio formats Plan 9 fields and bounds truncated bodies" {
    var buf: [100]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    var h = writer(&out);
    try std.testing.expectEqual(0, try h.print(std.testing.allocator, "%d%s", &.{ .{ .int = 23 }, .{ .str = "ms" } }));
    try h.close();
    try std.testing.expectEqualStrings("23ms", out.buffered());
    var input = Io.Reader.fixed("abc");
    var root = reader(&input);
    var body = try root.bodyPush(4, "identity");
    try std.testing.expectEqual(null, body.getc());
    try std.testing.expect(body.isError());
}

test "Hio hprint leaves a multibyte rune intact at the chunk boundary" {
    const t = std.testing;
    var out = Io.Writer.Allocating.init(t.allocator);
    defer out.deinit();
    var h = writer(&out.writer);
    try h.xferenc(true);
    const pad: [size - 1]u8 = @splat('a');
    try t.expectEqual(pad.len, try h.write(&pad));
    try t.expectEqual(1, try h.bufLen(h.pos));
    try t.expectEqual(0, try h.print(t.allocator, "%s", &.{.{ .str = "λ!" }}));
    try t.expectEqual(size - 3, try h.bufLen(h.pos));
    try h.close();
    try t.expectEqualStrings("7fff\r\n", out.written()[0..6]);
    try t.expectEqualStrings("\r\n3\r\nλ!\r\n0\r\n\r\n", out.written()[6 + pad.len ..]);
}
