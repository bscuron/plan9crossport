// 9P2000, including plan9port's openfd extension. Decoded byte slices borrow
// the input frame. Copy anything that must outlive the next transport read.
const std = @import("std");
const Bytes = []const u8;
pub const nofid = std.math.maxInt(u32);
pub const notag = std.math.maxInt(u16);
pub const max_walk = 16;
pub const fcallfmt = @import("fcallfmt.zig").fcallfmt;
pub const dirfmt = @import("fcallfmt.zig").dirfmt;

/// lib9 %M. The second column gives exclusive access priority over symlink.
pub fn dirmodefmt(mode: u32) [11]u8 {
    var result = "-----------".*;
    for ("daADSP", [_]u32{ 0x80000000, 0x40000000, 0x08000000, 0x00800000, 0x00100000, 0x00200000 }) |ch, mask| {
        if (mode & mask != 0) {
            result[0] = ch;
            break;
        }
    }
    if (mode & 0x20000000 != 0) result[1] = 'l' else if (mode & 0x02000000 != 0) result[1] = 'L';
    for ("rwxrwxrwx", 0..) |ch, i| {
        if (mode & (@as(u32, 0o400) >> @intCast(i)) != 0) result[2 + i] = ch;
    }
    return result;
}

/// lib9's raw message reader treats incomplete frames as EOF, including
/// a failed body read. The stricter lib9p server also validates the tag
/// boundary and distinguishes truncation from a clean end of stream.
pub fn read9pmsg(in: *std.Io.Reader, buf: []u8) !usize {
    if (buf.len < 4) return error.ShortBuffer;
    in.readSliceAll(buf[0..4]) catch |err| switch (err) {
        error.EndOfStream => return 0,
        else => return err,
    };
    const n = std.mem.readInt(u32, buf[0..4], .little);
    if (n <= 4 or n > buf.len) return error.InvalidLength;
    in.readSliceAll(buf[4..n]) catch return 0;
    return n;
}

test "read9pmsg accepts short payloads and returns zero for truncated input" {
    const t = std.testing;
    const data = "\x05\x00\x00\x00a\x06\x00\x00\x00bc";
    var buf: [6]u8 = undefined;
    var input = std.Io.Reader.fixed(data);
    try t.expectEqual(5, try read9pmsg(&input, &buf));
    try t.expectEqualStrings(data[0..5], buf[0..5]);
    try t.expectEqual(6, try read9pmsg(&input, &buf));
    try t.expectEqualStrings(data[5..], &buf);
    for (0..6) |len| {
        input = .fixed(data[5..][0..len]);
        try t.expectEqual(0, try read9pmsg(&input, &buf));
    }
    input = .fixed("\x04\x00\x00\x00");
    try t.expectError(error.InvalidLength, read9pmsg(&input, &buf));
    input = .fixed(data[5..]);
    try t.expectError(error.InvalidLength, read9pmsg(&input, buf[0..5]));
}

pub const Kind = enum(u8) {
    Topenfd = 98,
    Ropenfd,
    Tversion,
    Rversion,
    Tauth,
    Rauth,
    Tattach,
    Rattach,
    Rerror = 107,
    Tflush,
    Rflush,
    Twalk,
    Rwalk,
    Topen,
    Ropen,
    Tcreate,
    Rcreate,
    Tread,
    Rread,
    Twrite,
    Rwrite,
    Tclunk,
    Rclunk,
    Tremove,
    Rremove,
    Tstat,
    Rstat,
    Twstat,
    Rwstat,
};
pub const Qid = struct { kind: u8 = 0, version: u32 = 0, path: u64 = 0 };
pub const Stat = struct {
    kind: u16 = 0,
    dev: u32 = 0,
    qid: Qid = .{},
    mode: u32 = 0,
    atime: u32 = 0,
    mtime: u32 = 0,
    length: u64 = 0,
    name: Bytes = "",
    uid: Bytes = "",
    gid: Bytes = "",
    muid: Bytes = "",

    /// A Twstat template leaves every field unchanged until explicitly set.
    pub fn nulldir() Stat {
        return .{
            .kind = 0xffff,
            .dev = 0xffffffff,
            .qid = .{ .kind = 0xff, .version = 0xffffffff, .path = std.math.maxInt(u64) },
            .mode = 0xffffffff,
            .atime = 0xffffffff,
            .mtime = 0xffffffff,
            .length = std.math.maxInt(u64),
        };
    }

    fn cStrings(self: Stat) Stat {
        var result = self;
        inline for (.{ "name", "uid", "gid", "muid" }) |key| {
            @field(result, key) = std.mem.sliceTo(@field(self, key), 0);
        }
        return result;
    }

    pub fn sizeD2M(self: Stat) usize {
        const d = self.cStrings();
        return 49 + d.name.len + d.uid.len + d.gid.len + d.muid.len;
    }

    /// lib9 writes just the size word when the entire record will not fit.
    /// Keep encode() strict for callers that need a complete wire record.
    pub fn convD2M(self: Stat, buf: []u8) !usize {
        if (buf.len < 2) return 0;
        const size = self.sizeD2M();
        if (size > buf.len) {
            std.mem.writeInt(u16, buf[0..2], @truncate(size - 2), .little);
            return 2;
        }
        return (try self.cStrings().encode(buf)).len;
    }

    /// Read one directory entry. Like convM2D, ignore the advertised
    /// record size and return the bytes consumed. With no string storage
    /// only the numeric fields are retained. Use decode for strict framing.
    pub fn convM2D(buf: Bytes, strings: ?[]u8) !struct { entry: Stat, consumed: usize } {
        var c = Cursor{ .input = buf };
        var value: Stat = .{};
        try c.stat(&value, false);
        var pos: usize = 0;
        inline for (.{ "name", "uid", "gid", "muid" }) |key| {
            const field = &@field(value, key);
            if (strings) |dest| {
                if (dest.len - pos <= field.len) return error.ShortBuffer;
                const end = pos + field.len;
                @memmove(dest[pos..end], field.*);
                dest[end] = 0;
                // Preserve the whole counted field in storage but expose
                // the NUL-terminated value used by C callers.
                field.* = std.mem.sliceTo(dest[pos..end], 0);
                pos = end + 1;
            } else field.* = "";
        }
        return .{ .entry = value, .consumed = c.pos };
    }

    pub fn statcheck(buf: Bytes) bool {
        _ = decode(buf) catch return false;
        return true;
    }

    pub fn encode(self: Stat, buf: []u8) !Bytes {
        var c = Cursor{ .output = buf };
        var value = self;
        try c.stat(&value, true);
        return buf[0..c.pos];
    }
    pub fn decode(buf: Bytes) !Stat {
        var c = Cursor{ .input = buf };
        var value: Stat = .{};
        try c.stat(&value, true);
        if (c.pos != buf.len) return error.InvalidLength;
        return value;
    }
};
pub const Message = struct {
    kind: Kind,
    tag: u16 = 0,
    fid: u32 = 0,
    afid: u32 = nofid,
    msize: u32 = 0,
    version: Bytes = "",
    oldtag: u16 = 0,
    ename: Bytes = "",
    qid: Qid = .{},
    iounit: u32 = 0,
    uname: Bytes = "",
    aname: Bytes = "",
    perm: u32 = 0,
    name: Bytes = "",
    mode: u8 = 0,
    newfid: u32 = 0,
    nwalk: u16 = 0,
    names: [max_walk]Bytes = @splat(""),
    qids: [max_walk]Qid = @splat(.{}),
    offset: u64 = 0,
    count: u32 = 0,
    data: Bytes = "",
    stat: Bytes = "",
    unixfd: u32 = 0,

    /// Only string fields use C terminators. Data and stat are binary.
    /// On input, move the bytes over the high byte of the length word.
    fn cString(field: *Bytes, storage: ?[]u8) void {
        if (storage) |buf| {
            const start = @intFromPtr(field.ptr) - @intFromPtr(buf.ptr) - 1;
            const dest = buf[start..][0..field.len];
            @memmove(dest, field.*);
            buf[start + field.len] = 0;
            field.* = dest;
        }
        field.* = std.mem.sliceTo(field.*, 0);
    }

    fn cStrings(self: *const Message, storage: ?[]u8) !Message {
        var msg = self.*;
        if (msg.kind == .Twalk and msg.nwalk > max_walk) return error.TooManyElements;
        switch (msg.kind) {
            .Tversion, .Rversion => cString(&msg.version, storage),
            .Tauth, .Tattach => {
                cString(&msg.uname, storage);
                cString(&msg.aname, storage);
            },
            .Rerror => cString(&msg.ename, storage),
            .Tcreate => cString(&msg.name, storage),
            .Twalk => for (msg.names[0..msg.nwalk]) |*name| cString(name, storage),
            else => {},
        }
        return msg;
    }

    pub fn sizeS2M(self: *const Message) !usize {
        var c = Cursor{ .counting = true };
        var msg = try self.cStrings(null);
        try c.frame(&msg);
        return c.pos;
    }

    /// Return zero without touching the destination if it cannot fit.
    pub fn convS2M(self: *const Message, buf: []u8) !usize {
        if (try self.sizeS2M() > buf.len) return 0;
        const msg = try self.cStrings(null);
        return (try msg.encode(buf)).len;
    }

    /// Decode the first frame, leaving trailing messages untouched. Like
    /// lib9, shift text over its size word to make room for a terminator.
    /// The resulting slices borrow the caller's mutable storage.
    pub fn convM2S(buf: []u8) !struct { message: Message, consumed: usize } {
        if (buf.len < 7) return error.ShortBuffer;
        const size = std.mem.readInt(u32, buf[0..4], .little);
        if (size < 7 or size > buf.len) return error.InvalidLength;
        const msg = try decode(buf[0..size]);
        return .{ .message = try msg.cStrings(buf), .consumed = size };
    }

    pub fn encode(self: *const Message, buf: []u8) !Bytes {
        var c = Cursor{ .output = buf };
        var m = self.*;
        try c.frame(&m);
        return buf[0..c.pos];
    }
    pub fn decode(buf: Bytes) !Message {
        var c = Cursor{ .input = buf };
        var m = Message{ .kind = .Tversion };
        try c.frame(&m);
        return m;
    }
};

// A single field order drives both directions. Every field consumes a bounded
// slice, including variable-sized lists and nested stat records.
const Cursor = struct {
    input: Bytes = "",
    output: ?[]u8 = null,
    counting: bool = false,
    pos: usize = 0,
    fn reserve(c: *Cursor, n: usize) !usize {
        const len = if (c.counting) std.math.maxInt(u32) else if (c.output) |buf| buf.len else c.input.len;
        if (n > len - c.pos) return error.ShortBuffer;
        const start = c.pos;
        c.pos += n;
        return start;
    }
    fn int(c: *Cursor, v: anytype) !void {
        const T = @TypeOf(v.*);
        const n = @sizeOf(T);
        const start = try c.reserve(n);
        if (c.counting) return;
        if (c.output) |buf| std.mem.writeInt(T, buf[start..][0..n], v.*, .little) else v.* = std.mem.readInt(T, c.input[start..][0..n], .little);
    }
    fn bytes(c: *Cursor, comptime T: type, v: *Bytes) !void {
        var size = std.math.cast(T, v.len) orelse return error.InvalidLength;
        try c.int(&size);
        const start = try c.reserve(size);
        if (c.counting) return;
        if (c.output) |buf| @memcpy(buf[start..c.pos], v.*) else v.* = c.input[start..c.pos];
    }
    fn qid(c: *Cursor, q: *Qid) !void {
        try c.int(&q.kind);
        try c.int(&q.version);
        try c.int(&q.path);
    }
    fn stat(c: *Cursor, s: *Stat, check_size: bool) !void {
        var size: u16 = 0;
        try c.int(&size);
        try c.int(&s.kind);
        try c.int(&s.dev);
        try c.qid(&s.qid);
        try c.int(&s.mode);
        try c.int(&s.atime);
        try c.int(&s.mtime);
        try c.int(&s.length);
        try c.bytes(u16, &s.name);
        try c.bytes(u16, &s.uid);
        try c.bytes(u16, &s.gid);
        try c.bytes(u16, &s.muid);
        if (c.output) |buf| std.mem.writeInt(u16, buf[0..2], std.math.cast(u16, c.pos - 2) orelse return error.InvalidLength, .little) else if (check_size and size != c.pos - 2) return error.InvalidLength;
    }
    fn frame(c: *Cursor, m: *Message) !void {
        var size: u32 = 0;
        try c.int(&size);
        if (!c.counting and c.output == null and size != c.input.len) return error.InvalidLength;
        var kind = @backingInt(m.kind);
        try c.int(&kind);
        m.kind = std.enums.fromInt(Kind, kind) orelse return error.BadType;
        try c.int(&m.tag);
        switch (m.kind) {
            .Tversion, .Rversion => {
                try c.int(&m.msize);
                try c.bytes(u16, &m.version);
            },
            .Tauth, .Tattach => {
                if (m.kind == .Tattach) try c.int(&m.fid);
                try c.int(&m.afid);
                try c.bytes(u16, &m.uname);
                try c.bytes(u16, &m.aname);
            },
            .Rauth, .Rattach => try c.qid(&m.qid),
            .Rerror => try c.bytes(u16, &m.ename),
            .Tflush => try c.int(&m.oldtag),
            .Rflush, .Rclunk, .Rremove, .Rwstat => {},
            .Twalk, .Rwalk => {
                if (m.kind == .Twalk) {
                    try c.int(&m.fid);
                    try c.int(&m.newfid);
                }
                try c.int(&m.nwalk);
                if (m.nwalk > max_walk) return error.TooManyElements;
                for (0..m.nwalk) |i| {
                    if (m.kind == .Twalk) try c.bytes(u16, &m.names[i]) else try c.qid(&m.qids[i]);
                }
            },
            .Topen, .Topenfd, .Tcreate => {
                try c.int(&m.fid);
                if (m.kind == .Tcreate) {
                    try c.bytes(u16, &m.name);
                    try c.int(&m.perm);
                }
                try c.int(&m.mode);
            },
            .Ropen, .Ropenfd, .Rcreate => {
                try c.qid(&m.qid);
                try c.int(&m.iounit);
                if (m.kind == .Ropenfd) try c.int(&m.unixfd);
            },
            .Tread, .Twrite => {
                try c.int(&m.fid);
                try c.int(&m.offset);
                if (m.kind == .Tread) try c.int(&m.count) else try c.bytes(u32, &m.data);
            },
            .Rread => try c.bytes(u32, &m.data),
            .Rwrite => try c.int(&m.count),
            .Tclunk, .Tremove, .Tstat => try c.int(&m.fid),
            .Twstat, .Rstat => {
                if (m.kind == .Twstat) try c.int(&m.fid);
                try c.bytes(u16, &m.stat);
            },
        }
        if (m.kind == .Rread or m.kind == .Twrite) m.count = @intCast(m.data.len);
        if (c.counting) return;
        if (c.output) |buf| std.mem.writeInt(u32, buf[0..4], std.math.cast(u32, c.pos) orelse return error.InvalidLength, .little) else if (c.pos != size) return error.InvalidLength;
    }
};

test "9P2000 version request" {
    const m = Message{ .kind = .Tversion, .tag = notag, .msize = 8192, .version = "9P2000" };
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("\x13\x00\x00\x00\x64\xff\xff\x00\x20\x00\x00\x06\x009P2000", try m.encode(&buf));
}
test "all frame types round trip and reject truncation" {
    var a: [1024]u8 = undefined;
    var b: [1024]u8 = undefined;
    for (std.enums.values(Kind)) |kind| {
        var m = Message{ .kind = kind, .tag = 42, .fid = 234, .offset = 0x123456789, .data = "a\x00b", .nwalk = 2, .uname = "ü", .qid = .{ .path = 777 }, .stat = "stat" };
        m.names[0] = "abc";
        m.qids[1].version = 16;
        const frame = try m.encode(&a);
        const decoded = try Message.decode(frame);
        try std.testing.expectEqualStrings(frame, try decoded.encode(&b));
        try std.testing.expectError(error.InvalidLength, Message.decode(frame[0 .. frame.len - 1]));
    }
}

test "lib9 Fcall conversion preserves binary data and stops after one frame" {
    const first = Message{ .kind = .Tcreate, .name = "name\x00ignored" };
    const second = Message{ .kind = .Rread, .data = "x\x00y" };
    var buf: [80]u8 = @splat(0xff);
    const n = try first.sizeS2M();
    try std.testing.expectEqual(0, try first.convS2M(buf[0 .. n - 1]));
    try std.testing.expectEqual(0xff, buf[0]);
    try std.testing.expectEqual(n, try first.convS2M(&buf));
    const m = try second.convS2M(buf[n..]);
    const a = try Message.convM2S(&buf);
    try std.testing.expectEqual(n, a.consumed);
    try std.testing.expectEqualStrings("name", a.message.name);
    const b = try Message.convM2S(buf[n..]);
    try std.testing.expectEqual(m, b.consumed);
    try std.testing.expectEqualStrings(second.data, b.message.data);
    try std.testing.expectError(error.InvalidLength, Message.convM2S(buf[n..][0 .. m - 1]));
}
