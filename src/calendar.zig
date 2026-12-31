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
        const civil = Civil.fromSeconds(now, Zone.local(io, zone_path, now));
        if (args.len == 0) month = civil.month;
        break :blk std.math.cast(usize, civil.year) orelse 0;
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

const weekdays = [_]Str{ "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" };

const Civil = struct {
    year: i64,
    month: usize,
    day: u8,
    weekday: usize,
    time: epoch.DaySeconds,

    fn fromSeconds(utc: i64, zone: Zone) Civil {
        // Shift into one complete Gregorian cycle to handle negative timestamps.
        const local = @as(i128, utc) + zone.offset;
        const cycle = 146097 * 86400;
        const within = epoch.EpochSeconds{ .secs = @intCast(@mod(local, cycle)) };
        const yd = within.getEpochDay().calculateYearDay();
        const md = yd.calculateMonthDay();
        return .{
            .year = @intCast(@divFloor(local, cycle) * 400 + yd.year),
            .month = md.month.numeric(),
            .day = md.day_index + 1,
            .weekday = @intCast((within.getEpochDay().day + 4) % 7),
            .time = within.getDaySeconds(),
        };
    }
};

fn secondsArgument(s: Str) i64 {
    var digits = std.mem.trimStart(u8, s, " \t\n\r");
    const negative = std.mem.startsWith(u8, digits, "-");
    if (negative or std.mem.startsWith(u8, digits, "+")) digits = digits[1..];
    var base: u8 = 10;
    if (std.mem.startsWith(u8, digits, "0")) {
        base = 8;
        if (digits.len >= 2 and std.ascii.toLower(digits[1]) == 'x') {
            base = 16;
            digits = digits[2..];
        }
    }
    var result: u64 = 0;
    for (digits) |c| {
        const d = std.fmt.charToDigit(c, base) catch break;
        result = result *| base +| d;
    }
    return @bitCast(if (negative) 0 -% result else result);
}

pub fn date(io: Io, zone_path: ?Str, argv: Args, out: *Io.Writer) !u8 {
    var args = argv;
    var gmt = false;
    var as_number = false;
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        const flag = args[0];
        args = args[1..];
        if (std.mem.eql(u8, flag, "--")) break;
        for (flag[1..]) |c| switch (c) {
            'u' => gmt = true,
            'n' => as_number = true,
            else => {
                std.debug.print("usage: date [-un] [seconds]\n", .{});
                return 1;
            },
        };
    }
    const now = if (args.len == 1) secondsArgument(args[0]) else Io.Timestamp.now(io, .real).toSeconds();
    if (as_number) {
        try out.print("{d}\n", .{now});
        return 0;
    }
    const zone: Zone = if (gmt) .{} else Zone.local(io, zone_path, now);
    const civil = Civil.fromSeconds(now, zone);
    // lib9's asctime emits only 19xx or 20xx, even for post-2099 dates.
    const year = @as(i64, if (civil.year >= 2000) 2000 else 1900) + @mod(civil.year, 100);
    try out.print("{s} {s} {d:>2} {d:0>2}:{d:0>2}:{d:0>2} {s} {d}\n", .{
        weekdays[civil.weekday], months[civil.month - 1][0..3], civil.day, civil.time.getHoursIntoDay(), civil.time.getMinutesIntoHour(), civil.time.getSecondsIntoMinute(), zone.name, year,
    });
    return 0;
}

test "date accepts base prefixes, pre-epoch and leap day timestamps" {
    const cases = [_]struct { Args, Str }{
        .{ &.{ "-n", "0x123" }, "291\n" },
        .{ &.{ "-u", "--", "-1" }, "Wed Dec 31 23:59:59 GMT 1969\n" },
        .{ &.{ "-u", "951782400" }, "Tue Feb 29 00:00:00 GMT 2000\n" },
        .{ &.{ "-u", "4294967295" }, "Sun Feb  7 06:28:15 GMT 2006\n" },
    };
    for (cases) |case| {
        var buf: [128]u8 = undefined;
        var out = Io.Writer.fixed(&buf);
        try std.testing.expectEqual(0, try date(std.testing.io, null, case[0], &out));
        try std.testing.expectEqualStrings(case[1], out.buffered());
    }
}
