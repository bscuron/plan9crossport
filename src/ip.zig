const std = @import("std");
pub const IPaddrlen = 16;
pub const IPv4addrlen = 4;
pub const IPv4off = IPaddrlen - IPv4addrlen;
pub const IPllen = 4;
pub const Address = [IPaddrlen]u8;
const Str = []const u8;
pub const v4prefix: Address = .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 255, 255, 0, 0, 0, 0 };

pub fn ipcmp(a: Address, b: Address) i32 {
    for (a, b) |x, y| if (x != y) return @as(i32, x) - y;
    return 0;
}
pub fn ipmove(dst: *Address, src: Address) *Address {
    dst.* = src;
    return dst;
}
pub fn CLASS(addr: *const [IPv4addrlen]u8) u2 {
    return @intCast(addr[0] >> 6);
}

pub fn isv4(ip: Address) bool {
    return std.mem.eql(u8, ip[0..IPv4off], v4prefix[0..IPv4off]);
}
/// Callers validating access rules and file names require a complete address.
pub fn parseipStrict(text: Str) !Address {
    return switch (try std.Io.net.IpAddress.parse(text, 0)) {
        .ip4 => |v| v4tov6(v.bytes),
        .ip6 => |v| v.bytes,
    };
}
/// Plan 9 consumes up to eight hexadecimal words. A dotted suffix
/// switches to base-zero IPv4 octets, as does a lone numeric word.
pub fn parseip(text: Str) !Address {
    var result: Address = undefined;
    _ = try parseipInto(&result, text);
    return result;
}

/// C parseip returns the IPv4 word or 6 for colon syntax, even when the
/// colon form produced an IPv4-mapped address.
pub fn parseipInto(dst: *Address, text: Str) !u32 {
    var result: Address = @splat(0);
    var rest = std.mem.sliceTo(text, 0);
    var i: usize = 0;
    var gap: usize = 0;
    var v4 = true;
    while (i < result.len and rest.len != 0) {
        const word = @import("strtol.zig").unsignedHex(rest);
        if ((word.rest.len == 0 and i == 0) or std.mem.startsWith(u8, word.rest, ".")) {
            if (i > result.len - 4) return error.InvalidAddress;
            _ = v4parseip(result[i..][0..4], rest);
            i += 4;
            break;
        }
        std.mem.writeInt(u16, result[i..][0..2], @truncate(word.value), .big);
        i += 2;
        rest = word.rest;
        if (std.mem.startsWith(u8, rest, ":")) {
            v4 = false;
            rest = rest[1..];
            if (std.mem.startsWith(u8, rest, ":")) {
                gap = i;
                rest = rest[1..];
            }
        }
    }
    if (i < result.len) {
        const end = gap + result.len - i;
        std.mem.copyBackwards(u8, result[end..], result[gap..i]);
        @memset(result[gap..end], 0);
    }
    if (v4) @memset(result[10..12], 255);
    dst.* = result;
    return if (v4) nhgetl(result[IPv4off..]) else 6;
}

const classbits = [4]u8{ 104, 104, 112, 120 };
pub const classmask = blk: {
    var values: [4]Address = undefined;
    for (&values, classbits) |*value, bits| value.* = mask(bits);
    break :blk values;
};

pub fn defmask(ip: Address) u8 {
    return classbits[CLASS(ip[IPv4off..])];
}
pub fn mask(bits: u8) Address {
    var m: Address = @splat(0);
    for (0..@min(bits, 128)) |i| m[i / 8] |= @as(u8, 0x80) >> @intCast(i % 8);
    return m;
}
pub fn parseipmaskStrict(s: Str) !Address {
    if (std.mem.startsWith(u8, s, "/")) return mask(try std.fmt.parseInt(u8, s[1..], 10));
    var m = try parseipStrict(s);
    if (isv4(m)) @memset(m[0..12], 255);
    return m;
}
pub fn parseipmask(s: Str) !Address {
    var result: Address = undefined;
    _ = try parseipmaskInto(&result, s);
    return result;
}

/// A /prefix returns its low 32 bits. Literal masks retain parseip's
/// original return value before the IPv4 prefix is filled with ones.
pub fn parseipmaskInto(dst: *Address, s: Str) !u32 {
    if (std.mem.startsWith(u8, s, "/")) {
        const bits = @import("strtol.zig").atoi(s[1..]);
        dst.* = mask(@intCast(std.math.clamp(bits, 0, 128)));
        return nhgetl(dst[IPv4off..]);
    }
    const value = try parseipInto(dst, s);
    if (isv4(dst.*)) @memset(dst[0..IPv4off], 255);
    return value;
}
pub fn maskip(ip: Address, m: Address) Address {
    var net: Address = undefined;
    for (&net, ip, m) |*n, b, f| n.* = b & f;
    return net;
}
pub fn parseether(s: Str) ![6]u8 {
    var bytes: [6]u8 = undefined;
    try parseetherInto(&bytes, s);
    return bytes;
}

/// Like C parseether, commit each completed pair before checking whether
/// the next pair exists. On a short input the remaining bytes are untouched.
pub fn parseetherInto(dst: *[6]u8, s: Str) !void {
    var rest = std.mem.sliceTo(s, 0);
    for (dst) |*b| {
        if (rest.len < 2) return error.InvalidAddress;
        b.* = @truncate(@import("strtol.zig").unsignedHex(rest[0..2]).value);
        rest = rest[2..];
        if (rest.len != 0 and rest[0] == ':') rest = rest[1..];
    }
}
pub fn ptclbsum(data: Str) u16 {
    var sum: u32 = 0;
    for (data, 0..) |b, i| {
        sum += if (i % 2 == 0) @as(u32, b) << 8 else b;
        sum = (sum & 65535) + (sum >> 16);
    }
    return @intCast(sum);
}
test "mapped addresses, masks, ethernet and odd-length protocol sum" {
    const ip = try parseip("192.0.2.4");
    try std.testing.expect(isv4(ip));
    try std.testing.expectEqual(try parseip("192.0.2.0"), maskip(ip, try parseipmask("255.255.255.0")));
    try std.testing.expectEqual(try parseip("2001:db8::"), maskip(try parseip("2001:db8::123"), mask(64)));
    try std.testing.expectEqual(try parseether("aabbccddeeff"), try parseether("aa:bb:cc:dd:ee:ff"));
    try std.testing.expectEqual(0x0402, ptclbsum("\x01\x02\x03"));
}

const fmt = @import("format.zig");

/// Format the first longest run of zero words with ::, even a single
/// word. Plan 9 prints mapped IPv4 addresses in dotted notation.
pub fn formatAddress(buf: *[40]u8, ip: Address) Str {
    if (isv4(ip)) return std.fmt.bufPrint(buf, "{d}.{d}.{d}.{d}", .{ ip[12], ip[13], ip[14], ip[15] }) catch unreachable;
    var start: usize = ip.len;
    var longest: usize = 0;
    var zeros: usize = 0;
    for (0..8) |i| {
        const pos = i * 2;
        zeros = if (ip[pos] == 0 and ip[pos + 1] == 0) zeros + 2 else 0;
        if (zeros > longest) {
            start = pos + 2 - zeros;
            longest = zeros;
        }
    }
    var out = std.Io.Writer.fixed(buf);
    var pos: usize = 0;
    while (pos < 16) : (pos += 2) {
        if (pos == start) {
            out.writeAll("::") catch unreachable;
            pos += longest;
            if (pos == 16) break;
        } else if (pos > 0) out.writeByte(':') catch unreachable;
        out.print("{x}", .{std.mem.readInt(u16, ip[pos..][0..2], .big)}) catch unreachable;
    }
    return out.buffered();
}

/// Pass raw address bytes as a .str argument. For %i the input holds
/// four native unsigned longs, each contributing its low 32 bits.
pub fn eipfmt(out: *std.Io.Writer, spec: fmt.Spec, args: *[]const fmt.Arg) !void {
    // A fallback conversion does not consume an address argument.
    switch (spec.verb) {
        'E', 'V', 'i', 'I', 'M' => {},
        else => return spec.field.fmtstrcpy(out, "(eipfmt)"),
    }
    const arg = try fmt.next(args);
    if (arg != .str) return error.InvalidArgument;
    const data = arg.str orelse return error.InvalidArgument;
    var buf: [40]u8 = undefined;
    const text: Str = switch (spec.verb) {
        'E' => blk: {
            if (data.len < 6) return error.InvalidArgument;
            var w = std.Io.Writer.fixed(&buf);
            for (data[0..6], 0..) |b, i| {
                if (spec.sharp and i != 0) try w.writeByte(':');
                try w.print("{x:0>2}", .{b});
            }
            break :blk w.buffered();
        },
        'V' => if (data.len >= 4) formatAddress(&buf, v4tov6(data[0..4].*)) else return error.InvalidArgument,
        'i' => blk: {
            const size = @sizeOf(c_ulong);
            if (data.len < 4 * size) return error.InvalidArgument;
            var ip: Address = undefined;
            for (0..4) |i| {
                const word = std.mem.readInt(c_ulong, data[i * size ..][0..size], @import("builtin").cpu.arch.endian());
                std.mem.writeInt(u32, ip[i * 4 ..][0..4], @truncate(word), .big);
            }
            break :blk formatAddress(&buf, ip);
        },
        'I', 'M' => blk: {
            if (data.len < 16) return error.InvalidArgument;
            if (spec.verb == 'M') {
                const n = @clz(~std.mem.readInt(u128, data[0..16], .big));
                if (std.mem.eql(u8, data[0..16], &mask(n))) break :blk try std.fmt.bufPrint(&buf, "/{d}", .{n});
            }
            break :blk formatAddress(&buf, data[0..16].*);
        },
        else => unreachable,
    };
    try spec.field.fmtstrcpy(out, text);
}

test "IP formatting retains first longest zero run" {
    var buf: [40]u8 = undefined;
    for ([_]Str{ "::", "::1", "2001:db8::", "192.0.2.1", "1::2:0:3:4:5:6", "1:2:3:4:5:6:7:8" }) |text| {
        try std.testing.expectEqualStrings(text, formatAddress(&buf, try parseip(text)));
    }
}

/// Legacy libip accepts base-zero octets and leaves omitted bytes alone,
/// except for its class A and B shorthand. Return the unconsumed suffix.
pub fn v4parseip(dst: *[4]u8, text: Str) Str {
    var rest = std.mem.sliceTo(text, 0);
    var count: usize = 0;
    while (count < 4 and rest.len != 0) : (count += 1) {
        const octet = @import("strtol.zig").number(rest, false);
        dst[count] = @truncate(octet.value);
        rest = octet.rest;
        if (rest.len != 0 and rest[0] == '.') rest = rest[1..];
    }
    if (dst[0] < 128 and (count == 2 or count == 3)) {
        dst[3] = dst[count - 1];
        if (count == 3) dst[2] = dst[1];
        dst[1] = 0;
    } else if (dst[0] >= 128 and dst[0] < 192 and count == 3) {
        dst[3] = dst[2];
        dst[2] = 0;
    }
    return rest;
}

pub fn v4parsecidr(dst: *[4]u8, netmask: *[4]u8, text: Str) Str {
    const rest = v4parseip(dst, text);
    if (rest.len == 0 or rest[0] != '/') {
        // The original copies the first four bytes of the 16-byte
        // class mask. All four classes start with four 0xff bytes.
        netmask.* = @splat(0xff);
        return rest;
    }
    const bits = @import("strtol.zig").number(rest[1..], false);
    const prefix: i32 = @bitCast(@as(u32, @truncate(bits.value)));
    netmask.* = mask(@intCast(std.math.clamp(prefix, 0, 32)))[0..4].*;
    return bits.rest;
}

test "libip shorthand is distinct from strict input validation" {
    const t = std.testing;
    try t.expectEqual(try parseipStrict("10.0.0.1"), try parseip("10.1"));
    try t.expectEqual(try parseipStrict("::1:2:3"), try parseip("1:2:3"));
    try t.expectEqual(mask(64), try parseipmask("/0x40"));
    try t.expect(std.meta.isError(parseipStrict("10.1")));
    try t.expect(std.meta.isError(parseipmaskStrict("not-a-mask")));
    // An IPv4 suffix needs two words. The C parser would overrun its buffer.
    try t.expectError(error.InvalidAddress, parseip("1:2:3:4:5:6:7:192.0.2.1"));
}

pub const IPnoaddr: Address = @splat(0);
pub const IPallbits: Address = @splat(255);
pub const IPv4bcast = v4tov6(.{ 255, 255, 255, 255 });
pub const IPv4allsys = v4tov6(.{ 224, 0, 0, 1 });
pub const IPv4allrouter = v4tov6(.{ 224, 0, 0, 2 });

pub fn v4tov6(v4: [4]u8) Address {
    return v4prefix[0..IPv4off].* ++ v4;
}
pub fn v6tov4(addr: Address) ![4]u8 {
    var bytes: [IPv4addrlen]u8 = undefined;
    try v6tov4Into(&bytes, addr);
    return bytes;
}

/// A non-mapped address clears the destination even when conversion fails.
/// IPnoaddr is the only non-mapped address accepted by C v6tov4.
pub fn v6tov4Into(dst: *[IPv4addrlen]u8, addr: Address) !void {
    if (isv4(addr)) {
        dst.* = addr[IPv4off..].*;
        return;
    }
    dst.* = @splat(0);
    if (!std.mem.eql(u8, &addr, &IPnoaddr)) return error.NotIPv4;
}
pub fn equivip(a: [4]u8, b: [4]u8) bool {
    return std.mem.eql(u8, &a, &b);
}

const interfaces = @import("ipifc.zig");
pub const Ipifc = interfaces.Ipifc;
pub const Ipv6rp = interfaces.Ipv6rp;
pub const Iplifc = interfaces.Iplifc;
pub const readipifc = interfaces.readipifc;
pub const freeipifc = interfaces.freeipifc;
pub const myipaddr = interfaces.myipaddr;
pub const myetheraddr = interfaces.myetheraddr;
test {
    _ = interfaces;
}

pub fn hnputs(dst: *[2]u8, value: u16) void {
    std.mem.writeInt(u16, dst, value, .big);
}
pub fn hnputl(dst: *[4]u8, value: u32) void {
    std.mem.writeInt(u32, dst, value, .big);
}
pub fn hnputv(dst: *[8]u8, value: u64) void {
    std.mem.writeInt(u64, dst, value, .big);
}
pub fn nhgets(src: *const [2]u8) u16 {
    return std.mem.readInt(u16, src, .big);
}
pub fn nhgetl(src: *const [4]u8) u32 {
    return std.mem.readInt(u32, src, .big);
}
pub fn nhgetv(src: *const [8]u8) u64 {
    return std.mem.readInt(u64, src, .big);
}

pub const Udphdr = extern struct {
    raddr: Address = IPnoaddr,
    laddr: Address = IPnoaddr,
    ifcaddr: Address = IPnoaddr,
    rport: [2]u8 = @splat(0),
    lport: [2]u8 = @splat(0),
};
pub const Udphdrsize = @sizeOf(Udphdr);

/// Use a bound IPv4 datagram socket. As in libip, the local endpoint is
/// recorded before receiving, including when the receive subsequently fails.
pub fn udpread(io: std.Io, socket: std.Io.net.Socket, hdr: *Udphdr, buf: []u8) !usize {
    if (socket.address != .ip4) return error.AddressFamilyUnsupported;
    hdr.* = .{ .laddr = v4tov6(socket.address.ip4.bytes) };
    hnputs(&hdr.lport, socket.address.ip4.port);
    const msg = try socket.receive(io, buf);
    if (msg.from != .ip4) return error.AddressFamilyUnsupported;
    hdr.raddr = v4tov6(msg.from.ip4.bytes);
    hnputs(&hdr.rport, msg.from.ip4.port);
    return msg.data.len;
}

/// Libip sends only the payload, using the final four address bytes and
/// the network-order port from the user-level header.
pub fn udpwrite(io: std.Io, socket: std.Io.net.Socket, hdr: *const Udphdr, data: Str) !usize {
    const dest = std.Io.net.IpAddress{ .ip4 = .{ .bytes = hdr.raddr[12..16].*, .port = nhgets(&hdr.rport) } };
    try socket.send(io, &dest, data);
    return data.len;
}

test "libip UDP header and payload match IPv4 recvfrom and sendto" {
    const t = std.testing;
    const Io = std.Io;
    const Fixture = struct {
        fail: bool = false,
        sent: ?Io.net.IpAddress = null,
        payload: Str = "",
        fn operate(userdata: ?*anyopaque, op: Io.Operation) Io.Cancelable!Io.Operation.Result {
            const self: *@This() = @ptrCast(@alignCast(userdata.?));
            switch (op) {
                .net_receive => |req| {
                    if (self.fail) return .{ .net_receive = .{ error.NetworkDown, 0 } };
                    const data = "a\x00bc";
                    const n = @min(data.len, req.data_buffer.len);
                    @memcpy(req.data_buffer[0..n], data[0..n]);
                    const msg = &req.message_buffer[0];
                    msg.data = req.data_buffer[0..n];
                    msg.from = .{ .ip4 = .{ .bytes = .{ 198, 51, 100, 9 }, .port = 0xabcd } };
                    return .{ .net_receive = .{ null, 1 } };
                },
                .net_send => |req| {
                    if (self.fail) return .{ .net_send = .{ error.NetworkDown, 0 } };
                    const msg = req.messages[0];
                    self.sent = msg.address.*;
                    self.payload = msg.data_ptr[0..msg.data_len];
                    return .{ .net_send = .{ null, 1 } };
                },
                else => unreachable,
            }
        }
    };
    var vtable = Io.failing.vtable.*;
    vtable.operate = Fixture.operate;
    var fixture = Fixture{};
    const io = Io{ .userdata = &fixture, .vtable = &vtable };
    const socket = Io.net.Socket{ .handle = undefined, .address = .{ .ip4 = .{ .bytes = .{ 192, 0, 2, 1 }, .port = 0x1234 } } };
    var hdr: Udphdr = undefined;
    var buf: [6]u8 = undefined;
    try t.expectEqual(52, Udphdrsize);
    for ([_]usize{ 0, 2, 6 }) |limit| {
        const n = try udpread(io, socket, &hdr, buf[0..limit]);
        try t.expectEqual(@min(limit, 4), n);
        try t.expectEqual(v4tov6(.{ 192, 0, 2, 1 }), hdr.laddr);
        try t.expectEqual(v4tov6(.{ 198, 51, 100, 9 }), hdr.raddr);
        try t.expectEqual(IPnoaddr, hdr.ifcaddr);
        try t.expectEqualSlices(u8, "\x12\x34", &hdr.lport);
        try t.expectEqualSlices(u8, "\xab\xcd", &hdr.rport);
        @memset(hdr.raddr[0..12], 1);
        try t.expectEqual(n, try udpwrite(io, socket, &hdr, buf[0..n]));
        try t.expectEqualStrings("a\x00bc"[0..n], fixture.payload);
        try t.expectEqual([4]u8{ 198, 51, 100, 9 }, fixture.sent.?.ip4.bytes);
        try t.expectEqual(0xabcd, fixture.sent.?.ip4.port);
    }
    fixture.fail = true;
    try t.expectError(error.NetworkDown, udpread(io, socket, &hdr, &buf));
    try t.expectEqual(Udphdr{ .laddr = v4tov6(.{ 192, 0, 2, 1 }), .lport = .{ 0x12, 0x34 } }, hdr);
    try t.expectError(error.NetworkDown, udpwrite(io, socket, &hdr, &buf));
}
