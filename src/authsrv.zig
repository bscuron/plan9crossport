// Fixed-width, unencrypted record layout in libauthsrv/conv{TR2M,M2TR}.c.
const std = @import("std");
pub const ANAMELEN = 28;
pub const DOMLEN = 48;
pub const CHALLEN = 8;
pub const TICKREQLEN = 1 + 3 * ANAMELEN + DOMLEN + CHALLEN;

pub const Ticketreq = extern struct {
    type: u8 = 0,
    authid: [ANAMELEN]u8 = @splat(0),
    authdom: [DOMLEN]u8 = @splat(0),
    chal: [CHALLEN]u8 = @splat(0),
    hostid: [ANAMELEN]u8 = @splat(0),
    uid: [ANAMELEN]u8 = @splat(0),
};

comptime {
    std.debug.assert(@sizeOf(Ticketreq) == TICKREQLEN);
    std.debug.assert(@alignOf(Ticketreq) == 1);
}

/// Preserve the full fixed-width fields, including bytes after embedded NULs.
pub fn convTR2M(req: *const Ticketreq, dest: []u8) !usize {
    if (dest.len < TICKREQLEN) return error.NoSpaceLeft;
    @memmove(dest[0..TICKREQLEN], std.mem.asBytes(req));
    return TICKREQLEN;
}

pub fn convM2TR(src: []const u8) !Ticketreq {
    if (src.len < TICKREQLEN) return error.Truncated;
    var req: Ticketreq = undefined;
    @memcpy(std.mem.asBytes(&req), src[0..TICKREQLEN]);
    req.authid[ANAMELEN - 1] = 0;
    req.authdom[DOMLEN - 1] = 0;
    req.hostid[ANAMELEN - 1] = 0;
    req.uid[ANAMELEN - 1] = 0;
    return req;
}

pub fn nvcsum(bytes: []const u8) u8 {
    var sum: u8 = 9;
    for (bytes) |byte| sum +%= byte;
    return sum;
}

test "libauthsrv terminates names only when decoding and leaves binary data intact" {
    const t = std.testing;
    var raw: [142]u8 = undefined;
    for (&raw, 0..) |*byte, i| byte.* = @intCast(i);
    const decoded = try convM2TR(&raw);
    try t.expectEqualSlices(u8, raw[77..85], &decoded.chal);
    var result: [142]u8 = @splat(255);
    try t.expectEqual(141, try convTR2M(&decoded, &result));
    for ([_]usize{ 28, 76, 112, 140 }) |i| raw[i] = 0;
    try t.expectEqualSlices(u8, raw[0..141], result[0..141]);
    try t.expectEqual(255, result[141]);
    try t.expectEqual(9, nvcsum(""));
    try t.expectEqual(10, nvcsum(&.{ 255, 2 }));
    for (0..141) |i| {
        try t.expectError(error.Truncated, convM2TR(raw[0..i]));
        try t.expectError(error.NoSpaceLeft, convTR2M(&decoded, result[0..i]));
    }
}
