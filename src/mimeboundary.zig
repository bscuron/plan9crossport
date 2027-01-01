const std = @import("std");

/// Plan 9 multipart boundary spelling and seed. The generator is local to
/// the call, so concurrent connections do not reseed one another.
pub fn make(io: std.Io) [31]u8 {
    const pid = switch (@import("builtin").os.tag) {
        .windows => std.os.windows.GetCurrentProcessId(),
        .linux => std.os.linux.getpid(),
        else => std.c.getpid(),
    };
    return at(std.Io.Timestamp.now(io, .real).toSeconds(), @intCast(pid));
}

fn at(seconds: i64, pid: u32) [31]u8 {
    var generator = @import("lrand.zig").init((seconds << 16) | @as(i64, pid));
    var buf: [31]u8 = undefined;
    @memcpy(buf[0..5], "upas-");
    for (buf[5..]) |*ch| {
        // lib9 nrand(26) rejects values through MASK % 26 inclusive.
        var n = generator.next();
        while (n <= 0x7fffffff % 26) n = generator.next();
        ch.* = 'a' + @as(u8, @intCast(n % 26));
    }
    return buf;
}

test "marshal and libhttpd MIME boundaries use Plan 9 srand and nrand" {
    for ([_]struct { i64, u32, []const u8 }{
        .{ 0, 0, "upas-nbzzzgrpkpawamxdkhvuozrkzv" },
        .{ 1, 42, "upas-zrkhjeatfwijdqcxvlufhgoumj" },
        .{ 1700000000, 12345, "upas-jbbjykaofionkkxwkzeqborngu" },
        .{ 1800000000, 65537, "upas-fkwudmsawqlzwqwxxppqtmtpyw" },
        .{ 0, 1, "upas-qqweguwraiorbajxllhrbaodjm" },
        .{ 1716058201, 123456, "upas-edkquibihuirhkzfrvibbojjzs" },
    }) |case| try std.testing.expectEqualStrings(case[2], &at(case[0], case[1]));
}
