// Fixed-width byte fields in a portable ar archive.
const std = @import("std");
pub const ARMAG = "!<arch>\n";
pub const SARMAG = ARMAG.len;
pub const ARFMAG = "`\n";
pub const SARNAME = 16;
pub const Header = extern struct {
    name: [SARNAME]u8,
    date: [12]u8,
    uid: [6]u8,
    gid: [6]u8,
    mode: [8]u8,
    size: [10]u8,
    fmag: [2]u8,

    pub fn length(self: Header) !u64 {
        if (!std.mem.eql(u8, &self.fmag, ARFMAG)) return error.InvalidHeader;
        return std.fmt.parseInt(u64, std.mem.trim(u8, &self.size, " "), 10);
    }
};
pub const SAR_HDR = @sizeOf(Header);

test "ar member size and end marker" {
    try std.testing.expectEqual(60, SAR_HDR);
    var h = std.mem.zeroes(Header);
    h.size = "123       ".*;
    h.fmag = ARFMAG.*;
    try std.testing.expectEqual(123, try h.length());
    h.fmag[0] = 0;
    try std.testing.expectError(error.InvalidHeader, h.length());
}
