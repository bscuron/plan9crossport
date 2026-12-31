const std = @import("std");
const Str = []const u8;

// C atof consumes the longest valid prefix and accepts hexadecimal
// significands. Zig's parser otherwise accepts underscores and needs the
// whole string, so delimit the token before converting it.
pub fn atof(input: Str) f64 {
    const s = std.mem.trimStart(u8, input, &std.ascii.whitespace);
    const body = std.mem.trimStart(u8, s, "+-");
    if (std.ascii.startsWithIgnoreCase(body, "inf") or std.ascii.startsWithIgnoreCase(body, "nan")) return std.math.nan(f64);
    return std.fmt.parseFloat(f64, prefix(s, true)) catch 0;
}

// Scan a single number, leaving an incomplete exponent for a following
// graph label. The reference scanf accepts only decimal significands.
pub fn prefix(s: Str, allow_hex: bool) Str {
    if (s.len == 0) return s;
    var i: usize = @intFromBool(s[0] == '-' or s[0] == '+');
    const hex = allow_hex and std.ascii.startsWithIgnoreCase(s[i..], "0x");
    if (hex) i += 2;
    var dot = false;
    while (i < s.len) : (i += 1) {
        if (if (hex) std.ascii.isHex(s[i]) else std.ascii.isDigit(s[i])) continue;
        if (s[i] != '.' or dot) break;
        dot = true;
    }
    const marker: u8 = if (hex) 'p' else 'e';
    if (i < s.len and std.ascii.toLower(s[i]) == marker) {
        var j = i + 1;
        if (j < s.len and (s[j] == '+' or s[j] == '-')) j += 1;
        if (j < s.len and std.ascii.isDigit(s[j])) {
            while (j < s.len and std.ascii.isDigit(s[j])) j += 1;
            i = j;
        }
    }
    return s[0..i];
}
