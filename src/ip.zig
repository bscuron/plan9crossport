const std = @import("std");
pub const Address = [16]u8;
const Str = []const u8;
const v4prefix = [_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 255, 255 };
pub fn isv4(ip: Address) bool {
    return std.mem.eql(u8, ip[0..12], &v4prefix);
}
pub fn parseip(text: Str) !Address {
    return switch (try std.Io.net.IpAddress.parse(text, 0)) {
        .ip4 => |v| v4prefix ++ v.bytes,
        .ip6 => |v| v.bytes,
    };
}
pub fn defmask(ip: Address) u8 {
    return switch (ip[12] >> 6) {
        0, 1 => 104,
        2 => 112,
        else => 120,
    };
}
pub fn mask(bits: u8) Address {
    var m: Address = @splat(0);
    for (0..@min(bits, 128)) |i| m[i / 8] |= @as(u8, 0x80) >> @intCast(i % 8);
    return m;
}
pub fn parseipmask(s: Str) !Address {
    if (std.mem.startsWith(u8, s, "/")) return mask(try std.fmt.parseInt(u8, s[1..], 10));
    var m = try parseip(s);
    if (isv4(m)) @memset(m[0..12], 255);
    return m;
}
pub fn maskip(ip: Address, m: Address) Address {
    var net: Address = undefined;
    for (&net, ip, m) |*n, b, f| n.* = b & f;
    return net;
}
pub fn parseether(s: Str) ![6]u8 {
    var bytes: [6]u8 = undefined;
    var rest = s;
    for (&bytes) |*b| {
        if (rest.len < 2) return error.InvalidAddress;
        b.* = try std.fmt.parseInt(u8, rest[0..2], 16);
        rest = rest[2..];
        if (rest.len != 0 and rest[0] == ':') rest = rest[1..];
    }
    return bytes;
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
