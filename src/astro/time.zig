const std = @import("std");
const calendar = @import("../calendar.zig");
const utf = @import("../utf.zig");
const Writer = std.Io.Writer;
const Str = []const u8;
const Date = [5]f64;
const unit = [_]Str{ "zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten", "eleven", "twelve", "thirteen", "fourteen", "fifteen", "sixteen", "seventeen", "eighteen", "nineteen" };
const decade = [_]Str{ "twenty", "thirty", "forty", "fifty", "sixty", "seventy", "eighty", "ninety" };
fn number(out: *Writer, n: usize) !void {
    if (n >= 100) return out.print("{d} ", .{n});
    if (n >= 20) {
        try out.print("{s} ", .{decade[n / 10 - 2]});
        if (n % 10 == 0) return;
    }
    try out.print("{s} ", .{unit[if (n >= 20) n % 10 else n]});
}
pub const Clock = struct {
    tz: Str = "",
    native_zone: ?std.Io = null,
    name: [3]u8 = "GMT".*,
    speak: bool = false,

    pub fn day(clock: *Clock, t: Date) f64 {
        const starts = [_]f64{ 0, 31, 59, 90, 120, 151, 181, 212, 243, 273, 304, 334 };
        const m = @trunc(t[1]) - 1;
        const month: usize = @intFromFloat(@mod(m, 12));
        var y = t[0] + @floor(m / 12);
        var d = t[2];
        if (y < 0) y += 1;
        y += 4712;
        if (@mod(y, 4) == 0 and month >= 2) d += 1;
        y = y * 365 + @floor((y + 3) / 4) + starts[month] + d - 1;
        if (y > 2361232) y -= @floor((y - 1794167) / 36524.220) - @floor((y - 1721117) / 146100);
        y += t[3] / 24 + t[4] / 1440 - 2415020.5;
        clock.name = "GMT".*;
        const seconds = (y - 25567.5) * 86400;
        if ((clock.tz.len != 0 or clock.native_zone != null) and seconds >= 0 and seconds <= 2.1e9) {
            const zone = if (clock.native_zone) |io| calendar.Zone.local(io, null, @intFromFloat(seconds)) else calendar.Zone.lookup(clock.tz, @intFromFloat(seconds));
            clock.name = zone.name;
            y -= @as(f64, @floatFromInt(zone.offset)) / 86400;
        }
        return y;
    }
    // Invert the forward conversion one field at a time, including the 1752 gap.
    fn setup(clock: *Clock, d: f64) Date {
        var t = Date{ @floor(1900 + d / 365.24220), 1, 1, 0, 0 };
        for (0..3) |i| {
            t[i] += 1;
            while (d >= clock.day(t)) t[i] += 1;
            t[i] -= 1;
            while (d < clock.day(t)) t[i] -= 1;
            const rem = d - clock.day(t);
            if (i == 0) t[1] = @floor(1 + rem / 30);
            if (i == 1) t[2] = @floor(1 + rem);
        }
        const hours = (d - clock.day(t)) * 24;
        t[3] = @floor(hours);
        t[4] = (hours - t[3]) * 60;
        _ = clock.day(t);
        return t;
    }
    pub fn date(clock: *Clock, out: *Writer, d: f64) !void {
        const t = clock.setup(d);
        const m: usize = @intFromFloat(t[1]);
        const n: usize = @intFromFloat(t[2]);
        if (clock.speak) {
            try out.print("{s} ", .{calendar.months[m - 1]});
            try number(out, n);
            return out.writeAll("...");
        }
        const y: i64 = @intFromFloat(t[0]);
        if (y < 0) try out.print("{d:>4}", .{y}) else try out.print("{d:>4}", .{@abs(y)});
        try out.print(" {d:>2} {d:>2}", .{ m, n });
    }
    pub fn time(clock: *Clock, out: *Writer, d: f64) !void {
        const t = clock.setup(if (clock.speak) d + 0.5 / 1440.0 else d);
        const h: usize = @intFromFloat(t[3]);
        const m: usize = @intFromFloat(t[4]);
        const s: usize = @intFromFloat((t[4] - @floor(t[4])) * 60);
        if (clock.speak) {
            const ampm: Str = if (h >= 12) "PM" else "AM";
            try number(out, if (h % 12 == 0) 12 else h % 12);
            if (m == 0) return out.print("{s} exactly ...", .{ampm});
            if (m < 10) try out.writeAll("O ");
            try number(out, m);
            return out.print("{s} ...", .{ampm});
        }
        // ptime limits the zone to complete runes in the first three
        // bytes, stopping at the NUL padding of short abbreviations.
        try out.print("{d:0>2}:{d:0>2}:{d:0>2} {f}", .{ h, m, s, utf.fmtString(&clock.name) });
    }
};
test "Plan 9 astro epoch and clock" {
    var clock = Clock{};
    const d = clock.day(.{ 2024, 4, 8, 18, 0 });
    try std.testing.expectEqual(45389.25, d);
    try std.testing.expectEqual(Date{ 2024, 4, 8, 18, 0 }, clock.setup(d));
}
