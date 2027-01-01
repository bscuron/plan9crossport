// DnsQuery_UTF8 returns host-order DNS_RECORDA structures. Repack the
// answer section for the same decoder and libndb tuple rules as res_search.
const std = @import("std");
const dns = @import("ndbdns.zig");
const Type = dns.Type;
const Writer = std.Io.Writer;
const Name = ?[*:0]const u8;

const Record = extern struct {
    next: ?*Record = null,
    name: Name,
    kind: Type,
    length: u16,
    flags: u32 = 1,
    ttl: u32 = 0,
    reserved: u32 = 0,
    data: extern union {
        ip: [4]u8,
        aaaa: [16]u8,
        host: Name,
        mailboxes: [2]Name,
        mx: extern struct { exchange: Name, preference: u16, pad: u16 = 0 },
        text: extern struct { count: u32, strings: [2]Name },
        soa: extern struct { server: Name, admin: Name, times: [5]u32 },
        key: extern struct { flags: u16, protocol: u8, algorithm: u8, size: u16, pad: u16 },
        sig: extern struct { covered: u16, algorithm: u8, labels: u8, times: [3]u32, tag: u16, size: u16, signer: Name },
        unknown: extern struct { size: u32 },
    },

    // Key, signature and unknown record payloads follow the fixed fields.
    fn tail(r: *const Record, comptime field: []const u8, size: usize) ![]const u8 {
        const start = @sizeOf(@TypeOf(@field(r.data, field)));
        if (start + size > r.length) return error.CorruptDnsPacket;
        const bytes: [*]const u8 = @ptrCast(&r.data);
        return bytes[start..][0..size];
    }
};

extern "dnsapi" fn DnsQuery_UTF8([*:0]const u8, u16, u32, ?*anyopaque, *?*Record, ?*anyopaque) callconv(.winapi) i32;
extern "dnsapi" fn DnsFree(*Record, c_int) callconv(.winapi) void;

pub fn search(name: [:0]const u8, kind: Type, answer: []u8) !c_int {
    var records: ?*Record = null;
    if (DnsQuery_UTF8(name.ptr, @backingInt(kind), 0, null, &records, null) != 0) return -1;
    const head = records orelse return -1;
    defer DnsFree(head, 1); // DnsFreeRecordList
    return encode(head, answer) catch |err| switch (err) {
        error.WriteFailed => error.TooMuchDnsInformation,
        else => err,
    };
}

fn writeName(out: *Writer, ptr: Name) !void {
    const name = std.mem.span(ptr orelse return error.CorruptDnsPacket);
    var labels = std.mem.tokenizeScalar(u8, name, '.');
    while (labels.next()) |label| {
        if (label.len > 63) return error.CorruptDnsPacket;
        try out.writeByte(@intCast(label.len));
        try out.writeAll(label);
    }
    try out.writeByte(0);
}

fn body(out: *Writer, r: *const Record) !void {
    const data = &r.data;
    switch (r.kind) {
        .ip => try out.writeAll(&data.ip),
        .aaaa => try out.writeAll(&data.aaaa),
        .ns, .cname, .md, .mf, .mb, .mg, .mr, .ptr => try writeName(out, data.host),
        .rp, .minfo => for (data.mailboxes) |mailbox| try writeName(out, mailbox),
        .mx => {
            try out.writeInt(u16, data.mx.preference, .big);
            try writeName(out, data.mx.exchange);
        },
        .txt, .hinfo => {
            const n: usize = if (r.kind == .txt) 1 else 2;
            if (data.text.count < n) return error.CorruptDnsPacket;
            for (data.text.strings[0..n]) |ptr| {
                const text = std.mem.span(ptr orelse return error.CorruptDnsPacket);
                const len = @min(255, text.len);
                try out.writeByte(@intCast(len));
                try out.writeAll(text[0..len]);
            }
        },
        .soa => {
            try writeName(out, data.soa.server);
            try writeName(out, data.soa.admin);
            for (data.soa.times) |v| try out.writeInt(u32, v, .big);
        },
        .key => {
            try out.writeInt(u16, data.key.flags, .big);
            try out.writeByte(data.key.protocol);
            try out.writeByte(data.key.algorithm);
            try out.writeAll(try r.tail("key", data.key.size));
        },
        .sig => {
            try out.writeInt(u16, data.sig.covered, .big);
            try out.writeByte(data.sig.algorithm);
            try out.writeByte(data.sig.labels);
            for (data.sig.times) |v| try out.writeInt(u32, v, .big);
            try out.writeInt(u16, data.sig.tag, .big);
            try writeName(out, data.sig.signer);
            try out.writeAll(try r.tail("sig", data.sig.size));
        },
        .cert => try out.writeAll(try r.tail("unknown", data.unknown.size)),
        else => {}, // Only the owner or a fixed placeholder is used.
    }
}

fn encode(head: *const Record, answer: []u8) !c_int {
    var out = Writer.fixed(answer);
    try out.writeAll(&@as([12]u8, @splat(0)));
    var count: u16 = 0;
    var link: ?*const Record = head;
    while (link) |r| : (link = r.next) {
        if (r.flags & 3 != 1) continue;
        try writeName(&out, r.name);
        try out.writeInt(u16, @backingInt(r.kind), .big);
        try out.writeInt(u16, 1, .big);
        try out.writeInt(u32, r.ttl, .big);
        const len_pos = out.end;
        try out.writeInt(u16, 0, .big);
        try body(&out, r);
        std.mem.writeInt(u16, answer[len_pos..][0..2], @intCast(out.end - len_pos - 2), .big);
        count += 1;
    }
    std.mem.writeInt(u16, answer[6..8], count, .big);
    return @intCast(out.end);
}

test "Windows DNS answer records share the Plan 9 tuple decoder" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var extra = Record{ .name = "mail.invalid", .kind = .ip, .length = 4, .flags = 3, .data = .{ .ip = .{ 192, 0, 2, 9 } } };
    var mx = Record{ .name = "test.invalid.", .kind = .mx, .length = 16, .next = &extra, .data = .{ .mx = .{ .exchange = "mail.invalid.", .preference = 10 } } };
    var first = Record{ .name = "test.invalid", .kind = .ip, .length = 4, .next = &mx, .data = .{ .ip = .{ 192, 0, 2, 1 } } };
    var answer: [4096]u8 = undefined;
    const len = try encode(&first, &answer);
    const entry = (try dns.unpack(arena.allocator(), answer[0..@intCast(len)])).?;
    try t.expectEqual(5, entry.fields.len);
    try t.expectEqualStrings("192.0.2.1", entry.fields[1].value);
    try t.expectEqualStrings("test.invalid", entry.fields[2].value);
    try t.expectEqualStrings("10", entry.lookup(2, "pref").?);
    try t.expectEqualStrings("mail.invalid", entry.lookup(2, "mx").?);
    try t.expect(entry.fields[0].line != entry.fields[2].line);
    try t.expectError(error.WriteFailed, encode(&first, answer[0..18]));
}

test "Windows DNS text and SOA preserve field order and signed values" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var soa = Record{
        .name = "test.invalid",
        .kind = .soa,
        .length = 40,
        .data = .{ .soa = .{ .server = "ns.test.invalid.", .admin = "mail.test.invalid", .times = .{ 0xffffffff, 2, 3, 4, 5 } } },
    };
    var text = Record{
        .name = "test.invalid",
        .kind = .hinfo,
        .length = 24,
        .next = &soa,
        .data = .{ .text = .{ .count = 2, .strings = .{ "pc", "bsd" } } },
    };
    var first = Record{
        .name = "test.invalid",
        .kind = .aaaa,
        .length = 16,
        .next = &text,
        .data = .{ .aaaa = try @import("ip.zig").parseip("2001:db8::1") },
    };
    var answer: [4096]u8 = undefined;
    const len = try encode(&first, &answer);
    const entry = (try dns.unpack(arena.allocator(), answer[0..@intCast(len)])).?;
    const values = [_][]const u8{
        "test.invalid",    "2001:db8::1",
        "test.invalid",    "pc",
        "bsd",             "test.invalid",
        "ns.test.invalid", "mail.test.invalid",
        "-1",              "2",
        "3",               "4",
        "5",
    };
    for (entry.fields, values) |field, value| try t.expectEqualStrings(value, field.value);
    text.data.text.count = 1;
    try t.expectError(error.CorruptDnsPacket, encode(&text, &answer));
}

test "Windows DNS null address bypasses the native resolver" {
    if (@import("builtin").os.tag == .windows)
        try std.testing.expect(try dns.dnsquery(std.testing.allocator, null, "0.0.0.0", "ptr") == null);
}
