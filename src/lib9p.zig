// Synchronous 9P2000 request dispatch, usable on stdio or a posted stream.
const std = @import("std");
const Io = std.Io;
const p = @import("ninep.zig");
const Msg = p.Message;
pub const max_frame = 8192 + 24;

pub const Options = struct {
    debug_name: ?[]const u8 = null,
    /// Protect shared state while handling the request and serializing any
    /// borrowed reply data. Transport reads and writes run outside the lock.
    mutex: ?*Io.Mutex = null,
    /// For Unix sockets, flush a complete Ropenfd before its control byte.
    descriptor: ?struct { writer: *Io.net.Stream.Writer, pending: *?Io.net.Stream } = null,
};

/// Returns null only on clean EOF between messages. Slices borrow buf.
pub fn receiveFrame(in: *Io.Reader, buf: []u8) !?[]const u8 {
    if (buf.len < 7) return error.InvalidLength;
    // Ropenfd clients use an unbuffered stream so the control byte that
    // follows the frame is left for recvmsg. takeByte needs a buffer.
    const n = try in.readSliceShort(buf[0..4]);
    if (n == 0) return null;
    if (n < 4) return error.EndOfStream;
    const size = std.mem.readInt(u32, buf[0..4], .little);
    if (size < 7 or size > buf.len) return error.InvalidLength;
    try in.readSliceAll(buf[4..size]);
    return buf[0..size];
}

pub fn receive(in: *Io.Reader, buf: []u8) !?Msg {
    return try Msg.decode(try receiveFrame(in, buf) orelse return null);
}

pub fn send(out: *Io.Writer, frame: []const u8) !void {
    try out.writeAll(frame);
    try out.flush();
}

/// respond(context, *const Message, io) returns !Message. It handles version
/// negotiation, including resetting its fids. The loop enforces the agreed
/// message size and sets the response tag to match the request.
pub fn serve(io: Io, in: *Io.Reader, out: *Io.Writer, options: Options, context: anytype, comptime respond: anytype) !void {
    var input: [max_frame]u8 = undefined;
    var output: [max_frame]u8 = undefined;
    var limit: u32 = max_frame;
    while (try receive(in, input[0..limit])) |t| {
        const frame = blk: {
            if (options.mutex) |m| try m.lock(io);
            defer if (options.mutex) |m| m.unlock(io);
            var r = try respond(context, &t, io);
            r.tag = t.tag;
            if (r.kind == .Rversion) {
                if (t.kind != .Tversion or r.msize < 24 or r.msize > @min(max_frame, t.msize)) return error.InvalidLength;
                limit = r.msize;
            }
            if (options.debug_name) |name| std.debug.print("{s} {d}: {s} -> {s}\n", .{ name, t.tag, @tagName(t.kind), @tagName(r.kind) });
            break :blk r.encode(output[0..limit]) catch {
                r = .{ .kind = .Rerror, .tag = t.tag, .ename = "too large" };
                break :blk try r.encode(output[0..limit]);
            };
        };
        try send(out, frame);
        const fdpass = @import("openfd.zig");
        if (fdpass.supported) if (options.descriptor) |fd| {
            if (fd.pending.*) |end| {
                fd.pending.* = null;
                defer end.close(io);
                try fdpass.send(fd.writer, end);
            }
        };
    }
}

test "distinguish clean EOF from truncated frame and enforce size" {
    const t = std.testing;
    var buf: [7]u8 = undefined;
    var r = Io.Reader.fixed("");
    try t.expect(try receive(&r, &buf) == null);
    r = .fixed("\x07\x00");
    try t.expectError(error.EndOfStream, receive(&r, &buf));
    r = .fixed("\x07\x00\x00\x00");
    try t.expectError(error.EndOfStream, receive(&r, &buf));
    r = .fixed("\x08\x00\x00\x00");
    try t.expectError(error.InvalidLength, receive(&r, &buf));
}

/// lib9p dispatch for synthetic files with OREAD-only open callbacks and
/// no create, write or wstat handlers. Check after the fid lookup. Remove
/// still goes through the server so it can release the fid before replying.
pub const ReadOnlyFid = struct {
    opened: bool = false,
    dir: DirReader = .{},

    pub fn check(f: *ReadOnlyFid, t: *const Msg, directory: bool) ?[]const u8 {
        const botch = "9P protocol botch";
        switch (t.kind) {
            .Twalk => {
                if (f.opened) return "cannot clone open fid";
                if (t.nwalk != 0 and !directory) return "walk in non-directory";
            },
            .Topen => {
                if (f.opened) return botch;
                if (directory and t.mode & ~@as(u8, 64) != 0) return "is a directory";
                if (t.mode != 0) return "permission denied";
                f.opened = true;
                f.dir = .{};
            },
            .Tcreate => {
                if (f.opened) return botch;
                return if (directory) "create prohibited" else "create in non-directory";
            },
            .Tread => {
                // The C server accepts OEXEC reads, including omode -1 & 3.
                if (t.count > std.math.maxInt(i32)) return botch;
                if (t.offset > std.math.maxInt(i64)) return "bad offset";
                if (directory and t.offset != 0 and t.offset != f.dir.offset) return "bad offset";
            },
            .Twrite => {
                if (t.offset > std.math.maxInt(i64)) return botch;
                return if (f.opened) "write on fid with open mode 0x0" else "write on fid with open mode 0xffffffff";
            },
            .Twstat => return "wstat prohibited",
            else => {},
        }
        return null;
    }

    pub fn readCount(count: u32, msize: u32) u32 {
        return @min(count, msize -| 24);
    }
};

/// Per-open-directory position. A read at offset zero rewinds. A short
/// buffer never advances over an entry or splits a stat record.
pub const DirReader = struct {
    index: usize = 0,
    offset: u64 = 0,

    pub fn read(d: *DirReader, offset: u64, buf: []u8, context: anytype, comptime generate: anytype) ![]const u8 {
        if (offset == 0) d.* = .{} else if (offset != d.offset) return error.BadOffset;
        var used: usize = 0;
        while (used < buf.len) {
            const entry = generate(context, d.index) orelse break;
            const size = try entry.convD2M(buf[used..]);
            if (size <= 2) break;
            used += size;
            d.index += 1;
        }
        d.offset += used;
        return buf[0..used];
    }
};

test "directory reads resume only at record boundaries" {
    const Source = struct {
        fn generate(_: void, i: usize) ?p.Stat {
            if (i > 1) return null;
            return .{ .name = if (i == 0) "a" else "b" };
        }
    };
    var d = DirReader{};
    var buf: [64]u8 = undefined;
    const t = std.testing;
    try t.expectEqual(0, (try d.read(0, buf[0..12], {}, Source.generate)).len);
    const first = try d.read(0, &buf, {}, Source.generate);
    try t.expectEqualStrings("a", (try p.Stat.decode(first)).name);
    try t.expectError(error.BadOffset, d.read(1, &buf, {}, Source.generate));
    const second = try d.read(first.len, &buf, {}, Source.generate);
    try t.expectEqualStrings("b", (try p.Stat.decode(second)).name);
    try t.expectEqual(0, (try d.read(d.offset, &buf, {}, Source.generate)).len);
}

test "an unbuffered frame leaves the descriptor control byte unread" {
    const Source = struct {
        bytes: Io.Reader,
        reader: Io.Reader = .{ .vtable = &.{ .stream = stream }, .buffer = &.{}, .seek = 0, .end = 0 },
        fn stream(r: *Io.Reader, w: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
            const source: *@This() = @fieldParentPtr("reader", r);
            return source.bytes.stream(w, limit);
        }
    };
    const frame = "\x07\x00\x00\x00\x63\x01\x00";
    var source: Source = .{ .bytes = .fixed(frame ++ "\x00") };
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings(frame, (try receiveFrame(&source.reader, &buf)).?);
    try std.testing.expectEqualStrings("\x00", source.bytes.buffered());
}
