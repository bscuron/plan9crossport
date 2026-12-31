// Plan 9 rune I/O. See LICENSE.utf for the upstream UTF notice.
const std = @import("std");
const Io = std.Io;
const properties = @import("runetype.zig");
pub const tolowerrune = properties.tolowerrune;
pub const toupperrune = properties.toupperrune;
pub const totitlerune = properties.totitlerune;
pub const isalpharune = properties.isalpharune;
pub const isspacerune = properties.isspacerune;
pub const isupperrune = properties.isupperrune;
pub const islowerrune = properties.islowerrune;
pub const istitlerune = properties.istitlerune;

pub const Rune = struct { value: u21, width: u3 };
pub const max = 0x10ffff;
const bad = Rune{ .value = 0xfffd, .width = 1 };

// fullrune waits for this many bytes even for an invalid lead byte.
pub fn required(first: u8) u3 {
    return switch (first) {
        0...0x7f => 1,
        0x80...0xdf => 2,
        0xe0...0xef => 3,
        else => 4,
    };
}
pub fn decode(bytes: []const u8) ?Rune {
    if (bytes.len == 0) return null;
    const n = std.unicode.utf8ByteSequenceLength(bytes[0]) catch return bad;
    if (n > bytes.len) return bad;
    // The Plan 9 library accepts surrogate values as individual runes.
    return .{ .value = std.unicode.wtf8Decode(bytes[0..n]) catch return bad, .width = n };
}
pub fn read(reader: *Io.Reader) !?Rune {
    const lead = reader.peekByte() catch |err| if (err == error.EndOfStream) return null else return err;
    const bytes = reader.peek(required(lead)) catch |err| if (err == error.EndOfStream) return null else return err;
    const rune = decode(bytes).?;
    reader.toss(rune.width);
    return rune;
}
pub fn write(out: *Io.Writer, value: u21) !void {
    var buf: [4]u8 = undefined;
    const n = std.unicode.wtf8Encode(if (value > max) 0xfffd else value, &buf) catch unreachable;
    try out.writeAll(buf[0..n]);
}
test "invalid leads consume one byte and incomplete stream tails stop" {
    var input = Io.Reader.fixed("\x80a\xed\xa0\x80\xe2\x82");
    try std.testing.expectEqual(bad, (try read(&input)).?);
    try std.testing.expectEqual('a', (try read(&input)).?.value);
    try std.testing.expectEqual(0xd800, (try read(&input)).?.value);
    try std.testing.expect((try read(&input)) == null);
    try std.testing.expectEqual(bad, decode("\xe2\x82").?);
}
