// Shared decoder for UTF ditroff streams. Text motion, font selection and
// drawing semantics are handled by the PostScript or raster output device.
const std = @import("std");
const utf = @import("utf.zig");
const Str = []const u8;
pub fn trim(s: Str) Str {
    return std.mem.trimStart(u8, s, " \t\r");
}
pub fn word(s: *Str) Str {
    s.* = trim(s.*);
    const n = std.mem.findAny(u8, s.*, " \t\r") orelse s.len;
    const value = s.*[0..n];
    s.* = s.*[n..];
    return value;
}
pub fn number(s: *Str) !i64 {
    s.* = trim(s.*);
    var i: usize = if (s.len != 0 and (s.*[0] == '-' or s.*[0] == '+')) 1 else 0;
    while (i < s.len and std.ascii.isDigit(s.*[i])) i += 1;
    const n = try std.fmt.parseInt(i32, s.*[0..i], 10);
    s.* = s.*[i..];
    return n;
}
pub fn rune(s: *Str) !Str {
    const r = utf.decode(s.*) orelse return error.MissingCharacter;
    const code = s.*[0..r.width];
    s.* = s.*[r.width..];
    return code;
}
pub fn convert(d: anytype, input: Str) !void {
    try records(d, input);
    try d.endPage();
}

/// Process complete input lines, leaving the current page open until the
/// next page header or an explicit endPage at EOF.
pub fn records(d: anytype, input: Str) !void {
    var lines = std.mem.splitScalar(u8, input, '\n');
    while (lines.next()) |line| {
        var rest = line;
        while (rest.len != 0) {
            const op = rest[0];
            rest = rest[1..];
            switch (op) {
                's' => d.size = try number(&rest),
                'f' => try d.select(try number(&rest)),
                'c' => try d.glyph(try rune(&rest)),
                'C' => try d.glyph(word(&rest)),
                'N' => try d.numeric(try number(&rest)),
                '0'...'9' => {
                    if (rest.len == 0 or !std.ascii.isDigit(rest[0])) return error.InvalidMovement;
                    try d.move((op - '0') * 10 + rest[0] - '0');
                    rest = rest[1..];
                    try d.glyph(try rune(&rest));
                },
                'h' => try d.move(try number(&rest)),
                'v', 'H', 'V' => try d.motion(op, try number(&rest)),
                'p' => try d.startPage(try number(&rest)),
                'w', ' ', '\t', '\r' => {},
                'x' => {
                    try d.control(rest);
                    break;
                },
                'D' => {
                    try d.drawing(rest);
                    break;
                },
                'n', '#' => break,
                else => return error.UnknownTroffFunction,
            }
        }
    }
}
