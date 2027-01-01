// System resolver backend used by plan9port's libndb/sysdnsquery.c.
const std = @import("std");
const ndb = @import("ndb.zig");
const ip = @import("ip.zig");
const Alloc = std.mem.Allocator;
const Str = []const u8;
const max_dns = 4096;

pub const Type = enum(u16) {
    ip = 1,
    ns,
    md,
    mf,
    cname,
    soa,
    mb,
    mg,
    mr,
    null,
    ptr = 12,
    hinfo,
    minfo,
    mx,
    txt,
    rp,
    sig = 24,
    key,
    aaaa = 28,
    cert = 37,
    ixfr = 251,
    axfr,
    all = 255,
    _,
};

extern "c" fn res_search(name: [*:0]const u8, class: c_int, kind: c_int, answer: [*]u8, size: c_int) c_int;

fn systemSearch(name: [:0]const u8, kind: Type, answer: *[max_dns]u8) !c_int {
    switch (@import("builtin").os.tag) {
        .windows => return @import("ndbdnswin.zig").search(name, kind, answer),
        .openbsd, .freebsd, .netbsd, .dragonfly, .linux, .macos => return res_search(name.ptr, 1, @backingInt(kind), answer, answer.len),
        else => return error.ResolverUnavailable,
    }
}

fn reverseName(a: Alloc, value: Str) ![:0]const u8 {
    const name = value[0..@min(value.len, 127)];
    if (std.mem.indexOf(u8, name, "in-addr.arpa") != null or std.mem.indexOf(u8, name, "IN-ADDR.ARPA") != null)
        return a.dupeSentinel(u8, name, 0);
    var result: std.ArrayList(u8) = .empty;
    var labels = std.mem.splitBackwardsScalar(u8, name, '.');
    while (labels.next()) |label| {
        try result.appendSlice(a, label);
        try result.append(a, '.');
    }
    try result.appendSlice(a, "in-addr.arpa");
    return result.toOwnedSliceSentinel(a, 0);
}

/// The system backend ignores the network mount path. Use an arena for
/// the returned tuples and the strings expanded from the DNS packet.
pub fn dnsquery(a: Alloc, network: ?Str, value: Str, kind: Str) !?ndb.Entry {
    _ = network;
    return query(a, value, kind, systemSearch);
}

fn query(a: Alloc, value: Str, kind: Str, comptime search: anytype) !?ndb.Entry {
    if (std.mem.eql(u8, value, "::") or std.mem.eql(u8, value, "0.0.0.0")) return null;
    const rr = std.meta.stringToEnum(Type, kind) orelse return error.UnknownDnsType;
    const name = if (rr == .ptr) try reverseName(a, value) else try a.dupeSentinel(u8, value, 0);
    var answer: [max_dns]u8 = undefined;
    const n = try search(name, rr, &answer);
    if (n < 0) return null;
    if (n >= max_dns) return error.TooMuchDnsInformation;
    return unpack(a, answer[0..@intCast(n)]);
}

const Packet = struct {
    bytes: Str,
    pos: usize = 0,
    end: usize,
    arena: Alloc,
    fields: std.ArrayList(ndb.Tuple) = .empty,
    line: usize = 0,

    fn take(p: *Packet, n: usize) !Str {
        if (n > p.end - p.pos) return error.CorruptDnsPacket;
        defer p.pos += n;
        return p.bytes[p.pos..][0..n];
    }

    fn number(p: *Packet, comptime T: type) !T {
        const n = @sizeOf(T);
        return std.mem.readInt(T, (try p.take(n))[0..n], .big);
    }

    // Follow compressed labels without changing the caller's position
    // beyond the first pointer. Limit work even for cyclic references.
    fn name(p: *Packet, comptime limit: usize) !Str {
        var buf: [limit - 1]u8 = undefined;
        var out = std.Io.Writer.fixed(&buf);
        var cursor = p.pos;
        var end = p.end;
        var next_pos: ?usize = null;
        var remaining = p.bytes.len;
        while (remaining > 0) : (remaining -= 1) {
            if (cursor >= end) return error.CorruptDnsPacket;
            const len = p.bytes[cursor];
            cursor += 1;
            if (len == 0) {
                p.pos = next_pos orelse cursor;
                return p.arena.dupe(u8, std.mem.sliceTo(out.buffered(), 0));
            }
            if (len & 0xc0 == 0xc0) {
                if (cursor >= end) return error.CorruptDnsPacket;
                if (next_pos == null) next_pos = cursor + 1;
                cursor = (@as(usize, len & 63) << 8) | p.bytes[cursor];
                end = p.bytes.len;
                continue;
            }
            if (len > 63 or len > end - cursor) return error.CorruptDnsPacket;
            if (out.end != 0) out.writeByte('.') catch return error.CorruptDnsPacket;
            for (p.bytes[cursor..][0..len]) |ch| {
                // OpenBSD dn_expand quotes only the label separator
                // and the escape character, passing other bytes through.
                const openbsd = @import("builtin").os.tag == .openbsd;
                const special: Str = if (openbsd) ".\\" else "\".$();@\\";
                if (std.mem.indexOfScalar(u8, special, ch) != null)
                    out.writeByte('\\') catch return error.CorruptDnsPacket;
                if (!openbsd and (ch <= 32 or ch >= 127))
                    out.print("\\{d:0>3}", .{ch}) catch return error.CorruptDnsPacket
                else
                    out.writeByte(ch) catch return error.CorruptDnsPacket;
            }
            cursor += len;
        }
        return error.CorruptDnsPacket;
    }

    fn append(p: *Packet, attr: Str, value: Str) !void {
        try p.fields.append(p.arena, .{ .attr = attr, .value = value, .line = p.line });
    }

    fn decode(p: *Packet, comptime format: Str, comptime attrs: []const Str) !void {
        inline for (format, attrs) |c, attr| {
            const value = switch (c) {
                'C' => try std.fmt.allocPrint(p.arena, "{d}", .{try p.number(u8)}),
                'S' => try std.fmt.allocPrint(p.arena, "{d}", .{try p.number(u16)}),
                'L' => try std.fmt.allocPrint(p.arena, "{d}", .{try p.number(i32)}),
                'N' => try p.name(ndb.Ndbvlen),
                'Y' => blk: {
                    const bytes = try p.take(try p.number(u8));
                    break :blk try p.arena.dupe(u8, std.mem.sliceTo(bytes[0..@min(bytes.len, ndb.Ndbvlen - 1)], 0));
                },
                else => unreachable,
            };
            try p.append(attr, value);
        }
    }

    fn record(p: *Packet) !void {
        const owner = try p.name(100);
        const kind: Type = @fromBackingInt(@intCast(try p.number(u16)));
        _ = try p.take(6); // class and TTL
        const len = try p.number(u16);
        if (len > p.end - p.pos) return error.CorruptDnsPacket;
        p.end = p.pos + len;
        try p.append(if (kind == .ptr) "ptr" else "dom", owner);
        switch (kind) {
            .ip, .aaaa => {
                // sysdnsquery forgot to copy AAAA data before formatting it.
                const addr: ip.Address = if (kind == .ip)
                    [_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 255, 255 } ++ (try p.take(4))[0..4].*
                else
                    (try p.take(16))[0..16].*;
                if (p.pos != p.end) return error.CorruptDnsPacket;
                var buf: [40]u8 = undefined;
                try p.append("ip", try p.arena.dupe(u8, ip.formatAddress(&buf, addr)));
            },
            .ns, .cname, .md, .mf, .mb, .mg, .mr, .ptr, .rp => try p.append(@tagName(kind), try p.name(ndb.Ndbvlen)),
            .hinfo => try p.decode("YY", &.{ "cpu", "os" }),
            .minfo => try p.decode("NN", &.{ "mbox", "mbox" }),
            .mx => try p.decode("SN", &.{ "pref", "mx" }),
            .txt => try p.decode("Y", &.{"txt"}),
            .soa => try p.decode("NNLLLLL", &.{ "ns", "mbox", "serial", "refresh", "retry", "expire", "ttl" }),
            .key => try p.decode("SCCY", &.{ "flags", "proto", "alg", "key" }),
            .sig => try p.decode("SCCLLLSNY", &.{ "type", "alg", "labels", "ttl", "exp", "incep", "tag", "signer", "sig" }),
            .cert => try p.decode("SSCY", &.{ "type", "tag", "alg", "cert" }),
            // The original resolver installs %I only, leaving %H unhandled.
            .null => {
                try p.append("null", "%H%");
                p.pos = p.end;
            },
            else => {},
        }
        // rrnext resumes at the end of the decoded fields. In particular,
        // TXT consumes one string and RP only the first name. Windows
        // delivers separate native records, so retain their boundaries.
        if (@import("builtin").os.tag == .windows) p.pos = p.end;
        p.end = p.bytes.len;
        p.line += 1;
    }
};

pub fn unpack(a: Alloc, bytes: Str) !?ndb.Entry {
    var p = Packet{ .bytes = bytes, .end = bytes.len, .arena = a };
    _ = try p.take(4);
    const questions = try p.number(u16);
    const answers = try p.number(u16);
    _ = try p.take(4);
    for (0..questions) |_| {
        _ = try p.name(100);
        _ = try p.take(4);
    }
    for (0..answers) |_| try p.record();
    if (p.fields.items.len == 0) return null;
    return .{ .fields = p.fields.items, .offset = 0 };
}

const question = "\x04test\x07invalid\x00\x00\x01\x00\x01";
const owner_ptr = "\xc0\x0c";
fn header(comptime n: u8) Str {
    return "\x00\x00\x00\x00\x00\x01\x00" ++ [_]u8{n} ++ "\x00\x00\x00\x00" ++ question;
}
fn rrData(comptime kind: Type, comptime data: Str) Str {
    return owner_ptr ++ [_]u8{ 0, @backingInt(kind), 0, 1, 0, 0, 0, 60, 0, data.len } ++ data;
}

test "dnsquery asks the local fixture for PTR and rejects empty addresses" {
    const t = std.testing;
    const fixture = struct {
        fn search(value: [:0]const u8, rr: Type, buf: *[max_dns]u8) !c_int {
            try t.expectEqualStrings("5.2.0.192.in-addr.arpa", value);
            try t.expectEqual(Type.ptr, rr);
            const packet = comptime header(1) ++ rrData(.ptr, owner_ptr);
            @memcpy(buf[0..packet.len], packet);
            return packet.len;
        }
    };
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]Str{ "192.0.2.5", "5.2.0.192.in-addr.arpa" }) |name| {
        const entry = (try query(a, name, "ptr", fixture.search)).?;
        try t.expectEqual(2, entry.fields.len);
        for (entry.fields) |field| {
            try t.expectEqualStrings("ptr", field.attr);
            try t.expectEqualStrings("test.invalid", field.value);
        }
    }
    try t.expectEqualStrings("2001:db8::7.in-addr.arpa", try reverseName(a, "2001:db8::7"));
    try t.expect(try query(a, "::", "ptr", fixture.search) == null);
    try t.expect(try query(a, "0.0.0.0", "ip", fixture.search) == null);
    try t.expectError(error.UnknownDnsType, query(a, "x", "bad", fixture.search));
}

test "compressed DNS replies preserve answer lines, signed SOA numbers and strings" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const packet = comptime header(5) ++
        rrData(.ip, "\xc0\x00\x02\x01") ++
        rrData(.mx, "\x00\x0a" ++ owner_ptr) ++
        rrData(.txt, "\x03abc") ++
        rrData(.hinfo, "\x02pc\x03bsd") ++
        rrData(.soa, owner_ptr ++ owner_ptr ++ "\xff\xff\xff\xff\x00\x00\x00\x02\x00\x00\x00\x03\x00\x00\x00\x04\x00\x00\x00\x05");
    const entry = (try unpack(arena.allocator(), packet)).?;
    const expected = [_]Str{
        "dom=test.invalid ip=192.0.2.1 ",
        "dom=test.invalid pref=10 mx=test.invalid ",
        "dom=test.invalid txt=abc ",
        "dom=test.invalid cpu=pc os=bsd ",
        "dom=test.invalid ns=test.invalid mbox=test.invalid serial=-1 refresh=2 retry=3 expire=4 ttl=5 ",
    };
    for (expected, 0..) |line, i| {
        var buf: [200]u8 = undefined;
        var out = std.Io.Writer.fixed(&buf);
        for (entry.fields) |field| if (field.line == i) try out.print("{s}={s} ", .{ field.attr, field.value });
        try t.expectEqualStrings(line, out.buffered());
    }
}

test "DNS records reject truncation and cyclic pointers" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const packet = comptime header(1) ++ rrData(.aaaa, "\x20\x01\x0d\xb8" ++ @as([11]u8, @splat(0)) ++ "\x01");
    const entry = (try unpack(a, packet)).?;
    try t.expectEqualStrings("2001:db8::1", entry.fields[1].value);
    for (0..packet.len) |n| try t.expectError(error.CorruptDnsPacket, unpack(a, packet[0..n]));
    try t.expectError(error.CorruptDnsPacket, unpack(a, packet[0..12] ++ owner_ptr));
}

test "DNS strings are bounded and malformed lengths cannot consume the next record" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const packet = comptime header(2) ++ rrData(.txt, "\x46" ++ @as([70]u8, @splat('x'))) ++
        rrData(.null, "\xab\xcd\x00");
    const entry = (try unpack(a, packet)).?;
    try t.expectEqual(ndb.Ndbvlen - 1, entry.fields[1].value.len);
    try t.expectEqualStrings("%H%", entry.fields[3].value);
    const malformed = comptime header(2) ++ rrData(.txt, "\x06abc") ++ rrData(.ns, owner_ptr);
    try t.expectError(error.CorruptDnsPacket, unpack(a, malformed));
}

test {
    _ = @import("ndbdnswin.zig");
}

test "OpenBSD dn_expand escapes dots and backslashes but preserves other label bytes" {
    if (@import("builtin").os.tag != .openbsd) return error.SkipZigTest;
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const packet = comptime header(3) ++
        rrData(.cname, "\x08.\"$();@\\" ++ owner_ptr) ++
        rrData(.cname, "\x05a b\tc" ++ owner_ptr) ++
        rrData(.cname, "\x03a\x00b" ++ owner_ptr);
    const entry = (try unpack(arena.allocator(), packet)).?;
    try t.expectEqualStrings("\\.\"$();@\\\\.test.invalid", entry.fields[1].value);
    try t.expectEqualStrings("a b\tc.test.invalid", entry.fields[3].value);
    try t.expectEqualStrings("a", entry.fields[5].value);
}

test "sysdnsquery resumes after the first TXT string or RP name" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const address = comptime rrData(.ip, "\xc0\x00\x02\x01");
    const txt = comptime header(2) ++ rrData(.txt, "\x03abc\x03def") ++ address;
    const txt_entry = (try unpack(a, txt)).?;
    try t.expectEqualStrings("abc", txt_entry.fields[1].value);
    try t.expectEqualStrings("def.test.invalid", txt_entry.fields[2].value);
    try t.expectEqualStrings("192.0.2.1", txt_entry.fields[3].value);
    // C reads the second RP name as the next owner. Use a zero TTL
    // so even that shifted header describes an in-bounds payload.
    const zero_ttl = owner_ptr ++ "\x00\x01\x00\x01\x00\x00\x00\x00\x00\x04\xc0\x00\x02\x01";
    const rp = comptime header(2) ++ rrData(.rp, owner_ptr ++ "\x04mail" ++ owner_ptr) ++ zero_ttl;
    const rp_entry = (try unpack(a, rp)).?;
    try t.expectEqual(3, rp_entry.fields.len);
    try t.expectEqualStrings("test.invalid", rp_entry.fields[1].value);
    try t.expectEqualStrings("mail.test.invalid", rp_entry.fields[2].value);
}
