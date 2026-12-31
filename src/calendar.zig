const std = @import("std");
const Io = std.Io;
const epoch = std.time.epoch;
const Str = []const u8;
const Args = []const [:0]const u8;
const months = [_]Str{ "January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December" };
const heading = " S  M Tu  W Th  F  S";

const Zone = struct {
    offset: i32 = 0,
    name: [3]u8 = "GMT".*,

    fn local(io: Io, path: ?Str, seconds: i64) Zone {
        var buf: [65536]u8 = undefined;
        const data = Io.Dir.cwd().readFile(io, path orelse "/etc/localtime", &buf) catch return .{};
        return lookup(data, seconds);
    }

    // Like lib9, use the initial block of 32-bit transitions in TZif v1 and v2.
    fn lookup(data: Str, seconds: i64) Zone {
        if (data.len < 44 or !std.mem.startsWith(u8, data, "TZif") or (data[4] != 0 and data[4] != '2')) return .{};
        const times: usize = std.mem.readInt(u32, data[32..36], .big);
        const types: usize = std.mem.readInt(u32, data[36..40], .big);
        const chars: usize = std.mem.readInt(u32, data[40..44], .big);
        if (times > (data.len - 44) / 5) return .{};
        const records = data[44 + times * 5 ..];
        if (types > records.len / 6 or chars > records.len - types * 6) return .{};
        var i: usize = 0;
        while (i < times and std.mem.readInt(i32, data[44 + 4 * i ..][0..4], .big) <= seconds) i += 1;
        if (i == 0) return .{};
        const index: usize = data[44 + 4 * times + i - 1];
        if (index >= types) return .{};
        const record = records[index * 6 ..][0..6];
        const name_index: usize = record[5];
        if (name_index + 3 > chars) return .{};
        return .{ .offset = std.mem.readInt(i32, record[0..4], .big), .name = records[types * 6 + name_index ..][0..3].* };
    }
};

fn monthNumber(s: Str) usize {
    if (std.mem.eql(u8, s, "sept")) return 9;
    for (months, 1..) |name, n| {
        if ((s.len == 3 or s.len == name.len) and std.ascii.isLower(s[0]) and std.ascii.eqlIgnoreCase(s, name[0..s.len]) and std.mem.eql(u8, s[1..], name[1..s.len])) return n;
    }
    return numeric(s);
}

fn numeric(s: Str) usize {
    if (std.mem.findNone(u8, s, "0123456789") != null) return 0;
    return std.fmt.parseInt(u16, s, 10) catch 0;
}

fn jan1(y: usize) usize {
    var d = 4 + y + (y + 3) / 4;
    if (y > 1800) d = d - (y - 1701) / 100 + (y - 1601) / 400;
    if (y > 1752) d += 3;
    return d % 7;
}

fn quarter(out: *Io.Writer, year: usize, first: usize, count: usize) !void {
    var lengths = [_]usize{ 31, 29, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
    if ((jan1(year + 1) + 7 - jan1(year)) % 7 == 1) lengths[1] = 28;
    // Britain advanced straight from September 2 to September 14 in 1752.
    if (year == 1752) lengths[8] = 19;
    var rows: [6][72]u8 = @splat(@splat(' '));
    var weekday = jan1(year);
    for (lengths[0..first]) |n| weekday += n;
    for (lengths[first..][0..count], 0..) |length, col| {
        if (col != 0) try out.writeAll("   ");
        try out.writeAll(heading);
        weekday %= 7;
        for (1..length + 1) |n| {
            const day: u8 = @intCast(if (length == 19 and n >= 3) n + 11 else n);
            const row = &rows[weekday / 7];
            const pos = col * 23 + 3 * (weekday % 7);
            if (day > 9) row[pos] = '0' + day / 10;
            row[pos + 1] = '0' + day % 10;
            weekday += 1;
        }
    }
    try out.writeByte('\n');
    for (&rows) |*row| try out.print("{s}\n", .{std.mem.trimEnd(u8, row, " ")});
}

pub fn cal(io: Io, zone_path: ?Str, args: Args, out: *Io.Writer) !u8 {
    if (args.len > 2) {
        std.debug.print("usage: cal [month] [year]\n", .{});
        return 1;
    }
    var month: usize = if (args.len == 0) 0 else monthNumber(args[0]);
    const whole = args.len == 1 and (month == 0 or month > 12);
    const year: usize = if (args.len == 2 or whole) numeric(args[args.len - 1]) else blk: {
        const now = Io.Timestamp.now(io, .real).toSeconds();
        const local = now + Zone.local(io, zone_path, now).offset;
        const date = (epoch.EpochSeconds{ .secs = @intCast(@max(0, local)) }).getEpochDay().calculateYearDay();
        if (args.len == 0) month = date.calculateMonthDay().month.numeric();
        break :blk date.year;
    };
    if (year < 1 or year > 9999 or (!whole and (month < 1 or month > 12))) {
        try out.writeAll("cal: bad argument\n");
        return 1;
    }
    if (whole) {
        try out.print("\n\n\n                                {d}\n\n", .{year});
        for (0..4) |q| {
            const i = q * 3;
            try out.print("         {s}                    {s}                    {s}\n", .{ months[i][0..3], months[i + 1][0..3], months[i + 2][0..3] });
            try quarter(out, year, i, 3);
        }
        try out.writeAll("\n\n\n");
    } else {
        try out.print("   {s} {d}\n", .{ months[month - 1], year });
        try quarter(out, year, month - 1, 1);
    }
    return 0;
}

test "calendar skips eleven days at the change to Gregorian dates" {
    var buf: [256]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    try std.testing.expectEqual(0, try cal(std.testing.io, null, &.{ "sept", "1752" }, &out));
    try std.testing.expectEqualStrings("   September 1752\n" ++ heading ++ "\n       1  2 14 15 16\n17 18 19 20 21 22 23\n24 25 26 27 28 29 30\n\n\n\n", out.buffered());
}
