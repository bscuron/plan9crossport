// Venti block formats. All numeric fields in roots and directory entries
// are big endian. Block identity is the standard SHA-1 score of the payload.
const std = @import("std");
const mem = std.mem;
const Str = []const u8;
pub const Packet = @import("vtpacket.zig");
pub const VtLogChunk = @import("vtlog.zig").VtLogChunk;
pub const VtLog = @import("vtlog.zig").VtLog;
pub const VtLogs = @import("vtlog.zig").VtLogs;
pub const vtlogopen = @import("vtlog.zig").vtlogopen;
pub const vtlogclose = @import("vtlog.zig").vtlogclose;
pub const vtlogremove = @import("vtlog.zig").vtlogremove;
pub const vtlognames = @import("vtlog.zig").vtlognames;
pub const vtlogprint = @import("vtlog.zig").vtlogprint;
pub const vtlog = @import("vtlog.zig").vtlog;
pub const vtlogdump = @import("vtlog.zig").vtlogdump;
pub const Score = [20]u8;
pub const empty: Score = .{ 0xda, 0x39, 0xa3, 0xee, 0x5e, 0x6b, 0x4b, 0x0d, 0x32, 0x55, 0xbf, 0xef, 0x95, 0x60, 0x18, 0x90, 0xaf, 0xd8, 0x07, 0x09 };
pub const data_type = 0;
pub const dir_type = 8;
pub const root_type = 16;
pub const corrupt = 255;

/// Install as %T for local time, %lT for milliseconds, or %+T to consume
/// an explicit C long in seconds. The formatter callback has no Io argument.
pub fn vttimefmt(f: *@import("format.zig").Fmt) !c_int {
    var threaded: Io.Threaded = .init_single_threaded;
    return formatTime(f, threaded.io(), null, null);
}

/// Explicit IO and timezone for callers with a Plan 9 timezone file. A
/// supplied timestamp fixes the clock across all conversions of a log line.
pub fn formatTime(f: *@import("format.zig").Fmt, io: Io, timezone: ?Str, now: ?Io.Timestamp) !c_int {
    const fmt = @import("format.zig");
    const ns: i64 = if (f.flags & fmt.FmtSign != 0) blk: {
        const seconds: c_long = switch (try f.nextArg()) {
            .int => |i| @truncate(i),
            .uint => |u| @bitCast(@as(c_ulong, @truncate(u))),
            else => return error.InvalidArgument,
        };
        break :blk @as(i64, seconds) *% std.time.ns_per_s;
    } else @truncate((now orelse Io.Timestamp.now(io, .real)).nanoseconds);
    const tm = @import("calendar.zig").localtime(io, timezone, @divTrunc(ns, std.time.ns_per_s));
    const pattern = "%04d/%02d%02d %02d:%02d:%02d";
    try f.fmtprint(if (f.flags & fmt.FmtLong != 0) pattern ++ ".%03d" else pattern, &.{
        .{ .int = tm.year + 1900 },
        .{ .int = tm.mon + 1 },
        .{ .int = tm.mday },
        .{ .int = tm.hour },
        .{ .int = tm.min },
        .{ .int = tm.sec },
        .{ .int = @divTrunc(@rem(ns, std.time.ns_per_s), std.time.ns_per_ms) },
    });
    return 0;
}

pub fn vtscorefmt(f: *@import("format.zig").Fmt) !c_int {
    const arg = try f.nextArg();
    if (arg != .score) return error.InvalidArgument;
    if (arg.score) |bytes| {
        for (bytes) |byte| try f.fmtprint("%2.2ux", &.{.{ .uint = byte }});
    } else {
        try f.fmtprint("*", &.{});
    }
    return 0;
}

/// User-supplied fields are borrowed. Slices carry the lengths of
/// codec lists and other binary fields, including any embedded zero bytes.
pub const VtFcall = struct {
    pub const Type = enum(u8) {
        Rerror = 1,
        Tping,
        Rping,
        Thello,
        Rhello,
        Tgoodbye,
        Rgoodbye,
        Tauth0,
        Rauth0,
        Tauth1,
        Rauth1,
        Tread,
        Rread,
        Twrite,
        Rwrite,
        Tsync,
        Rsync,
        _,
    };

    msgtype: Type,
    tag: u8 = 0,
    @"error": ?Str = null,
    version: ?Str = null,
    uid: ?Str = null,
    strength: u8 = 0,
    crypto: ?Str = null,
    codec: ?Str = null,
    sid: ?Str = null,
    rcrypto: u8 = 0,
    rcodec: u8 = 0,
    auth: ?Str = null,
    score: Score = @splat(0),
    blocktype: u8 = 0,
    count: u32 = 0,
    data: ?*Packet = null,
    storage: ?std.heap.ArenaAllocator = null,
    owned_data: ?*Packet = null,

    fn length(bytes: ?Str) i64 {
        return if (bytes) |b| @intCast(b.len) else 0;
    }
};

/// Encode a C string up to its first NUL. Packet.putString remains the
/// binary-safe variant for callers that intend to send embedded NULs.
pub fn vtputstring(p: *Packet, text: ?Str) !void {
    try p.putString(mem.sliceTo(text orelse return error.NullString, 0));
}

/// Pack an unframed RPC. Rread and Twrite transfer their packet fragments,
/// leaving the caller's original packet empty as in packetconcat.
pub fn vtfcallpack(a: Alloc, t: *const VtFcall) !Packet {
    var p = Packet.init(a);
    errdefer p.deinit();
    try p.append(&.{ @backingInt(t.msgtype), t.tag });
    switch (t.msgtype) {
        .Rerror => try vtputstring(&p, t.@"error"),
        .Tping, .Rping, .Tgoodbye, .Tsync, .Rsync => {},
        .Thello => {
            try vtputstring(&p, t.version);
            try vtputstring(&p, t.uid);
            const crypto = t.crypto orelse "";
            const codec = t.codec orelse "";
            try p.append(&.{ t.strength, @truncate(crypto.len) });
            try p.append(crypto);
            try p.append(&.{@truncate(codec.len)});
            try p.append(codec);
        },
        .Rhello => {
            try vtputstring(&p, t.sid);
            try p.append(&.{ t.rcrypto, t.rcodec });
        },
        .Tread => {
            try p.append(&t.score);
            try p.append(&.{ toDisk(t.blocktype), 0 });
            if (t.count < 65536)
                mem.writeInt(u16, (try p.trailer(2))[0..2], @intCast(t.count), .big)
            else
                mem.writeInt(u32, (try p.trailer(4))[0..4], t.count, .big);
        },
        .Rread, .Twrite => {
            if (t.msgtype == .Twrite) try p.append(&.{ toDisk(t.blocktype), 0, 0, 0 });
            try p.concat(t.data orelse return error.BadPacket);
        },
        .Rwrite => try p.append(&t.score),
        else => return error.UnknownPacketType,
    }
    return p;
}

/// Return the caller-owned bytes and a trailing NUL, retaining any embedded
/// NULs. Unlike Packet.getString, a valid two-byte prefix is consumed even
/// when the length exceeds the limit or the rest of the packet is short.
pub fn vtgetstring(p: *Packet, a: Alloc) ![:0]u8 {
    var buf: [2]u8 = undefined;
    try p.consume(&buf);
    const n = mem.readInt(u16, &buf, .big);
    if (n > 1024) return error.StringTooLong;
    const text = try a.allocSentinel(u8, n, 0);
    errdefer a.free(text);
    try p.consume(text);
    return text;
}

fn getText(p: *Packet, arena: Alloc) !Str {
    const text = vtgetstring(p, arena) catch |err| switch (err) {
        error.StringTooLong => return error.BadPacket,
        else => return err,
    };
    return mem.sliceTo(text, 0);
}

fn getList(p: *Packet, a: Alloc, n: u8) !?Str {
    if (n == 0) return null;
    const bytes = try a.alloc(u8, n);
    try p.consume(bytes);
    return bytes;
}

/// Consume one unframed packet. The returned call owns its decoded fields
/// until vtfcallclear. The source packet's allocator must outlive the call.
pub fn vtfcallunpack(p: *Packet) !VtFcall {
    var buf: [4]u8 = undefined;
    try p.consume(buf[0..2]);
    var t = VtFcall{
        .msgtype = @fromBackingInt(@intCast(buf[0])),
        .tag = buf[1],
        .storage = std.heap.ArenaAllocator.init(p.allocator),
    };
    errdefer vtfcallclear(&t);
    const a = t.storage.?.allocator();
    switch (t.msgtype) {
        .Rerror => t.@"error" = try getText(p, a),
        .Tping, .Rping, .Tgoodbye, .Tsync, .Rsync => {},
        .Thello => {
            t.version = try getText(p, a);
            t.uid = try getText(p, a);
            try p.consume(buf[0..2]);
            t.strength = buf[0];
            t.crypto = try getList(p, a, buf[1]);
            try p.consume(buf[0..1]);
            t.codec = try getList(p, a, buf[0]);
        },
        .Rhello => {
            t.sid = try getText(p, a);
            try p.consume(buf[0..2]);
            t.rcrypto = buf[0];
            t.rcodec = buf[1];
        },
        .Tread => {
            try p.consume(&t.score);
            try p.consume(buf[0..2]);
            // C stores the disk conversion into a byte before testing its
            // complement, so unknown types survive as VtCorruptType (255).
            t.blocktype = fromDisk(buf[0]);
            if (p.len != 2 and p.len != 4) return error.BadPacket;
            const n = p.len;
            try p.consume(buf[0..n]);
            t.count = if (n == 2) mem.readInt(u16, buf[0..2], .big) else mem.readInt(u32, &buf, .big);
        },
        .Rread, .Twrite => {
            if (t.msgtype == .Twrite) {
                try p.consume(&buf);
                t.blocktype = fromDisk(buf[0]);
            }
            const payload = try a.create(Packet);
            payload.* = p.*;
            p.* = Packet.init(p.allocator);
            t.data = payload;
            t.owned_data = payload;
        },
        .Rwrite => try p.consume(&t.score),
        else => return error.UnknownPacketType,
    }
    if (p.len != 0) return error.BadPacket;
    return t;
}

pub fn vtfcallclear(t: *VtFcall) void {
    if (t.owned_data) |payload| payload.deinit();
    if (t.storage) |storage| storage.deinit();
    t.owned_data = null;
    t.storage = null;
    t.data = null;
    t.@"error" = null;
    t.version = null;
    t.uid = null;
    t.sid = null;
    t.crypto = null;
    t.codec = null;
    t.auth = null;
}

/// Install as %F alongside vtscorefmt (%V) and encodefmt (%H).
pub fn vtfcallfmt(f: *@import("format.zig").Fmt) !c_int {
    const arg = try f.nextArg();
    if (arg != .vtfcall) return error.InvalidArgument;
    const t = arg.vtfcall orelse {
        try f.fmtprint("<nil fcall>", &.{});
        return 0;
    };
    const Arg = @import("format.zig").Arg;
    const tag = Arg{ .uint = t.tag };
    switch (t.msgtype) {
        .Rerror => try f.fmtprint("Rerror tag %ud error %s", &.{ tag, .{ .str = t.@"error" } }),
        inline .Tping, .Rping, .Tgoodbye, .Rgoodbye, .Tsync, .Rsync => |kind| try f.fmtprint(@tagName(kind) ++ " tag %ud", &.{tag}),
        .Thello => {
            const ncrypto = Arg{ .int = VtFcall.length(t.crypto) };
            const ncodec = Arg{ .int = VtFcall.length(t.codec) };
            try f.fmtprint("Thello tag %ud vers %s uid %s strength %d crypto %d:%.*H codec %d:%.*H", &.{
                tag,
                .{ .str = t.version },
                .{ .str = t.uid },
                .{ .int = t.strength },
                ncrypto,
                ncrypto,
                .{ .str = t.crypto },
                ncodec,
                ncodec,
                .{ .str = t.codec },
            });
        },
        .Rhello => try f.fmtprint("Rhello tag %ud sid %s rcrypto %d rcodec %d", &.{
            tag, .{ .str = t.sid }, .{ .int = t.rcrypto }, .{ .int = t.rcodec },
        }),
        inline .Tauth0, .Rauth0, .Tauth1, .Rauth1 => |kind| try f.fmtprint(@tagName(kind) ++ " tag %ud auth %.*H", &.{
            tag, .{ .int = VtFcall.length(t.auth) }, .{ .str = t.auth },
        }),
        .Tread => try f.fmtprint("Tread tag %ud score %V blocktype %d count %d", &.{
            tag, .{ .score = &t.score }, .{ .int = t.blocktype }, .{ .uint = t.count },
        }),
        .Rread, .Twrite => {
            const data = t.data orelse return error.InvalidArgument;
            const n = Arg{ .uint = data.len };
            if (t.msgtype == .Rread)
                try f.fmtprint("Rread tag %ud count %d", &.{ tag, n })
            else
                try f.fmtprint("Twrite tag %ud blocktype %d count %d", &.{ tag, .{ .int = t.blocktype }, n });
        },
        .Rwrite => try f.fmtprint("Rwrite tag %ud score %V", &.{ tag, .{ .score = &t.score } }),
        else => {
            const code = @backingInt(t.msgtype);
            try f.fmtprint("%c%d tag %ud", &.{ .{ .int = "TR"[code & 1] }, .{ .int = code >> 1 }, tag });
        },
    }
    return 0;
}

pub fn score(bytes: Str) Score {
    var result: Score = undefined;
    std.crypto.hash.Sha1.hash(bytes, &result, .{});
    return result;
}

pub const ParsedScore = struct { prefix: ?Str, link: Score };

/// Reproduce vtparsescore's alphabet and byte truncation. The returned
/// prefix borrows the input, so the caller need not overwrite its colon.
pub fn vtparsescore(text: Str) !ParsedScore {
    const input = mem.sliceTo(text, 0);
    const parts = mem.cutScalar(u8, input, ':');
    const digits = if (parts) |pair| pair[1] else input;
    if (digits.len != 40) return error.InvalidScore;
    var link: Score = @splat(0);
    for (digits, 0..) |ch, i| {
        const value = switch (ch) {
            '0'...'9' => ch - '0',
            'a'...'z' => ch - 'a' + 10,
            'A'...'Z' => ch - 'A' + 10,
            else => return error.InvalidScore,
        };
        link[i / 2] |= if (i % 2 == 0) value << 4 else value;
    }
    return .{ .link = link, .prefix = if (parts) |pair| pair[0] else null };
}

pub const NilBlock = std.math.maxInt(u32);

pub fn vtlocaltoglobal(addr: u32) Score {
    var link: Score = @splat(0);
    mem.writeInt(u32, link[16..], addr, .big);
    return link;
}

pub fn vtglobaltolocal(link: Score) u32 {
    if (!mem.allEqual(u8, link[0..16], 0)) return NilBlock;
    return mem.readInt(u32, link[16..], .big);
}

/// Strict hexadecimal parsing for callers such as venti/readlist.
pub fn parse(text: Str) !Score {
    const hex = if (mem.cutScalar(u8, text, ':')) |parts| parts[1] else text;
    if (hex.len != 40) return error.InvalidScore;
    var s: Score = undefined;
    _ = std.fmt.hexToBytes(&s, hex) catch return error.InvalidScore;
    return s;
}

pub fn toDisk(kind: u8) u8 {
    return switch (kind) {
        data_type => 13,
        dir_type => 2,
        root_type => 1,
        1...7, 9...15 => (kind & 7) + 2,
        else => corrupt,
    };
}
pub fn fromDisk(n: u8) u8 {
    return switch (n) {
        1 => root_type,
        2 => dir_type,
        13 => data_type,
        3...9 => n + 6,
        else => corrupt,
    };
}

pub fn extend(kind: u8, buf: []u8, len: usize) void {
    std.debug.assert(len <= buf.len);
    var pos = len;
    if (kind & 7 != 0) {
        pos -= pos % 20;
        while (buf.len - pos >= 20) : (pos += 20) @memcpy(buf[pos..][0..20], &empty);
    }
    @memset(buf[pos..], 0);
}

pub fn truncate(kind: u8, buf: Str) Str {
    if (kind == root_type) return buf[0..@min(Root.size, buf.len)];
    if (kind & 7 == 0) return mem.trimEnd(u8, buf, "\x00");
    var n = buf.len - buf.len % 20;
    while (n >= 20 and mem.eql(u8, buf[n - 20 .. n], &empty)) n -= 20;
    return buf[0..n];
}

fn packSize(n: u32, big: bool) !u16 {
    if (!big) return @intCast(n);
    return vttobig(n);
}

pub fn vttobig(n: u32) !u16 {
    var count = n;
    var shift: u16 = 0;
    while (count >= 2048) : (shift += 1) {
        if (count & 1 != 0) return error.InvalidBlockSize;
        count >>= 1;
    }
    return @as(u16, @intCast(count)) << 5 | shift;
}

fn unpackSize(n: u16, big: bool) !u32 {
    if (!big) return n;
    const size = @as(u64, n >> 5) << @as(u5, @truncate(n));
    return std.math.cast(u32, size) orelse error.InvalidBlockSize;
}

pub const Root = struct {
    pub const size = 300;
    name: Str,
    kind: Str,
    link: Score,
    blocksize: u32,
    prev: Score = empty,

    pub fn pack(r: Root) ![size]u8 {
        if (r.blocksize < 256) return error.InvalidBlockSize;
        const big = r.blocksize >= 65536;
        var b: [size]u8 = @splat(0);
        mem.writeInt(u16, b[0..2], if (big) 0x8002 else 2, .big);
        const n = @min(r.name.len, 127);
        const k = @min(r.kind.len, 127);
        @memcpy(b[2..][0..n], r.name[0..n]);
        @memcpy(b[130..][0..k], r.kind[0..k]);
        @memcpy(b[258..278], &r.link);
        mem.writeInt(u16, b[278..280], try packSize(r.blocksize, big), .big);
        @memcpy(b[280..300], &r.prev);
        return b;
    }

    /// The name and type borrow the supplied root block.
    pub fn unpack(b: Str) !Root {
        if (b.len != size) return error.InvalidRootLength;
        const version = mem.readInt(u16, b[0..2], .big);
        if (version & 0x7fff != 2) return error.UnknownVersion;
        const blocksize = try unpackSize(mem.readInt(u16, b[278..280], .big), version & 0x8000 != 0);
        if (blocksize < 256) return error.InvalidBlockSize;
        return .{ .name = mem.sliceTo(b[2..129], 0), .kind = mem.sliceTo(b[130..257], 0), .link = b[258..278].*, .blocksize = blocksize, .prev = b[280..300].* };
    }
};

pub const Entry = struct {
    pub const encoded_size = 40;
    pub const active = 1;
    pub const local = 32;
    pub const noarchive = 128;
    gen: u32 = 0,
    psize: u32,
    dsize: u32,
    kind: u8,
    flags: u8 = active,
    size: u48 = 0,
    link: Score = empty,

    fn validate(e: Entry) !void {
        if (e.flags & Entry.active == 0 or e.kind >= root_type) return error.InvalidEntry;
        if (e.dsize < 256 or e.psize < 256) return error.InvalidBlockSize;
        const depth = e.kind & 7;
        var capacity: u64 = e.dsize;
        for (0..depth) |_| capacity *|= e.psize / 20;
        if (capacity < e.size) return error.InvalidEntry;
    }

    pub fn pack(e: Entry) ![encoded_size]u8 {
        if (e.kind >= root_type) return error.InvalidType;
        const big = e.psize >= 65536 or e.dsize >= 65536;
        var b: [encoded_size]u8 = @splat(0);
        mem.writeInt(u32, b[0..4], e.gen, .big);
        mem.writeInt(u16, b[4..6], try packSize(e.psize, big), .big);
        mem.writeInt(u16, b[6..8], try packSize(e.dsize, big), .big);
        b[8] = (e.flags & 0xa1) | ((e.kind & 7) << 2) | ((e.kind & 8) >> 2);
        if (big) b[8] |= 64;
        mem.writeInt(u48, b[14..20], e.size, .big);
        @memcpy(b[20..40], &e.link);
        return b;
    }

    pub fn unpack(b: Str) !Entry {
        if (b.len != encoded_size) return error.InvalidEntryLength;
        const big = b[8] & 64 != 0;
        var e = Entry{
            .gen = mem.readInt(u32, b[0..4], .big),
            .psize = try unpackSize(mem.readInt(u16, b[4..6], .big), big),
            .dsize = try unpackSize(mem.readInt(u16, b[6..8], .big), big),
            .kind = ((b[8] >> 2) & 7) | ((b[8] & 2) << 2),
            .flags = b[8] & 0xa1,
            .size = mem.readInt(u48, b[14..20], .big),
            .link = b[20..40].*,
        };
        if (e.flags & active != 0) {
            // Older vac archives omitted sizes for empty files.
            if (e.psize == 0 and e.dsize == 0 and mem.eql(u8, &e.link, &empty)) {
                e.psize = 4096;
                e.dsize = 4096;
            }
            if (e.psize < 256 or e.dsize < 256) return error.InvalidBlockSize;
        }
        return e;
    }
};

pub const vtrootpack = Root.pack;
pub const vtrootunpack = Root.unpack;

fn entryOffset(len: usize, index: usize) !usize {
    if (index >= len / Entry.encoded_size) return error.InvalidEntryLength;
    return index * Entry.encoded_size;
}

pub fn vtentrypack(entry: Entry, block: []u8, index: usize) !void {
    const offset = try entryOffset(block.len, index);
    block[offset..][0..Entry.encoded_size].* = try entry.pack();
}

pub fn vtentryunpack(block: Str, index: usize) !Entry {
    const offset = try entryOffset(block.len, index);
    return Entry.unpack(block[offset..][0..Entry.encoded_size]);
}

test "libventi entry and root records with large blocks" {
    const t = std.testing;
    const r = Root{ .name = "name", .kind = "vac", .blocksize = 131072, .link = empty };
    const root = try r.pack();
    var expected: [Root.size]u8 = @splat(0);
    @memcpy(expected[0..6], "\x80\x02name");
    @memcpy(expected[130..133], "vac");
    @memcpy(expected[258..278], &empty);
    @memcpy(expected[278..280], "\x80\x07");
    @memcpy(expected[280..300], &empty);
    try t.expectEqualSlices(u8, &expected, &root);
    try t.expectEqualDeep(r, try Root.unpack(&root));
    const e = Entry{ .gen = 1234, .kind = 13, .dsize = 65536, .psize = 8192, .size = 0x123456789abc };
    const entry = try e.pack();
    try t.expectEqualStrings("000004d280038006570000000000123456789abcda39a3ee5e6b4b0d3255bfef95601890afd80709", &std.fmt.bytesToHex(entry, .lower));
    try t.expectEqualDeep(e, try Entry.unpack(&entry));
    var invalid = e;
    invalid.dsize += 1;
    try t.expectError(error.InvalidBlockSize, invalid.pack());
    try t.expectError(error.InvalidRootLength, Root.unpack(root[0..299]));
}

test "scores, disk type conversion and zero extension" {
    const t = std.testing;
    try t.expectEqual(empty, score(""));
    try t.expectEqual(empty, try parse("vac:DA39A3EE5E6B4B0D3255BFEF95601890AFD80709"));
    try t.expectError(error.InvalidScore, parse("vac:1234"));
    for (0..17) |i| {
        const kind: u8 = @intCast(i);
        try t.expectEqual(toDisk(kind), toDisk(fromDisk(toDisk(kind))));
    }
    var buf: [65]u8 = undefined;
    @memcpy(buf[0..20], &score("abc"));
    extend(1, &buf, 20);
    try t.expectEqualSlices(u8, &empty, buf[20..40]);
    try t.expectEqual(20, truncate(1, &buf).len);
    @memcpy(buf[0..3], "abc");
    extend(data_type, &buf, 3);
    try t.expectEqualStrings("abc", truncate(data_type, &buf));
    const old = Entry{ .kind = data_type, .psize = 0, .dsize = 0 };
    try t.expectEqual(4096, (try Entry.unpack(&try old.pack())).psize);
}

const Io = std.Io;
pub const Version = enum { v02, v04 };

pub fn negotiate(in: *Io.Reader, out: *Io.Writer) !Version {
    return negotiateVersion(in, out, null);
}

fn negotiateVersion(in: *Io.Reader, out: *Io.Writer, conn: ?*const VtConn) !Version {
    const greeting = "venti-04:02-libventi\n";
    try out.writeAll(greeting);
    try out.flush();
    if (conn) |z| vtdebug(z, "version string out: %s", &.{.{ .str = greeting }});
    // vtreadversion reserves room for both the newline and a trailing NUL.
    const prefix = "venti-";
    var line: [1024]u8 = undefined;
    var n: usize = 0;
    while (n < line.len - 1) : (n += 1) {
        const c = try in.takeByte();
        if (c == '\n') break;
        if (c < ' ' or c > 0x7f or (n < prefix.len and prefix[n] != c)) return error.InvalidVersion;
        line[n] = c;
    } else return error.InvalidVersion;
    if (conn) |z| vtdebug(z, "version string in: %s", &.{.{ .str = line[0..n] }});
    if (n < prefix.len) return error.InvalidVersion;
    var versions = mem.tokenizeAny(u8, line[prefix.len..n], ":-");
    while (versions.next()) |v| {
        if (mem.eql(u8, v, "04")) return .v04;
        if (mem.eql(u8, v, "02")) return .v02;
    }
    return error.InvalidVersion;
}

pub fn putLength(out: *Io.Writer, version: Version, n: usize) !void {
    if (version == .v02) try out.writeInt(u16, std.math.cast(u16, n) orelse return error.PacketTooLarge, .big) else try out.writeInt(u32, std.math.cast(u32, n) orelse return error.PacketTooLarge, .big);
}
pub fn getLength(in: *Io.Reader, version: Version) !u32 {
    return if (version == .v02) try in.takeInt(u16, .big) else try in.takeInt(u32, .big);
}

/// Synchronous packet transport. The streams belong to the caller and must
/// outlive this connection. Keep the peer's identifier after clearing Thello.
pub const VtConn = struct {
    in: *Io.Reader,
    out: *Io.Writer,
    state: enum { alloc, connected, closed } = .alloc,
    version: Version = .v04,
    uid: [1024]u8 = undefined,
    uid_len: usize = 0,
    uid_set: bool = false,
    sid: [1024]u8 = undefined,
    sid_len: usize = 0,
    reason: [1024]u8 = undefined,
    reason_len: usize = 0,
    debug: bool = false,
    debug_writer: ?*Io.Writer = null,
    debug_registry: ?*const @import("format.zig").Registry = null,

    pub fn setUid(z: *VtConn, uid: ?Str) !void {
        const name = mem.sliceTo(uid orelse "", 0);
        if (name.len > z.uid.len) return error.StringTooLong;
        @memmove(z.uid[0..name.len], name);
        z.uid_len = name.len;
        z.uid_set = uid != null;
    }
};

pub fn vtconn(in: *Io.Reader, out: *Io.Writer) VtConn {
    return .{ .in = in, .out = out };
}

/// Detach from the borrowed transport while retaining the local identity.
pub fn vthangup(z: *VtConn) void {
    z.state = .closed;
}

pub fn vtreconn(z: *VtConn, in: *Io.Reader, out: *Io.Writer) void {
    z.in = in;
    z.out = out;
    z.state = .alloc;
    z.reason_len = 0;
    z.sid_len = 0;
}

/// As in libventi, debug output defaults to stderr and failures must not
/// interfere with the protocol. Alternate writers are flushed by the caller.
pub fn vtdebug(z: *const VtConn, pattern: Str, args: []const @import("format.zig").Arg) void {
    if (!z.debug) return;
    const fmt = @import("format.zig");
    var threaded: Io.Threaded = .init_single_threaded;
    var buf: [256]u8 = undefined;
    var file = fmt.fmtfdinit(threaded.io(), .stderr(), &buf);
    const out = z.debug_writer orelse &file.out;
    if (z.debug_registry) |reg| {
        reg.print(out, pattern, args) catch return;
    } else {
        fmt.fmtprint(out, pattern, args) catch return;
    }
    if (z.debug_writer == null) _ = fmt.fmtfdflush(&file) catch return;
}

pub fn vtversion(z: *VtConn) !void {
    if (z.state != .alloc) return error.BadSessionState;
    errdefer z.state = .closed;
    z.version = try negotiateVersion(z.in, z.out, z);
    z.state = .connected;
}

/// Send exactly one packet, consuming its fragments even on failure.
pub fn vtsend(z: *VtConn, p: *Packet) !void {
    defer p.trim(0, 0) catch unreachable;
    if (z.state != .connected) return error.NotConnected;
    errdefer z.state = .closed;
    try putLength(z.out, z.version, p.len);
    try p.writeTo(z.out);
    try z.out.flush();
}

/// Receive a single frame, limiting the amount allocated before reading data.
pub fn vtrecv(z: *VtConn, a: Alloc, max_packet: usize) !Packet {
    if (z.state != .connected) return error.NotConnected;
    errdefer z.state = .closed;
    var remaining = try getLength(z.in, z.version);
    if (remaining > max_packet or remaining > std.math.maxInt(c_int)) return error.PacketTooLarge;
    var p = Packet.init(a);
    errdefer p.deinit();
    while (remaining > 0) {
        const n = @min(remaining, 9 * 1024);
        try z.in.readSliceAll(try p.trailer(n));
        remaining -= n;
    }
    return p;
}

pub fn vtsrvhello(z: *VtConn, a: Alloc) !void {
    // Header, two counted strings, strength and two byte-counted lists.
    var wire = try vtrecv(z, a, 2 + 2 * (2 + 1024) + 1 + 2 * (1 + 255));
    defer wire.deinit();
    const n = wire.len;
    var call = try vtfcallunpack(&wire);
    defer vtfcallclear(&call);
    vtdebug(z, "venti: request %ud tag %ud, %ud bytes\n", &.{ .{ .uint = @backingInt(call.msgtype) }, .{ .uint = call.tag }, .{ .uint = n - 2 } });
    if (call.msgtype != .Thello or call.tag != 0) return error.InvalidHello;
    if (!mem.eql(u8, call.version.?, if (z.version == .v02) "02" else "04")) return error.InvalidVersion;
    try z.setUid(call.uid);
    var reply = try vtfcallpack(a, &.{ .msgtype = .Rhello, .sid = "anonymous" });
    defer reply.deinit();
    try vtsend(z, &reply);
}

/// One request on a synchronous server connection. vtrespond consumes both
/// calls. Call deinit when abandoning a request without sending a reply.
pub const VtReq = struct {
    tx: VtFcall,
    rx: VtFcall,
    conn: ?*VtConn,
    allocator: Alloc,

    pub fn deinit(r: *VtReq) void {
        vtfcallclear(&r.tx);
        vtfcallclear(&r.rx);
        r.conn = null;
    }

    pub fn fail(r: *VtReq, text: Str) !void {
        r.rx.msgtype = .Rerror;
        r.rx.@"error" = text[0..@min(text.len, 1024)];
        try vtrespond(r);
    }
};

/// Like libventi's connproc, discard malformed calls at frame boundaries
/// and do not deliver Tgoodbye to the service.
pub fn vtgetreq(z: *VtConn, a: Alloc, max_packet: usize) !?VtReq {
    if (z.state != .connected) return error.NotConnected;
    while (true) {
        _ = z.in.peekByte() catch |err| {
            vthangup(z);
            if (err == error.EndOfStream) return null;
            return err;
        };
        var frame = try vtrecv(z, a, max_packet);
        defer frame.deinit();
        const n = frame.len;
        var tx = vtfcallunpack(&frame) catch |err| switch (err) {
            error.BadPacketSize, error.BadPacket, error.UnknownPacketType => continue,
            else => return err,
        };
        vtdebug(z, "venti: request %ud tag %ud, %ud bytes\n", &.{ .{ .uint = @backingInt(tx.msgtype) }, .{ .uint = tx.tag }, .{ .uint = n - 2 } });
        if (tx.msgtype == .Tgoodbye) {
            vtfcallclear(&tx);
            vthangup(z);
            return null;
        }
        return .{
            .tx = tx,
            .rx = .{ .msgtype = @fromBackingInt(0), .tag = tx.tag },
            .conn = z,
            .allocator = a,
        };
    }
}

pub fn vtrespond(r: *VtReq) !void {
    const conn = r.conn orelse return error.AlreadyResponded;
    defer r.deinit();
    if (r.rx.tag != r.tx.tag) return error.InvalidTag;
    if (r.rx.msgtype != .Rerror and @backingInt(r.rx.msgtype) != @backingInt(r.tx.msgtype) + 1)
        return error.InvalidReply;
    var frame = try vtfcallpack(r.allocator, &r.rx);
    defer frame.deinit();
    try vtsend(conn, &frame);
}

/// Single-outstanding RPCs always receive the first free tag (zero).
/// Replace the header rather than writing into shared packet fragments.
pub fn vtrpc(z: *VtConn, a: Alloc, p: *Packet, max_reply: usize) !Packet {
    defer p.trim(0, 0) catch unreachable;
    var scratch: [2]u8 = undefined;
    const header = try p.peek(0, &scratch);
    if (header.ptr == &scratch) return error.SplitHeader;
    if (header[1] != 0) {
        const kind = header[0];
        try p.trim(2, p.len - 2);
        try p.prefix(&.{ kind, 0 });
    }
    try vtsend(z, p);
    while (true) {
        var response = try vtrecv(z, a, max_reply);
        if (response.len < 2) {
            response.deinit();
            continue;
        }
        errdefer response.deinit();
        const reply = try response.peek(0, &scratch);
        if (reply[1] != 0) return error.InvalidTag;
        return response;
    }
}

fn fcallrpc(z: *VtConn, a: Alloc, request: VtFcall, limit: usize) !VtFcall {
    var tx = try vtfcallpack(a, &request);
    defer tx.deinit();
    // Always allow room for a maximum-length Rerror.
    var rx = try vtrpc(z, a, &tx, @max(limit, 2 + 2 + 1024));
    defer rx.deinit();
    var reply = try vtfcallunpack(&rx);
    errdefer vtfcallclear(&reply);
    if (reply.msgtype == .Rerror) {
        const reason = reply.@"error".?;
        @memcpy(z.reason[0..reason.len], reason);
        z.reason_len = reason.len;
        return error.Remote;
    }
    if (@backingInt(reply.msgtype) != @backingInt(request.msgtype) + 1) return error.InvalidReply;
    return reply;
}

pub fn vthello(z: *VtConn, a: Alloc) !void {
    var reply = try fcallrpc(z, a, .{
        .msgtype = .Thello,
        .version = if (z.version == .v02) "02" else "04",
        .uid = if (z.uid_set) z.uid[0..z.uid_len] else "anonymous",
    }, 2 + 2 + 1024 + 2);
    defer vtfcallclear(&reply);
    const sid = reply.sid.?;
    @memcpy(z.sid[0..sid.len], sid);
    z.sid_len = sid.len;
}

pub fn vtconnect(z: *VtConn, a: Alloc) !void {
    try vtversion(z);
    try vthello(z, a);
}

/// Return an owned packet. The empty score needs neither a connection nor
/// a representable protocol count, even on a version 02 connection.
pub fn vtreadpacket(z: ?*VtConn, a: Alloc, link: Score, kind: u8, limit: usize) !Packet {
    if (mem.eql(u8, &link, &empty)) return Packet.init(a);
    const conn = z orelse return error.NotConnected;
    if (conn.version == .v02 and limit >= 65536) return error.PacketTooLarge;
    const count = std.math.cast(u32, limit) orelse return error.PacketTooLarge;
    var reply = try fcallrpc(conn, a, .{ .msgtype = .Tread, .score = link, .blocktype = kind, .count = count }, limit +| 2);
    defer vtfcallclear(&reply);
    const data = reply.data.?;
    if (data.len > limit) return error.InvalidReply;
    if (!mem.eql(u8, &link, &data.score())) return error.ScoreMismatch;
    // Transfer the segments before the packet descriptor's arena is freed.
    reply.owned_data = null;
    return data.*;
}

pub fn vtread(z: ?*VtConn, a: Alloc, link: Score, kind: u8, buf: []u8) !usize {
    var data = try vtreadpacket(z, a, link, kind, buf.len);
    defer data.deinit();
    try data.copy(0, buf[0..data.len]);
    return data.len;
}

/// As in libventi, the request takes the fragments. The packet descriptor
/// remains valid and empty even if the server rejects the write.
pub fn vtwritepacket(z: ?*VtConn, kind: u8, data: *Packet) !Score {
    if (data.len == 0) return empty;
    const conn = z orelse {
        try data.trim(0, 0);
        return error.NotConnected;
    };
    const want = data.score();
    var reply = try fcallrpc(conn, data.allocator, .{ .msgtype = .Twrite, .blocktype = kind, .data = data }, 2 + want.len);
    defer vtfcallclear(&reply);
    if (!mem.eql(u8, &want, &reply.score)) return error.ScoreMismatch;
    return want;
}

pub fn vtwrite(z: ?*VtConn, a: Alloc, kind: u8, bytes: Str) !Score {
    var data = try Packet.borrow(a, bytes);
    defer data.deinit();
    return vtwritepacket(z, kind, &data);
}

pub fn vtping(z: *VtConn, a: Alloc) !void {
    var reply = try fcallrpc(z, a, .{ .msgtype = .Tping }, 2);
    vtfcallclear(&reply);
}

pub fn vtsync(z: *VtConn, a: Alloc) !void {
    var reply = try fcallrpc(z, a, .{ .msgtype = .Tsync }, 2);
    vtfcallclear(&reply);
}

/// Venti has no Rgoodbye. A peer closing its stream is the expected reply.
pub fn vtgoodbye(z: *VtConn, a: Alloc) void {
    var reply = fcallrpc(z, a, .{ .msgtype = .Tgoodbye }, 2) catch return;
    vtfcallclear(&reply);
}

/// One outstanding request per connection. Reads fill a caller-supplied
/// buffer, and writes verify the score returned by the storage service.
pub const Client = struct {
    in: *Io.Reader,
    out: *Io.Writer,
    version: Version = .v04,
    tag: u8 = 0,
    debug: bool = false,
    reason: [1024]u8 = undefined,
    reason_len: usize = 0,

    pub fn connect(c: *Client) !void {
        c.version = try negotiate(c.in, c.out);
        const version: Str = if (c.version == .v04) "04" else "02";
        try c.start(4, 18);
        try c.out.writeAll("\x00\x02");
        try c.out.writeAll(version);
        try c.out.writeAll("\x00\x09anonymous\x00\x00\x00");
        const n = try c.reply(4);
        if (n < 4 or n > 1028) return error.InvalidHello;
        const len = try c.in.takeInt(u16, .big);
        if (len != n - 4) return error.InvalidHello;
        try c.in.discardAll(len);
        // vthello accepts the server selection bytes without interpreting them.
        try c.in.discardAll(2);
    }
    fn start(c: *Client, kind: u8, n: usize) !void {
        if (c.debug) std.debug.print("venti: send {d} tag {d}, {d} bytes\n", .{ kind, c.tag, n });
        try putLength(c.out, c.version, n + 2);
        try c.out.writeAll(&.{ kind, c.tag });
    }
    fn reply(c: *Client, kind: u8) !u32 {
        try c.out.flush();
        const n = try getLength(c.in, c.version);
        if (n < 2) return error.InvalidReply;
        const op = try c.in.takeByte();
        if (try c.in.takeByte() != c.tag) return error.InvalidTag;
        if (c.debug) std.debug.print("venti: recv {d} tag {d}, {d} bytes\n", .{ op, c.tag, n - 2 });
        c.tag +%= 1;
        if (op == 1) {
            if (n < 4 or n > 1028 or try c.in.takeInt(u16, .big) != n - 4) return error.InvalidReply;
            c.reason_len = n - 4;
            try c.in.readSliceAll(c.reason[0..c.reason_len]);
            return error.Remote;
        }
        if (op != kind + 1) return error.InvalidReply;
        return n - 2;
    }
    fn simple(c: *Client, kind: u8) !void {
        try c.start(kind, 0);
        if (try c.reply(kind) != 0) return error.InvalidReply;
    }
    pub fn ping(c: *Client) !void {
        try c.simple(2);
    }
    pub fn sync(c: *Client) !void {
        try c.simple(16);
    }
    fn readLength(c: *Client, link: Score, kind: u8, capacity: usize) !usize {
        if (kind > root_type) return error.InvalidType;
        if (mem.eql(u8, &empty, &link)) return 0;
        const count = std.math.cast(u32, capacity) orelse return error.PacketTooLarge;
        if (c.version == .v02 and count > 65535) return error.PacketTooLarge;
        try c.start(12, if (count >= 65536) 26 else 24);
        try c.out.writeAll(&link);
        try c.out.writeAll(&.{ toDisk(kind), 0 });
        if (count >= 65536) try c.out.writeInt(u32, count, .big) else try c.out.writeInt(u16, @intCast(count), .big);
        const n = try c.reply(12);
        if (n > capacity) return error.InvalidReply;
        return n;
    }
    fn readData(c: *Client, link: Score, buf: []u8) !void {
        try c.in.readSliceAll(buf);
        if (!mem.eql(u8, &score(buf), &link)) return error.ScoreMismatch;
    }
    pub fn read(c: *Client, link: Score, kind: u8, buf: []u8) !Str {
        const n = try c.readLength(link, kind, buf.len);
        try c.readData(link, buf[0..n]);
        return buf[0..n];
    }
    /// Allocate just the returned bytes, up to the caller's limit.
    pub fn readPacket(c: *Client, a: Alloc, link: Score, kind: u8, limit: usize) !Packet {
        const n = try c.readLength(link, kind, limit);
        var packet = Packet.init(a);
        errdefer packet.deinit();
        const data = packet.trailer(n) catch |err| {
            try c.in.discardAll(n);
            return err;
        };
        try c.readData(link, data);
        return packet;
    }
    fn beginWrite(c: *Client, kind: u8, len: usize) !void {
        if (kind > root_type) return error.InvalidType;
        if (len == 0) return;
        if (len > std.math.maxInt(u32) - 6) return error.PacketTooLarge;
        try c.start(14, 4 + len);
        try c.out.writeAll(&.{ toDisk(kind), 0, 0, 0 });
    }
    fn writeReply(c: *Client, want: Score) !Score {
        if (try c.reply(14) != 20) return error.InvalidReply;
        var link: Score = undefined;
        try c.in.readSliceAll(&link);
        if (!mem.eql(u8, &want, &link)) return error.ScoreMismatch;
        return link;
    }
    pub fn write(c: *Client, kind: u8, buf: Str) !Score {
        try c.beginWrite(kind, buf.len);
        if (buf.len == 0) return empty;
        try c.out.writeAll(buf);
        return c.writeReply(score(buf));
    }
    /// Send all segments directly. The caller retains ownership.
    pub fn writePacket(c: *Client, kind: u8, packet: *const Packet) !Score {
        try c.beginWrite(kind, packet.len);
        if (packet.len == 0) return empty;
        try packet.writeTo(c.out);
        return c.writeReply(packet.score());
    }
};

pub const Session = struct {
    stream: Io.net.Stream,
    rb: [8192]u8,
    wb: [8192]u8,
    reader: Io.net.Stream.Reader,
    writer: Io.net.Stream.Writer,
    client: Client,

    /// Keep the Session at a stable address until close.
    pub fn connect(s: *Session, io: Io, host: Str) !void {
        s.stream = try @import("client.zig").dialService(io, host, "venti");
        errdefer s.stream.close(io);
        s.reader = s.stream.reader(io, &s.rb);
        s.writer = s.stream.writer(io, &s.wb);
        s.client = .{ .in = &s.reader.interface, .out = &s.writer.interface };
        try s.client.connect();
    }
    pub fn close(s: *Session, io: Io) void {
        s.stream.close(io);
    }
};

test "version 02 packets, remote error and score validation" {
    const t = std.testing;
    const frames = "venti-02-fixture\n" ++
        "\x00\x06\x05\x00\x00\x00\x00\x00" ++
        "\x00\x02\x03\x01" ++
        "\x00\x07\x01\x02\x00\x03bad" ++
        "\x00\x05\x0d\x03abc" ++
        "\x00\x05\x0d\x04xyz";
    var in = Io.Reader.fixed(frames);
    var bytes: [512]u8 = undefined;
    var out = Io.Writer.fixed(&bytes);
    var c = Client{ .in = &in, .out = &out };
    try c.connect();
    try c.ping();
    var buf: [512]u8 = undefined;
    const link = score("abc");
    try t.expectError(error.Remote, c.read(link, 0, &buf));
    try t.expectEqualStrings("bad", c.reason[0..c.reason_len]);
    try t.expectEqualStrings("abc", try c.read(link, 0, &buf));
    try t.expectError(error.ScoreMismatch, c.read(link, 0, &buf));
    try t.expect(mem.startsWith(u8, out.buffered(), "venti-04:02-libventi\n\x00\x14\x04\x00\x00\x0202\x00\x09anonymous\x00\x00\x00\x00\x02\x02\x01"));
}

test "version 04 write and sync requests" {
    const t = std.testing;
    var replies: [32]u8 = undefined;
    @memcpy(replies[0..6], "\x00\x00\x00\x16\x0f\x00");
    @memcpy(replies[6..26], &score("data"));
    @memcpy(replies[26..32], "\x00\x00\x00\x02\x11\x01");
    var in = Io.Reader.fixed(&replies);
    var bytes: [32]u8 = undefined;
    var out = Io.Writer.fixed(&bytes);
    var c = Client{ .in = &in, .out = &out };
    try t.expectEqual(score("data"), try c.write(data_type, "data"));
    try c.sync();
    try t.expectEqualStrings("\x00\x00\x00\x0a\x0e\x00\x0d\x00\x00\x00data\x00\x00\x00\x02\x10\x01", out.buffered());
}

const Alloc = mem.Allocator;

/// A snapshot described by one VtEntry. Cache the last block at
/// each depth so adjacent reads reuse the path through the pointer tree.
pub const File = struct {
    client: *Client,
    entry: Entry,
    blocks: []u8,
    cached: [8]?Score = @splat(null),

    pub fn open(a: Alloc, c: *Client, e: Entry, max_block: u32) !File {
        try e.validate();
        if (e.dsize > max_block or e.psize > max_block) return error.InvalidBlockSize;
        const depth = e.kind & 7;
        const total: u64 = @as(u64, e.psize) * depth + e.dsize;
        return .{ .client = c, .entry = e, .blocks = try a.alloc(u8, std.math.cast(usize, total) orelse return error.FileTooBig) };
    }

    pub fn close(f: *File, a: Alloc) void {
        a.free(f.blocks);
    }

    fn load(f: *File, depth: u8, link: Score) !Str {
        const e = f.entry;
        const pos = if (depth == 0) 0 else @as(usize, e.psize) * (depth - 1) + e.dsize;
        const buf = f.blocks[pos..][0..if (depth == 0) e.dsize else e.psize];
        if (f.cached[depth]) |prev| if (mem.eql(u8, &prev, &link)) return buf;
        f.cached[depth] = null;
        const kind = (e.kind & dir_type) | depth;
        const bytes = try f.client.read(link, kind, buf);
        if (depth != 0 and bytes.len % 20 != 0) return error.InvalidPointer;
        extend(kind, buf, bytes.len);
        f.cached[depth] = link;
        return buf;
    }

    pub fn blockScore(f: *File, index: u64) !Score {
        var indices: [8]usize = undefined;
        var n = index;
        var depth = f.entry.kind & 7;
        const fanout = f.entry.psize / 20;
        for (0..depth) |i| {
            indices[i] = @intCast(n % fanout);
            n /= fanout;
        }
        if (n != 0) return error.InvalidEntry;
        var link = f.entry.link;
        while (depth != 0) : (depth -= 1) {
            const ptr = try f.load(depth, link);
            link = ptr[indices[depth - 1] * 20 ..][0..20].*;
        }
        return link;
    }

    fn block(f: *File, index: u64) !Str {
        return f.load(0, try f.blockScore(index));
    }

    pub fn readAt(f: *File, offset: u64, buf: []u8) !usize {
        const count = @min(buf.len, f.entry.size -| offset);
        var copied: usize = 0;
        while (copied < count)
            copied += try vtfileread(f, buf[copied..count], @intCast(offset + copied));
        return copied;
    }

    pub fn copy(f: *File, out: *Io.Writer) !void {
        var pos: u64 = 0;
        while (pos < f.entry.size) {
            const data = try f.block(pos / f.entry.dsize);
            const n = @min(data.len, f.entry.size - pos);
            try out.writeAll(data[0..n]);
            pos += n;
        }
    }

    /// Directory slots never straddle blocks. Up to 39 padding bytes at the
    /// end of each block are excluded from the slot count.
    pub fn dirSize(f: *const File) !u32 {
        if (f.entry.kind & dir_type == 0) return error.NotDirectory;
        return std.math.cast(u32, f.slotCount()) orelse error.FileTooBig;
    }

    fn slotCount(f: *const File) u64 {
        const e = f.entry;
        return (e.size / e.dsize) * (e.dsize / Entry.encoded_size) + (e.size % e.dsize) / Entry.encoded_size;
    }

    fn dirOffset(f: *const File, index: u32) u64 {
        const bs = f.entry.dsize;
        const per = bs / Entry.encoded_size;
        return @as(u64, index / per) * bs + index % per * Entry.encoded_size;
    }

    fn slot(f: *File, index: u32) !Entry {
        var buf: [Entry.encoded_size]u8 = undefined;
        if (try f.readAt(f.dirOffset(index), &buf) != buf.len) return error.BadIndex;
        return Entry.unpack(&buf);
    }

    /// A generation mismatch indicates a stale reference to a reused slot.
    pub fn child(f: *File, index: u32, gen: u32) !Entry {
        if (index >= try f.dirSize()) return error.BadIndex;
        const e = try f.slot(index);
        if (e.flags & Entry.active == 0 or e.gen != gen) return error.BadIndex;
        return e;
    }

    pub const Insert = struct { directory: Entry, index: u32, gen: u32 };

    /// Store a new child in the first available slot. Slots whose
    /// generations would wrap are permanently retired.
    pub fn insert(f: *File, a: Alloc, value: Entry) !Insert {
        const count = try f.dirSize();
        try value.validate();
        var index: u32 = 0;
        var e = value;
        e.gen = 0;
        while (index < count) : (index += 1) {
            const old = try f.slot(index);
            if (old.flags & Entry.active != 0 or old.gen == std.math.maxInt(u32)) continue;
            e.gen = old.gen;
            break;
        }
        if (index == std.math.maxInt(u32)) return error.FileTooBig;
        const size: u48 = @intCast(@max(f.dirOffset(index + 1), f.entry.size));
        const dir = try Edit.apply(a, f, size, f.dirOffset(index), &try e.pack());
        return .{ .directory = dir, .index = index, .gen = e.gen };
    }

    /// Replace a live entry without changing its generation or base type.
    pub fn replace(f: *File, a: Alloc, index: u32, value: Entry) !Entry {
        const old = try f.child(index, value.gen);
        try value.validate();
        if ((old.kind ^ value.kind) & dir_type != 0) return error.InvalidType;
        return f.writeAt(a, f.dirOffset(index), &try value.pack());
    }

    pub fn remove(f: *File, a: Alloc, index: u32, gen: u32) !Entry {
        _ = try f.child(index, gen);
        const retired = Entry{ .flags = 0, .kind = 0, .gen = gen +| 1, .psize = 0, .dsize = 0 };
        return f.writeAt(a, f.dirOffset(index), &try retired.pack());
    }

    /// Return a new entry, preserving this snapshot. Gaps are zero-filled.
    /// Call Client.sync before publishing the result on a queued server.
    pub fn writeAt(f: *File, a: Alloc, offset: u64, data: Str) !Entry {
        if (data.len == 0) return f.entry;
        const end = std.math.cast(u48, offset +| data.len) orelse return error.FileTooBig;
        return Edit.apply(a, f, @max(end, f.entry.size), offset, data);
    }

    /// Return a new truncated or zero-extended entry, retaining earlier blocks.
    pub fn resize(f: *File, a: Alloc, size: u64) !Entry {
        if (size == f.entry.size) return f.entry;
        return Edit.apply(a, f, std.math.cast(u48, size) orelse return error.FileTooBig, 0, "");
    }
};

pub const vtfileopenroot = File.open;
pub const vtfileclose = File.close;

pub fn vtfilecreateroot(a: Alloc, client: *Client, psize: u32, dsize: u32, kind: u8, max_block: u32) !File {
    return File.open(a, client, .{ .psize = psize, .dsize = dsize, .kind = kind }, max_block);
}

/// file.c's vtfilekill leaves an empty entry alone, but resets the type
/// of any nonempty entry to data, including directories.
pub fn vtfiletruncate(f: *File) void {
    if (f.entry.size == 0) return;
    f.entry.flags &= ~@as(u8, Entry.local);
    f.entry.kind = data_type;
    f.entry.size = 0;
    f.entry.link = empty;
    f.cached = @splat(null);
}

/// Install the resized snapshot after all writes and cache growth succeed.
/// Use the allocator passed to vtfileopenroot or vtfilecreateroot.
pub fn vtfilesetsize(f: *File, a: Alloc, size: u64) !void {
    if (size == 0) return vtfiletruncate(f);
    if (size > (@as(u64, 1) << 31) * f.entry.dsize) return error.FileTooBig;
    if (size == f.entry.size) return;
    var e = try f.resize(a, size);
    // growdepth sets the local flag when it adds pointer blocks, even
    // for an entirely sparse tree. Shrinking retains it until truncation.
    if ((e.kind & 7) > (f.entry.kind & 7)) e.flags |= Entry.local;
    const need = @as(u64, e.psize) * (e.kind & 7) + e.dsize;
    if (need > f.blocks.len)
        f.blocks = try a.realloc(f.blocks, std.math.cast(usize, need) orelse return error.FileTooBig);
    f.entry = e;
    f.cached = @splat(null);
}

pub fn vtfilesetdirsize(f: *File, a: Alloc, count: u32) !void {
    return vtfilesetsize(f, a, f.dirOffset(count));
}

pub fn vtfilegetentry(f: *const File) Entry {
    return f.entry;
}

pub fn vtfilegetsize(f: *const File) u64 {
    return f.entry.size;
}

/// The C helper computes slots for any file, including data files.
pub fn vtfilegetdirsize(f: *const File) u32 {
    return @truncate(f.slotCount());
}

/// Direct entries return their only score regardless of the block number.
/// Indirect entries return the empty score outside their current depth, up
/// to the seven-level address limit imposed by libventi's mkindices.
pub fn vtfileblockscore(f: *File, index: u32) !Score {
    if (index == NilBlock) return error.InvalidBlock;
    if (f.entry.kind & 7 == 0) return f.entry.link;
    return f.blockScore(index) catch |err| switch (err) {
        error.InvalidEntry => {
            var n = index;
            for (0..7) |_| n /= f.entry.psize / 20;
            if (n != 0) return error.InvalidBlock;
            return empty;
        },
        else => return err,
    };
}

/// A libventi read stops at the first data block boundary. File.readAt
/// combines these fragments for callers that need a multi-block read.
pub fn vtfileread(f: *File, buf: []u8, offset: i64) !usize {
    if (buf.len == 0) return 0;
    const pos = std.math.cast(u64, offset) orelse return error.InvalidOffset;
    if (pos >= f.entry.size) return 0;
    const data = try f.block(pos / f.entry.dsize);
    const start: usize = @intCast(pos % f.entry.dsize);
    const n = @min(buf.len, f.entry.size - pos, data.len - start);
    @memcpy(buf[0..n], data[start..][0..n]);
    return n;
}

// Copy only paths touched by a write or by a partial EOF block. A missing
// subtree represents a hole, so growing across many levels costs one
// buffer per level, even for a sparse file.
const Edit = struct {
    source: *File,
    size: u48,
    offset: u64,
    bytes: Str,
    span: [8]u64 = undefined,
    scratch: []u8 = undefined,

    fn apply(a: Alloc, f: *File, size: u48, offset: u64, bytes: Str) !Entry {
        var x = Edit{ .source = f, .size = size, .offset = offset, .bytes = bytes };
        var result = f.entry;
        result.kind &= dir_type;
        result.size = size;
        if (size == 0) {
            result.link = empty;
            return result;
        }
        var depth: u8 = 0;
        x.span[0] = result.dsize;
        while (x.span[depth] < size) {
            if (depth == 7) return error.FileTooBig;
            x.span[depth + 1] = x.span[depth] *| (result.psize / 20);
            depth += 1;
        }
        result.kind |= depth;
        // When shrinking, bypass levels no longer needed in the new tree.
        var old_depth = f.entry.kind & 7;
        while (old_depth > depth) : (old_depth -= 1) {
            result.link = (try f.load(old_depth, result.link))[0..20].*;
        }
        const need = @as(u64, depth) * result.psize + result.dsize;
        x.scratch = try a.alloc(u8, std.math.cast(usize, need) orelse return error.FileTooBig);
        defer a.free(x.scratch);
        result.link = try x.update(depth, 0, result.link);
        return result;
    }

    fn update(x: *Edit, depth: u8, pos: u64, prior: Score) anyerror!Score {
        const f = x.source;
        const e = f.entry;
        const end = pos +| x.span[depth];
        const lo = @max(pos, x.offset);
        const hi = @min(end, x.offset + x.bytes.len);
        if (lo >= hi) {
            if (pos >= e.size or mem.eql(u8, &prior, &empty)) return empty;
            if (depth <= (e.kind & 7) and (e.size == x.size or end <= @min(e.size, x.size))) return prior;
        }
        const kind = (e.kind & dir_type) | depth;
        if (depth == 0) {
            const block = x.scratch[0..e.dsize];
            const old: usize = @intCast(@min(e.dsize, e.size -| pos));
            if (old != 0 and !(lo == pos and hi >= pos + old)) {
                @memcpy(block[0..old], (try f.load(0, prior))[0..old]);
            }
            @memset(block[old..], 0);
            if (lo < hi) {
                const dst: usize = @intCast(lo - pos);
                const src: usize = @intCast(lo - x.offset);
                const n: usize = @intCast(hi - lo);
                @memcpy(block[dst..][0..n], x.bytes[src..][0..n]);
            }
            const n: usize = @intCast(@min(x.size - pos, block.len));
            return f.client.write(kind, truncate(kind, block[0..n]));
        }
        const start = @as(usize, depth - 1) * e.psize + e.dsize;
        const ptrs = x.scratch[start..][0..e.psize];
        if (pos >= e.size or depth > (e.kind & 7)) {
            extend(kind, ptrs, 0);
            if (pos == 0 and e.size != 0) @memcpy(ptrs[0..20], &prior);
        } else @memcpy(ptrs, try f.load(depth, prior));
        var child = pos;
        var i: usize = 0;
        while (child < x.size and i + 20 <= ptrs.len) : (i += 20) {
            const slot = ptrs[i..][0..20];
            slot.* = try x.update(depth - 1, child, slot.*);
            child +|= x.span[depth - 1];
        }
        return f.client.write(kind, truncate(kind, ptrs[0..i]));
    }
};

const Tree = struct {
    client: *Client,
    base: u8,
    levels: [8][]u8,
    used: [8]usize = @splat(0),
    highest: u8 = 0,

    fn push(t: *Tree, i: u8, link: Score) anyerror!void {
        if (i > 7) return error.FileTooBig;
        if (t.used[i] + 20 > t.levels[i].len) try t.flush(i);
        t.highest = @max(t.highest, i);
        @memcpy(t.levels[i][t.used[i]..][0..20], &link);
        t.used[i] += 20;
    }

    fn flush(t: *Tree, i: u8) !void {
        if (i >= 7) return error.FileTooBig;
        const kind = t.base + i + 1;
        const link = try t.client.write(kind, truncate(kind, t.levels[i][0..t.used[i]]));
        try t.push(i + 1, link);
        t.used[i] = 0;
    }
};

/// Incrementally build a Venti entry from data or directory block scores.
/// The caller can reuse scores from a previous snapshot without fetching
/// the underlying blocks. Only the last block may be short.
pub const FileBuilder = struct {
    tree: Tree,
    entry: Entry,
    levels: []u8,

    pub fn init(a: Alloc, c: *Client, base: u8, psize: u32, dsize: u32) !FileBuilder {
        if (base != data_type and base != dir_type) return error.InvalidType;
        if (psize < 256 or dsize < 256) return error.InvalidBlockSize;
        const entry = Entry{ .kind = base, .psize = psize, .dsize = dsize };
        _ = try entry.pack();
        const levels = try a.alloc(u8, try std.math.mul(usize, psize, 8));
        var tree = Tree{ .client = c, .base = base, .levels = undefined };
        for (&tree.levels, 0..) |*level, i| level.* = levels[i * psize ..][0..psize];
        return .{ .entry = entry, .tree = tree, .levels = levels };
    }

    pub fn deinit(b: *FileBuilder, a: Alloc) void {
        a.free(b.levels);
    }

    pub fn append(b: *FileBuilder, link: Score, n: usize) !void {
        if (n == 0 or n > b.entry.dsize or b.entry.size % b.entry.dsize != 0) return error.InvalidBlockSize;
        b.entry.size = try std.math.add(u48, b.entry.size, @intCast(n));
        try b.tree.push(0, link);
    }

    pub fn finish(b: *FileBuilder) !Entry {
        var e = b.entry;
        const tree = &b.tree;
        if (e.size == 0) return e;
        for (0..8) |i| {
            if (i == tree.highest and tree.used[i] == 20) {
                e.link = tree.levels[i][0..20].*;
                e.kind += @intCast(i);
                if (e.size != e.dsize) e.flags |= Entry.local;
                return e;
            }
            try tree.flush(@intCast(i));
        }
        return error.FileTooBig;
    }
};

/// Write data or directory blocks with pointer blocks built incrementally.
/// Memory use is bounded by the tree depth, independent of the file length.
pub fn writeFile(a: Alloc, c: *Client, in: *Io.Reader, base: u8, psize: u32, dsize: u32) !Entry {
    var b = try FileBuilder.init(a, c, base, psize, dsize);
    defer b.deinit(a);
    const buf = try a.alloc(u8, dsize);
    defer a.free(buf);
    while (true) {
        const n = try in.readSliceShort(buf);
        if (n == 0) break;
        try b.append(try c.write(base, truncate(base, buf[0..n])), n);
        if (n < dsize) break;
    }
    return b.finish();
}

test "Venti file resize grows the read cache and truncates a live directory" {
    const t = std.testing;
    var in = Io.Reader.fixed("");
    var out = Io.Writer.fixed(&.{});
    var client = Client{ .in = &in, .out = &out };
    var f = try vtfilecreateroot(t.allocator, &client, 256, 256, dir_type, 256);
    defer vtfileclose(&f, t.allocator);
    vtfiletruncate(&f);
    try t.expectEqual(dir_type, f.entry.kind);
    try vtfilesetdirsize(&f, t.allocator, 73);
    try t.expectEqual(Entry.active | Entry.local, f.entry.flags);
    try t.expectEqual(3112, vtfilegetsize(&f));
    try t.expectEqual(73, vtfilegetdirsize(&f));
    try t.expectEqual(dir_type + 2, f.entry.kind);
    var buf: [40]u8 = undefined;
    try t.expectEqual(40, try vtfileread(&f, &buf, 3072));
    try t.expect(mem.allEqual(u8, &buf, 0));
    const before = f.entry;
    try t.expectError(error.FileTooBig, vtfilesetsize(&f, t.allocator, (1 << 39) + 1));
    try t.expectEqualDeep(before, f.entry);
    try vtfilesetdirsize(&f, t.allocator, 6);
    try t.expectEqual(256, f.entry.size);
    try t.expectEqual(dir_type, f.entry.kind);
    f.entry.gen = 91;
    try t.expectEqual(Entry.active | Entry.local, f.entry.flags);
    f.entry.flags |= Entry.noarchive;
    f.entry.link[0] = 1;
    try vtfilesetsize(&f, t.allocator, 0);
    try t.expectEqualDeep(Entry{ .psize = 256, .dsize = 256, .kind = data_type, .gen = 91, .flags = Entry.active | Entry.noarchive }, f.entry);
}

test "sparse multi-level Venti file reads span leaf boundaries without RPC" {
    const t = std.testing;
    var in = Io.Reader.fixed("");
    var out = Io.Writer.fixed(&.{});
    var client = Client{ .in = &in, .out = &out };
    var f = try File.open(t.allocator, &client, .{ .dsize = 512, .psize = 512, .kind = 2, .size = 20000 }, 512);
    defer f.close(t.allocator);
    var buf: [1024]u8 = undefined;
    try t.expectEqual(1024, try f.readAt(509, &buf));
    try t.expect(mem.allEqual(u8, &buf, 0));
    try t.expectEqual(8, try f.readAt(19992, &buf));
    try t.expectEqual(0, try f.readAt(20000, &buf));
}

test "writing an all-zero file past the first pointer block stores no payload" {
    const t = std.testing;
    var in = Io.Reader.fixed("");
    var out = Io.Writer.fixed(&.{});
    var client = Client{ .in = &in, .out = &out };
    const bytes: [13 * 256]u8 = @splat(0);
    var input = Io.Reader.fixed(&bytes);
    const e = try writeFile(t.allocator, &client, &input, data_type, 256, 256);
    try t.expectEqual(2, e.kind);
    try t.expectEqual(bytes.len, e.size);
    try t.expectEqual(empty, e.link);
}

test "libventi sparse resize and writes cross pointer levels without payloads" {
    const t = std.testing;
    var in = Io.Reader.fixed("");
    var out = Io.Writer.fixed(&.{});
    var client = Client{ .in = &in, .out = &out };
    var f = try File.open(t.allocator, &client, .{ .dsize = 256, .psize = 256, .kind = dir_type, .gen = 7 }, 256);
    defer f.close(t.allocator);
    const bytes: [3]u8 = @splat(0);
    const expanded = try f.writeAt(t.allocator, 256 * 12 * 12, &bytes);
    try t.expectEqual(dir_type + 3, expanded.kind);
    try t.expectEqual(7, expanded.gen);
    try t.expectEqual(empty, expanded.link);
    try t.expectEqual(0, f.entry.size);
    var g = try File.open(t.allocator, &client, expanded, 256);
    defer g.close(t.allocator);
    try t.expectEqual(dir_type, (try g.resize(t.allocator, 1)).kind);
    try t.expectEqual(f.entry, try g.resize(t.allocator, 0));
    try t.expectError(error.FileTooBig, f.resize(t.allocator, std.math.maxInt(u48)));
    try t.expectError(error.FileTooBig, f.writeAt(t.allocator, std.math.maxInt(u48), &bytes));
}

test "segmented packet I/O matches contiguous client frames in 02 and 04" {
    const t = std.testing;
    const link = score("payload");
    var packet = Packet.init(t.allocator);
    defer packet.deinit();
    try packet.append("pay");
    try packet.append("load");
    var buffer: [65536]u8 = undefined;
    for ([_]Version{ .v02, .v04 }) |version| {
        const limit: usize = if (version == .v02) 65535 else 65536;
        var replies: [64]u8 = undefined;
        var response = Io.Writer.fixed(&replies);
        try putLength(&response, version, 22);
        try response.writeAll("\x0f\x00");
        try response.writeAll(&link);
        try putLength(&response, version, 9);
        try response.writeAll("\x0d\x01payload");
        var raw = Io.Reader.fixed(response.buffered());
        var segmented = Io.Reader.fixed(response.buffered());
        var dst1: [64]u8 = undefined;
        var dst2: [64]u8 = undefined;
        var out1 = Io.Writer.fixed(&dst1);
        var out2 = Io.Writer.fixed(&dst2);
        var a = Client{ .in = &raw, .out = &out1, .version = version };
        var b = Client{ .in = &segmented, .out = &out2, .version = version };
        var zero = try b.readPacket(t.allocator, empty, data_type, limit);
        defer zero.deinit();
        try t.expectEqual(empty, try b.writePacket(data_type, &zero));
        try t.expectEqual(0, out2.buffered().len);
        try t.expectEqual(try a.write(data_type, "payload"), try b.writePacket(data_type, &packet));
        const expected = try a.read(link, data_type, buffer[0..limit]);
        var got = try b.readPacket(t.allocator, link, data_type, limit);
        defer got.deinit();
        try t.expectEqual(expected.len, got.allocated());
        try t.expectEqual(.eq, packet.compare(&got));
        try t.expectEqualSlices(u8, out1.buffered(), out2.buffered());
    }
}

test "packet read allocation and score failures preserve the next frame" {
    const t = std.testing;
    var in = Io.Reader.fixed("\x00\x05\x0d\x00abc\x00\x05\x0d\x01xyz\x00\x02\x03\x02");
    var bytes: [128]u8 = undefined;
    var out = Io.Writer.fixed(&bytes);
    var c = Client{ .in = &in, .out = &out, .version = .v02 };
    const link = score("abc");
    try t.expectError(error.PacketTooLarge, c.readPacket(t.allocator, link, 0, 65536));
    try t.expectError(error.OutOfMemory, c.readPacket(std.testing.failing_allocator, link, 0, 3));
    try t.expectError(error.ScoreMismatch, c.readPacket(t.allocator, link, 0, 3));
    try c.ping();
}

test "Venti RPC diagnostics preserve binary lengths and reject missing packets" {
    const fmt = @import("format.zig");
    var reg: fmt.Registry = .{};
    try reg.installHandler('F', vtfcallfmt);
    try reg.fmtinstall('H', fmt.encodefmt);
    var buf: [128]u8 = undefined;
    var call = VtFcall{ .msgtype = .Tauth1, .tag = 255, .auth = "\x00\x0a\xff" };
    const args = [_]fmt.Arg{.{ .vtfcall = &call }};
    const n = try reg.printBounded(&buf, "%4.2F", &args);
    try std.testing.expectEqualStrings("Tauth1 tag 255 auth 000AFF", buf[0..n]);
    call.msgtype = .Twrite;
    try std.testing.expectError(error.InvalidArgument, reg.printBounded(&buf, "%F", &args));
    try std.testing.expectError(error.InvalidArgument, reg.printBounded(&buf, "%F", &.{.{ .int = 1 }}));
}

test "Venti RPC fields and packet transfers survive allocation failures" {
    const exercise = struct {
        fn run(a: Alloc) !void {
            const t = std.testing;
            var hello = try vtfcallpack(a, &.{
                .msgtype = .Thello,
                .version = "04\x00ignored",
                .uid = "guest",
                .crypto = "\x00\x01",
                .codec = "",
            });
            defer hello.deinit();
            var decoded = try vtfcallunpack(&hello);
            defer vtfcallclear(&decoded);
            try t.expectEqualStrings("04", decoded.version.?);
            try t.expectEqualStrings("guest", decoded.uid.?);
            try t.expectEqualStrings("\x00\x01", decoded.crypto.?);
            try t.expect(decoded.codec == null);
            try t.expectEqual(0, hello.len);

            var data = Packet.init(a);
            defer data.deinit();
            try data.append("first");
            try data.append("second");
            var wire = try vtfcallpack(a, &.{ .msgtype = .Twrite, .data = &data });
            defer wire.deinit();
            try t.expectEqual(0, data.len);
            var call = try vtfcallunpack(&wire);
            defer vtfcallclear(&call);
            try t.expectEqual(0, wire.len);
            var body: [11]u8 = undefined;
            try call.data.?.copy(0, &body);
            try t.expectEqualStrings("firstsecond", &body);
            var repacked = try vtfcallpack(a, &call);
            defer repacked.deinit();
            try t.expectEqual(0, call.data.?.len);
            vtfcallclear(&call);
            try t.expect(call.data == null);
            try repacked.copy(6, &body);
            try t.expectEqualStrings("firstsecond", &body);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, exercise.run, .{});
}

test "Venti RPC bad lengths leave unconsumed bytes in place" {
    const t = std.testing;
    var p = Packet.init(t.allocator);
    defer p.deinit();
    try p.append("\x01\x00\x04\x01left");
    try t.expectError(error.BadPacket, vtfcallunpack(&p));
    try t.expectEqual(4, p.len);
    try t.expectError(error.NullString, vtfcallpack(t.allocator, &.{ .msgtype = .Rerror }));
    try t.expectError(error.UnknownPacketType, vtfcallpack(t.allocator, &.{ .msgtype = .Rgoodbye }));
}

test "Venti transport negotiates once, retains the hello UID and closes on a bad frame" {
    const t = std.testing;
    var in = Io.Reader.fixed("venti-02\n" ++
        "\x00\x0f\x04\x00\x00\x0202\x00\x04user\x01\x00\x00" ++
        "\x00\x03abc\x00\x05short");
    var bytes: [128]u8 = undefined;
    var out = Io.Writer.fixed(&bytes);
    var conn = vtconn(&in, &out);
    try t.expectError(error.NotConnected, vtrecv(&conn, t.allocator, 8));
    try vtversion(&conn);
    try t.expectError(error.BadSessionState, vtversion(&conn));
    try vtsrvhello(&conn, t.allocator);
    try t.expectEqualStrings("user", conn.uid[0..conn.uid_len]);
    var data = try vtrecv(&conn, t.allocator, 3);
    defer data.deinit();
    try vtsend(&conn, &data);
    try t.expectEqual(0, data.len);
    try t.expectEqualStrings("venti-04:02-libventi\n\x00\x0f\x05\x00\x00\x09anonymous\x00\x00\x00\x03abc", out.buffered());
    try t.expectError(error.PacketTooLarge, vtrecv(&conn, t.allocator, 4));
    try data.append("discard");
    try t.expectError(error.NotConnected, vtsend(&conn, &data));
    try t.expectEqual(0, data.len);
}

test "Venti transport discards oversize 02 sends and incomplete 04 receives" {
    const t = std.testing;
    var in = Io.Reader.fixed("venti-02-test\nventi-04-test\n\x00\x01\x00\x01short");
    var bytes: [128]u8 = undefined;
    var out = Io.Writer.fixed(&bytes);
    var conn = vtconn(&in, &out);
    try vtversion(&conn);
    var p = Packet.init(t.allocator);
    defer p.deinit();
    @memset(try p.trailer(65536), 1);
    try t.expectError(error.PacketTooLarge, vtsend(&conn, &p));
    try t.expectEqual(0, p.len);
    try t.expect(conn.state == .closed);
    conn = vtconn(&in, &out);
    try vtversion(&conn);
    try t.expectError(error.EndOfStream, vtrecv(&conn, t.allocator, 65537));
    try t.expect(conn.state == .closed);
}

test "Venti client reconnect preserves user and clears remote errors" {
    const t = std.testing;
    var first = Io.Reader.fixed("venti-02\n\x00\x08\x01\x00\x00\x04oops");
    var second = Io.Reader.fixed("venti-04\n\x00\x00\x00\x09\x05\x00\x00\x03sid\x03\x04");
    var bytes: [256]u8 = undefined;
    var out = Io.Writer.fixed(&bytes);
    var conn = vtconn(&first, &out);
    try conn.setUid("user");
    try t.expectError(error.Remote, vtconnect(&conn, t.allocator));
    try t.expectEqualStrings("oops", conn.reason[0..conn.reason_len]);
    vthangup(&conn);
    try t.expectError(error.NotConnected, vtping(&conn, t.allocator));
    vtreconn(&conn, &second, &out);
    try vtconnect(&conn, t.allocator);
    try t.expectEqual(0, conn.reason_len);
    try t.expectEqualStrings("sid", conn.sid[0..conn.sid_len]);
    try t.expect(mem.endsWith(u8, out.buffered(), "\x00\x00\x00\x0f\x04\x00\x00\x0204\x00\x04user\x00\x00\x00"));
    vtgoodbye(&conn, t.allocator);
    try t.expect(conn.state == .closed);
}

test "Venti client rewrites only its own request tag and skips short replies" {
    const t = std.testing;
    var in = Io.Reader.fixed("venti-02\n\x00\x01x\x00\x02\x03\x00\x00\x02\x03\x01");
    var bytes: [128]u8 = undefined;
    var out = Io.Writer.fixed(&bytes);
    var conn = vtconn(&in, &out);
    try vtversion(&conn);
    var request = try vtfcallpack(t.allocator, &.{ .msgtype = .Tping, .tag = 32 });
    defer request.deinit();
    var copy = try request.dup(0, 2);
    defer copy.deinit();
    var result = try vtrpc(&conn, t.allocator, &request, 2);
    defer result.deinit();
    try t.expectEqual(0, request.len);
    try t.expectEqual(2, result.len);
    var buf: [2]u8 = undefined;
    try t.expectEqualStrings("\x02\x20", try copy.peek(0, &buf));
    try t.expect(mem.endsWith(u8, out.buffered(), "\x00\x02\x02\x00"));
    try t.expectError(error.InvalidTag, vtping(&conn, t.allocator));
    try request.append("\x02");
    try request.append("\x00");
    try t.expectError(error.SplitHeader, vtrpc(&conn, t.allocator, &request, 2));
    try t.expectEqual(0, request.len);
}

test "Venti block packet transfers release all fragments on allocation failure" {
    const exercise = struct {
        fn run(a: Alloc) !void {
            const t = std.testing;
            const link = score("abc");
            var response: [64]u8 = undefined;
            var wire = Io.Writer.fixed(&response);
            try wire.writeAll("venti-02\n\x00\x16\x0f\x00");
            try wire.writeAll(&link);
            try wire.writeAll("\x00\x05\x0d\x00abc");
            var in = Io.Reader.fixed(wire.buffered());
            var buf: [128]u8 = undefined;
            var out = Io.Writer.fixed(&buf);
            var conn = vtconn(&in, &out);
            try vtversion(&conn);
            try t.expectEqual(link, try vtwrite(&conn, a, data_type, "abc"));
            var reply = try vtreadpacket(&conn, a, link, data_type, 3);
            defer reply.deinit();
            vthangup(&conn);
            var data: [3]u8 = undefined;
            try reply.consume(&data);
            try t.expectEqualStrings("abc", &data);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, exercise.run, .{});
}

test "Venti block transfers avoid empty requests and preserve buffers on rejected replies" {
    const t = std.testing;
    var data: [3]u8 = undefined;
    try t.expectEqual(empty, try vtwrite(null, t.allocator, data_type, ""));
    try t.expectEqual(0, try vtread(null, t.allocator, empty, data_type, &data));
    var in = Io.Reader.fixed("venti-02\n\x00\x08\x01\x00\x00\x04oops" ++
        "\x00\x05\x0d\x00xyz\x00\x06\x0d\x00abcd");
    var wire: [128]u8 = undefined;
    var out = Io.Writer.fixed(&wire);
    var conn = vtconn(&in, &out);
    try vtversion(&conn);
    var packet = Packet.init(t.allocator);
    defer packet.deinit();
    try packet.append("abc");
    try t.expectError(error.Remote, vtwritepacket(&conn, data_type, &packet));
    try t.expectEqual(0, packet.len);
    try t.expectEqualStrings("oops", conn.reason[0..conn.reason_len]);
    @memset(&data, '!');
    try t.expectError(error.ScoreMismatch, vtread(&conn, t.allocator, score("abc"), data_type, &data));
    try t.expectError(error.InvalidReply, vtread(&conn, t.allocator, score("abc"), data_type, &data));
    try t.expectEqualStrings("!!!", &data);
}

test "Venti server validates reply tags and types and consumes malformed packets" {
    const t = std.testing;
    var in = Io.Reader.fixed("venti-02\n" ++
        "\x00\x03\x02\x01x\x00\x02\x02\x02" ++
        "\x00\x07\x0e\x03\x0d\x00\x00\x00x" ++
        "\x00\x02\x10\x04\x00\x02\x06\x05\x00\x02\x02\x06");
    var bytes: [128]u8 = undefined;
    var out = Io.Writer.fixed(&bytes);
    var conn = vtconn(&in, &out);
    try vtversion(&conn);
    var ping = (try vtgetreq(&conn, t.allocator, 32)).?;
    try t.expectEqual(2, ping.rx.tag);
    ping.rx.tag = 1;
    ping.rx.msgtype = .Rping;
    try t.expectError(error.InvalidTag, vtrespond(&ping));
    try t.expectError(error.AlreadyResponded, vtrespond(&ping));
    var write = (try vtgetreq(&conn, t.allocator, 32)).?;
    write.rx.msgtype = .Rsync;
    try t.expectError(error.InvalidReply, vtrespond(&write));
    try t.expect(write.tx.data == null);
    var sync = (try vtgetreq(&conn, t.allocator, 32)).?;
    try sync.fail("closed");
    try t.expectEqualStrings("venti-04:02-libventi\n\x00\x0a\x01\x04\x00\x06closed", out.buffered());
    try t.expect(try vtgetreq(&conn, t.allocator, 32) == null);
    try t.expect(conn.state == .closed);
    try t.expectEqual(4, in.bufferedLen());
}

test "Venti named scores preserve libventi byte truncation and strict readlist parsing" {
    const t = std.testing;
    const digits = "zGzGzGzGzGzGzGzGzGzGzGzGzGzGzGzGzGzGzGzG";
    try t.expectError(error.InvalidScore, parse(digits));
    const result = try vtparsescore("file:" ++ digits);
    try t.expectEqualStrings("file", result.prefix.?);
    try t.expectEqual(@as(Score, @splat(0x30)), result.link);
    try t.expect((try vtparsescore(digits)).prefix == null);
    try t.expectEqualStrings("", (try vtparsescore(":" ++ digits)).prefix.?);
    try t.expectError(error.InvalidScore, vtparsescore("vac:file:" ++ digits));
    try t.expectEqual(NilBlock, vtglobaltolocal(empty));
    try t.expectEqual(0x81234567, vtglobaltolocal(vtlocaltoglobal(0x81234567)));
}

test "Venti indexed entry operations reject short blocks before writing" {
    const t = std.testing;
    var block: [79]u8 = @splat(0xaa);
    const value = Entry{ .kind = data_type, .psize = 4096, .dsize = 4096 };
    try t.expectError(error.InvalidEntryLength, vtentrypack(value, &block, 1));
    try t.expectError(error.InvalidEntryLength, vtentryunpack(&block, std.math.maxInt(usize)));
    try t.expect(mem.allEqual(u8, &block, 0xaa));
    try vtentrypack(value, &block, 0);
    try t.expectEqualDeep(value, try vtentryunpack(&block, 0));
    try t.expect(mem.allEqual(u8, block[40..], 0xaa));
}

test "Venti time conversion consumes only signed timestamps and honors long flags" {
    const t = std.testing;
    const fmt = @import("format.zig");
    const Fixed = struct {
        fn convert(f: *fmt.Fmt) !c_int {
            return formatTime(f, t.io, "", .{ .nanoseconds = 951827696987654321 });
        }
    };
    var reg: fmt.Registry = .{};
    try reg.installHandler('T', Fixed.convert);
    var buf: [256]u8 = undefined;
    const n = try reg.printBounded(&buf, "%32.2T %lT %+T %+llT %d", &.{
        .{ .int = -1 }, .{ .int = 0 }, .{ .int = 42 },
    });
    try t.expectEqualStrings("2000/0229 12:34:56 2000/0229 12:34:56.987 1969/1231 23:59:59 1970/0101 00:00:00.000 42", buf[0..n]);
    try t.expectError(error.InvalidArgument, reg.printBounded(&buf, "%+T", &.{.{ .str = "bad" }}));
    try reg.installHandler('T', vttimefmt);
    try t.expectEqual(22, try reg.printBounded(&buf, "%lT", &.{}));
}

test "Venti packet strings preserve counted data and consume the length on errors" {
    const t = std.testing;
    var p = Packet.init(t.allocator);
    defer p.deinit();
    try t.expectError(error.NullString, vtputstring(&p, null));
    const long: [1025]u8 = @splat('a');
    try t.expectError(error.StringTooLong, vtputstring(&p, &long));
    try t.expectEqual(0, p.len);
    try vtputstring(&p, "abc\x00ignored");
    try p.putString("a\x00c");
    const first = try vtgetstring(&p, t.allocator);
    defer t.allocator.free(first);
    try t.expectEqualStrings("abc", first);
    const second = try vtgetstring(&p, t.allocator);
    defer t.allocator.free(second);
    try t.expectEqualStrings("a\x00c", second);
    try t.expectEqual(0, second[second.len]);
    try p.append("\x04");
    try t.expectError(error.BadPacketSize, vtgetstring(&p, t.allocator));
    try t.expectEqual(1, p.len);
    try p.append("\x01\x00\x03ab");
    try t.expectError(error.StringTooLong, vtgetstring(&p, t.allocator));
    try t.expectEqual(4, p.len);
    try t.expectError(error.BadPacketSize, vtgetstring(&p, t.allocator));
    try t.expectEqual(2, p.len);
    try p.prefix("\x00\x02");
    try t.expectError(error.OutOfMemory, vtgetstring(&p, .failing));
    try t.expectEqual(2, p.len);
}

test "Venti debug diagnostics follow version exchange and do not disrupt transport" {
    const t = std.testing;
    var in = Io.Reader.fixed("venti-02-peer\n");
    var bytes: [128]u8 = undefined;
    var out = Io.Writer.fixed(&bytes);
    var trace: [128]u8 = undefined;
    var debug = Io.Writer.fixed(&trace);
    var conn = vtconn(&in, &out);
    conn.debug_writer = &debug;
    vtdebug(&conn, "silent", &.{});
    try t.expectEqual(0, debug.buffered().len);
    var reg: @import("format.zig").Registry = .{};
    try reg.installHandler('V', vtscorefmt);
    conn.debug_registry = &reg;
    conn.debug = true;
    try vtversion(&conn);
    vtdebug(&conn, " %V", &.{.{ .score = null }});
    try t.expectEqualStrings("version string out: venti-04:02-libventi\nversion string in: venti-02-peer *", debug.buffered());
    try t.expectEqualStrings("venti-04:02-libventi\n", out.buffered());
    debug = Io.Writer.fixed(&.{});
    in = Io.Reader.fixed("venti-04\n");
    vtreconn(&conn, &in, &out);
    try vtversion(&conn);
    try t.expectEqual(Version.v04, conn.version);
}

test "Venti snapshot reads stop at block boundaries and report sparse addresses" {
    const t = std.testing;
    var in = Io.Reader.fixed("");
    var out = Io.Writer.fixed(&.{});
    var client = Client{ .in = &in, .out = &out };
    const entry = Entry{ .kind = dir_type + 1, .size = 519, .psize = 256, .dsize = 256 };
    var f = try vtfileopenroot(t.allocator, &client, entry, 256);
    defer vtfileclose(&f, t.allocator);
    try t.expectEqualDeep(entry, vtfilegetentry(&f));
    try t.expectEqual(519, vtfilegetsize(&f));
    try t.expectEqual(12, vtfilegetdirsize(&f));
    var buf: [32]u8 = @splat(1);
    try t.expectEqual(0, try vtfileread(&f, buf[0..0], -1));
    try t.expectError(error.InvalidOffset, vtfileread(&f, &buf, -1));
    try t.expectEqual(2, try vtfileread(&f, &buf, 254));
    try t.expectEqual(1, buf[2]);
    try t.expectEqual(32, try f.readAt(254, &buf));
    try t.expect(mem.allEqual(u8, &buf, 0));
    try t.expectEqual(7, try vtfileread(&f, &buf, 512));
    try t.expectEqual(0, try vtfileread(&f, &buf, 519));
    try t.expectEqual(empty, try vtfileblockscore(&f, 12));
    try t.expectError(error.InvalidBlock, vtfileblockscore(&f, 35831808));
    try t.expectError(error.InvalidBlock, vtfileblockscore(&f, NilBlock));
}
