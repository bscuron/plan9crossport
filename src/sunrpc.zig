// ONC RPC version 2 envelopes and the XDR types used by Plan 9 diskfs.
// Decoded slices borrow the packet. Encoding never grows the caller's buffer.
const std = @import("std");
const Str = []const u8;

pub const Decoder = struct {
    rest: Str,

    pub fn take(d: *Decoder, n: usize) !Str {
        if (d.rest.len < n) return error.ShortPacket;
        const b = d.rest[0..n];
        d.rest = d.rest[n..];
        return b;
    }
    pub fn word(d: *Decoder) !u32 {
        return std.mem.readInt(u32, (try d.take(4))[0..4], .big);
    }
    pub fn hyper(d: *Decoder) !u64 {
        return std.mem.readInt(u64, (try d.take(8))[0..8], .big);
    }
    pub fn boolean(d: *Decoder) !bool {
        return switch (try d.word()) {
            0 => false,
            1 => true,
            else => error.BadBoolean,
        };
    }
    pub fn bytes(d: *Decoder, max: usize) !Str {
        const n = try d.word();
        if (n > max) return error.TooLong;
        const data = try d.take(n);
        _ = try d.take((0 -% n) & 3);
        return data;
    }
    pub fn string(d: *Decoder, max: usize) !Str {
        const s = try d.bytes(max);
        if (std.mem.indexOfScalar(u8, s, 0) != null) return error.BadString;
        return s;
    }
    pub fn finish(d: Decoder) !void {
        if (d.rest.len != 0) return error.TrailingData;
    }
};

pub const Encoder = struct {
    buffer: []u8,
    pos: usize = 0,

    pub fn written(e: Encoder) Str {
        return e.buffer[0..e.pos];
    }
    fn reserve(e: *Encoder, n: usize) ![]u8 {
        if (n > e.buffer.len - e.pos) return error.NoSpaceLeft;
        const b = e.buffer[e.pos..][0..n];
        e.pos += n;
        return b;
    }
    pub fn put(e: *Encoder, b: Str) !void {
        @memcpy(try e.reserve(b.len), b);
    }
    pub fn word(e: *Encoder, n: u32) !void {
        std.mem.writeInt(u32, (try e.reserve(4))[0..4], n, .big);
    }
    pub fn hyper(e: *Encoder, n: u64) !void {
        std.mem.writeInt(u64, (try e.reserve(8))[0..8], n, .big);
    }
    pub fn boolean(e: *Encoder, v: bool) !void {
        try e.word(@intFromBool(v));
    }
    pub fn bytes(e: *Encoder, b: Str) !void {
        try e.word(std.math.cast(u32, b.len) orelse return error.TooLong);
        try e.put(b);
        @memset(try e.reserve((0 -% b.len) & 3), 0);
    }
};

pub const Auth = struct {
    flavor: u32 = 0,
    data: Str = "",
    pub fn decode(d: *Decoder) !Auth {
        return .{ .flavor = try d.word(), .data = try d.bytes(400) };
    }
    pub fn encode(au: Auth, e: *Encoder) !void {
        if (au.data.len > 400) return error.TooLong;
        try e.word(au.flavor);
        try e.bytes(au.data);
    }
};

pub const AuthUnix = struct {
    stamp: u32,
    sysname: Str,
    uid: u32,
    gid: u32,
    groups: [16]u32 = @splat(0),
    count: u32 = 0,

    pub fn decode(auth: Auth) !AuthUnix {
        if (auth.flavor != 1) return error.TooWeak;
        var d = Decoder{ .rest = auth.data };
        var au = AuthUnix{ .stamp = try d.word(), .sysname = try d.string(255), .uid = try d.word(), .gid = try d.word(), .count = try d.word() };
        if (au.count > au.groups.len) return error.TooManyGroups;
        for (au.groups[0..au.count]) |*group| group.* = try d.word();
        try d.finish();
        return au;
    }

    pub fn encode(au: AuthUnix, buf: []u8) !Auth {
        if (au.count > au.groups.len) return error.TooManyGroups;
        if (au.sysname.len > 255) return error.TooLong;
        var e = Encoder{ .buffer = buf };
        try e.word(au.stamp);
        try e.bytes(au.sysname);
        try e.word(au.uid);
        try e.word(au.gid);
        try e.word(au.count);
        for (au.groups[0..au.count]) |g| try e.word(g);
        return .{ .flavor = 1, .data = e.written() };
    }
};

pub const Call = struct {
    xid: u32,
    program: u32,
    version: u32,
    procedure: u32,
    cred: Auth = .{},
    verifier: Auth = .{},
    data: Str = "",

    pub fn decode(bytes: Str) !Call {
        var d = Decoder{ .rest = bytes };
        const xid = try d.word();
        if (try d.word() != 0) return error.NotCall;
        if (try d.word() != 2) return error.RpcMismatch;
        return .{ .xid = xid, .program = try d.word(), .version = try d.word(), .procedure = try d.word(), .cred = try Auth.decode(&d), .verifier = try Auth.decode(&d), .data = d.rest };
    }
    pub fn encode(call: Call, e: *Encoder) !void {
        for ([_]u32{ call.xid, 0, 2, call.program, call.version, call.procedure }) |v| try e.word(v);
        try call.cred.encode(e);
        try call.verifier.encode(e);
        try e.put(call.data);
    }
};

pub const Status = enum(u32) { success, program_unavailable, program_mismatch, procedure_unavailable, garbage_arguments, system_error, rpc_mismatch, auth_error };

pub const Reply = struct {
    xid: u32,
    status: Status = .success,
    verifier: Auth = .{},
    low: u32 = 0,
    high: u32 = 0,
    auth_error: u32 = 0,
    data: Str = "",

    pub fn decode(bytes: Str) !Reply {
        var d = Decoder{ .rest = bytes };
        var r = Reply{ .xid = try d.word() };
        if (try d.word() != 1) return error.NotReply;
        if (try d.boolean()) {
            r.status = if (try d.boolean()) .auth_error else .rpc_mismatch;
        } else {
            r.verifier = try Auth.decode(&d);
            const status = try d.word();
            if (status > 5) return error.InvalidStatus;
            r.status = @fromBackingInt(@intCast(status));
        }
        switch (r.status) {
            .success => {
                r.data = d.rest;
                return r;
            },
            .auth_error => r.auth_error = try d.word(),
            .program_mismatch, .rpc_mismatch => {
                r.low = try d.word();
                r.high = try d.word();
            },
            else => {},
        }
        try d.finish();
        return r;
    }

    pub fn encode(r: Reply, e: *Encoder) !void {
        try e.word(r.xid);
        try e.word(1);
        const denied = r.status == .rpc_mismatch or r.status == .auth_error;
        try e.boolean(denied);
        if (denied) {
            try e.boolean(r.status == .auth_error);
        } else {
            try r.verifier.encode(e);
            try e.word(@backingInt(r.status));
        }
        switch (r.status) {
            .success => try e.put(r.data),
            .auth_error => try e.word(r.auth_error),
            .program_mismatch, .rpc_mismatch => {
                try e.word(r.low);
                try e.word(r.high);
            },
            else => {},
        }
    }
};

pub const PortMap = struct {
    program: u32,
    version: u32,
    protocol: u32,
    port: u32,
    pub const program_number = 100000;
    pub const protocol_version = 2;

    pub fn decode(d: *Decoder) !PortMap {
        return .{ .program = try d.word(), .version = try d.word(), .protocol = try d.word(), .port = try d.word() };
    }
    pub fn encode(m: PortMap, e: *Encoder) !void {
        for ([_]u32{ m.program, m.version, m.protocol, m.port }) |v| try e.word(v);
    }
};

test "XDR opaque field length, padding and bounds" {
    const t = std.testing;
    var buf: [8]u8 = undefined;
    var e = Encoder{ .buffer = &buf };
    try e.bytes("abc");
    try t.expectEqualSlices(u8, "\x00\x00\x00\x03abc\x00", e.written());
    try t.expectError(error.NoSpaceLeft, e.boolean(true));
    var d = Decoder{ .rest = buf[0..7] };
    try t.expectError(error.ShortPacket, d.bytes(3));
    d.rest = &buf;
    try t.expectError(error.TooLong, d.bytes(2));
}

test "Sun RPC call, Unix identity and port mapping" {
    const t = std.testing;
    var name: [400]u8 = undefined;
    var buf: [512]u8 = undefined;
    var map_buf: [16]u8 = undefined;
    var m = Encoder{ .buffer = &map_buf };
    const mapping = PortMap{ .program = 100003, .version = 3, .protocol = 17, .port = 2049 };
    try mapping.encode(&m);
    const au = AuthUnix{ .stamp = 1, .uid = 100, .gid = 200, .sysname = "local", .count = 1, .groups = @splat(300) };
    const c = Call{ .xid = 42, .program = 100000, .version = 2, .procedure = 3, .cred = try au.encode(&name), .data = m.written() };
    var e = Encoder{ .buffer = &buf };
    try c.encode(&e);
    const call = try Call.decode(e.written());
    try t.expectEqual(42, call.xid);
    const user = try AuthUnix.decode(call.cred);
    try t.expectEqualStrings("local", user.sysname);
    try t.expectEqual(300, user.groups[0]);
    var d = Decoder{ .rest = call.data };
    try t.expectEqual(mapping, try PortMap.decode(&d));
    try d.finish();
}

test "Sun RPC accepted and denied replies" {
    const t = std.testing;
    var buf: [100]u8 = undefined;
    for ([_]Reply{
        .{ .xid = 1, .data = "abcd" },
        .{ .xid = 2, .status = .program_mismatch, .low = 3, .high = 3 },
        .{ .xid = 3, .status = .rpc_mismatch, .low = 2, .high = 2 },
        .{ .xid = 4, .status = .auth_error, .auth_error = 5 },
        .{ .xid = 5, .status = .procedure_unavailable },
    }) |r| {
        var e = Encoder{ .buffer = &buf };
        try r.encode(&e);
        try t.expectEqualDeep(r, try Reply.decode(e.written()));
    }
}
