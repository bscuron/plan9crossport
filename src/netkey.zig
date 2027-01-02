const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const authsrv = @import("authsrv.zig");
const metadata = @import("metadata.zig");
const console = @import("console.zig");
const Key = [authsrv.DESKEYLEN]u8;

/// lib9/netcrypt.c uses at most seven challenge bytes and returns the
/// first four encrypted bytes as lowercase hexadecimal.
pub fn netcrypt(key: *const Key, challenge: Str) [8]u8 {
    var block: [8]u8 = @splat(0);
    const text = std.mem.sliceTo(challenge[0..@min(7, challenge.len)], 0);
    @memcpy(block[0..text.len], text);
    if (std.mem.indexOfScalar(u8, &block, '\n')) |i| block[i] = 0;
    @import("des.zig").encryptBlock(key, &block);
    return std.fmt.bytesToHex(block[0..4].*, .lower);
}

fn response(key: *const Key, input: Str) [8]u8 {
    const value: i64 = @bitCast(@import("strtol.zig").signedDecimal(input).value);
    const n: i32 = @truncate(std.math.clamp(value, std.math.minInt(c_long), std.math.maxInt(c_long)));
    var buf: [12]u8 = undefined;
    return netcrypt(key, std.fmt.bufPrint(&buf, "{d}", .{n}) catch unreachable);
}

pub fn run(io: Io, a: std.mem.Allocator, service: ?Str, name: Str, args: []const [:0]const u8, out: *Io.Writer) !u8 {
    if (args.len != 0 and !(args.len == 1 and std.mem.eql(u8, args[0], "--"))) {
        std.debug.print("usage: netkey\n", .{});
        return 1;
    }
    if (std.mem.eql(u8, service orelse "", "cpu")) {
        std.debug.print("netkey must not be run on the cpu server\n", .{});
        return 1;
    }
    var key: Key = undefined;
    defer std.crypto.secureZero(u8, &key);
    {
        const pass = console.promptChecked(io, a, "password", null, true) catch |err| {
            std.debug.print("{s}: reading password: {s}\n", .{ name, metadata.errorText(err) });
            return 1;
        } orelse {
            std.debug.print("{s}: reading password: {s}\n", .{ name, metadata.successText() });
            return 1;
        };
        defer {
            std.crypto.secureZero(u8, pass);
            a.free(pass);
        }
        authsrv.passtokey(&key, pass);
    }
    while (try console.readPrompt(io, a, "challenge", null, false)) |input| {
        defer a.free(input);
        if (input.len == 0) break;
        try out.print("response: {s}\n", .{response(&key, input)});
        try out.flush();
    }
    return 0;
}

test "netkey responses match plan9port across password block boundaries" {
    var key: Key = undefined;
    for ([_]Str{ "", "a", "password", "123456789", "abcdefghijklmnopqrstuvwxyz01" }, [_]Str{ "c2c11f69", "6bd32e80", "7d682065", "2350ea36", "155eb2a2" }) |pass, expected| {
        authsrv.passtokey(&key, pass);
        try std.testing.expectEqualStrings(expected, &response(&key, "12345"));
    }
    authsrv.passtokey(&key, "password");
    try std.testing.expectEqualStrings("ff6a545d", &response(&key, "0987654321xyz"));
    try std.testing.expectEqualStrings("3c774772", &response(&key, "-55"));
}
