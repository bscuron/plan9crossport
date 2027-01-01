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
        'V' => if (data.len >= 4) formatAddress(&buf, v4prefix ++ data[0..4].*) else return error.InvalidArgument,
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
        else => "(eipfmt)",
    };
    try spec.field.fmtstrcpy(out, text);
}

test "IP formatting retains first longest zero run" {
    var buf: [40]u8 = undefined;
    for ([_]Str{ "::", "::1", "2001:db8::", "192.0.2.1", "1::2:0:3:4:5:6", "1:2:3:4:5:6:7:8" }) |text| {
        try std.testing.expectEqualStrings(text, formatAddress(&buf, try parseip(text)));
    }
}
