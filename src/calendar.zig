const std = @import("std");
const Io = std.Io;
const epoch = std.time.epoch;
const strtol = @import("strtol.zig");
const Str = []const u8;
const Args = []const [:0]const u8;
pub const months = [_]Str{ "January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December" };
const heading = " S  M Tu  W Th  F  S";

pub const Zone = struct {
    offset: i32 = 0,
    name: [3]u8 = "GMT".*,

    pub fn local(io: Io, path: ?Str, seconds: i64) Zone {
        return resolve(io, path, seconds, false);
    }
    fn resolve(io: Io, path: ?Str, seconds: i64, wall: bool) Zone {
        if (@import("builtin").os.tag == .windows and path == null) {
            const zone = @import("winzone.zig").localTime(seconds) orelse return .{};
            if (wall) return local(io, path, seconds -| zone.offset);
            return .{ .offset = zone.offset, .name = zone.name };
        }
        var buf: [65536]u8 = undefined;
        const data = Io.Dir.cwd().readFile(io, path orelse "/etc/localtime", &buf) catch return .{};
        return lookupTime(data, seconds, wall);
    }

    // Like lib9, use the initial block of 32-bit transitions in TZif v1 and v2.
    pub fn lookup(data: Str, seconds: i64) Zone {
        return lookupTime(data, seconds, false);
    }

    fn transition(data: Str, i: usize) i64 {
        return @max(0, std.mem.readInt(i32, data[44 + 4 * i ..][0..4], .big));
    }

    fn lookupTime(data: Str, seconds: i64, wall: bool) Zone {
        // lib9 gett4 maps all pre-epoch transitions to time zero.
        if (seconds < 0) return .{};
        if (data.len < 44 or !std.mem.startsWith(u8, data, "TZif") or (data[4] != 0 and data[4] != '2')) return .{};
        const times: usize = std.mem.readInt(u32, data[32..36], .big);
        const types: usize = std.mem.readInt(u32, data[36..40], .big);
        const chars: usize = std.mem.readInt(u32, data[40..44], .big);
        if (times > (data.len - 44) / 5) return .{};
        const records = data[44 + times * 5 ..];
        if (types > records.len / 6 or chars > records.len - types * 6) return .{};
        var i: usize = 0;
        while (i < times and transition(data, i) <= seconds) i += 1;
        if (i == 0) return .{};
        // tm2sec starts from the unadjusted wall time, then checks the
        // adjacent transition using the current offset and strict bounds.
        if (wall) {
            const initial: usize = data[44 + 4 * times + i - 1];
            if (initial >= types) return .{};
            const offset = std.mem.readInt(i32, records[initial * 6 ..][0..4], .big);
            if (offset > 0 and i > 1 and transition(data, i - 1) + offset > seconds) i -= 1 else if (offset < 0 and i < times and transition(data, i) + offset < seconds) i += 1;
        }
        const index: usize = data[44 + 4 * times + i - 1];
        if (index >= types) return .{};
        const record = records[index * 6 ..][0..6];
        const name_index: usize = record[5];
        if (name_index >= chars) return .{};
        const label = std.mem.sliceTo(records[types * 6 + name_index ..][0 .. chars - name_index], 0);
        var name: [3]u8 = @splat(0);
        const n = @min(label.len, name.len);
        @memcpy(name[0..n], label[0..n]);
        return .{ .offset = std.mem.readInt(i32, record[0..4], .big), .name = name };
    }
};

// cal.c uses a negative dictionary value for month names. It builds
// numeric arguments one decimal digit at a time in a 32-bit int.
fn calNumber(s: Str) i32 {
    if (std.mem.eql(u8, s, "sept")) return -9;
    for (months, 1..) |name, n| {
        if ((s.len == 3 or s.len == name.len) and
            s[0] == std.ascii.toLower(name[0]) and std.mem.eql(u8, s[1..], name[1..s.len]))
            return -@as(i32, @intCast(n));
    }
    var value: i32 = 0;
    for (s) |c| {
        if (!std.ascii.isDigit(c)) return 0;
        value = value *% 10 +% (c - '0');
    }
    return value;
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

fn calZone(io: Io, path: ?Str, seconds: i64) Zone {
    if (@import("builtin").os.tag == .windows and path == null) return Zone.local(io, path, seconds);
    const file = Io.Dir.cwd().openFile(io, path orelse "/etc/localtime", .{}) catch return .{};
    defer file.close(io);
    var buf: [65536]u8 = undefined;
    var reader = file.reader(io, &.{});
    const n = reader.interface.readSliceShort(&buf) catch return .{};
    if (n < buf.len or !std.mem.startsWith(u8, &buf, "TZif")) return Zone.lookup(buf[0..n], seconds);

    // A long transition history can push the type and abbreviation
    // tables past the buffer. Only lib9's initial 32-bit block is used.
    const times: u64 = std.mem.readInt(u32, buf[32..36], .big);
    const types: u64 = std.mem.readInt(u32, buf[36..40], .big);
    const chars: u64 = std.mem.readInt(u32, buf[40..44], .big);
    const need = std.math.cast(usize, 44 + times * 5 + types * 6 + chars) orelse return .{};
    if (need <= n) return Zone.lookup(&buf, seconds);
    if (need > (file.length(io) catch return .{})) return .{};
    const data = std.heap.page_allocator.alloc(u8, need) catch return .{};
    defer std.heap.page_allocator.free(data);
    @memcpy(data[0..n], &buf);
    reader.interface.readSliceAll(data[n..]) catch return .{};
    return Zone.lookup(data, seconds);
}

pub fn cal(io: Io, zone_path: ?Str, args: Args, out: *Io.Writer) !u8 {
    if (args.len > 2) {
        std.debug.print("usage: cal [month] [year]\n", .{});
        return 1;
    }
    const first = if (args.len == 0) 0 else calNumber(args[0]);
    var month: usize = @abs(first);
    const whole = args.len == 1 and (month == 0 or month > 12);
    const year: usize = if (args.len == 2 or whole)
        @intCast(@max(0, if (whole) first else calNumber(args[1])))
    else blk: {
        const now = Io.Timestamp.now(io, .real).toSeconds();
        const civil = Civil.fromSeconds(now, calZone(io, zone_path, now));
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

test "cal treats month names and decimal arguments as signed 32-bit values" {
    const t = std.testing;
    try t.expectEqual(-9, calNumber("sept"));
    try t.expectEqual(0, calNumber("September"));
    try t.expectEqual(10, calNumber("010"));
    try t.expectEqual(0, calNumber("0x10"));
    try t.expectEqual(-1, calNumber("4294967295"));
    try t.expectEqual(2024, calNumber("4294969320"));
    try t.expectEqual(1, calNumber("18446744073709551617"));
    var buf: [256]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    try t.expectEqual(0, try cal(t.io, null, &.{ "4294967295", "4294969320" }, &out));
    try t.expect(std.mem.startsWith(u8, out.buffered(), "   January 2024\n"));
    out.end = 0;
    try t.expectEqual(1, try cal(t.io, null, &.{ "jan", "4294967295" }, &out));
    try t.expectEqualStrings("cal: bad argument\n", out.buffered());
}

test "calendar skips eleven days at the change to Gregorian dates" {
    var buf: [256]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    try std.testing.expectEqual(0, try cal(std.testing.io, null, &.{ "sept", "1752" }, &out));
    try std.testing.expectEqualStrings("   September 1752\n" ++ heading ++ "\n       1  2 14 15 16\n17 18 19 20 21 22 23\n24 25 26 27 28 29 30\n\n\n\n", out.buffered());
}

const weekdays = [_]Str{ "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" };

pub const Civil = struct {
    year: i64,
    month: usize,
    day: u8,
    weekday: usize,
    yearday: u9,
    time: epoch.DaySeconds,

    pub fn localTime(io: Io, path: ?Str, stamp: i64) Civil {
        return fromSeconds(stamp, Zone.local(io, path, stamp));
    }

    pub fn fromSeconds(utc: i64, zone: Zone) Civil {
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
            .yearday = yd.day,
            .weekday = @intCast((within.getEpochDay().day + 4) % 7),
            .time = within.getDaySeconds(),
        };
    }
};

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
    const now: i64 = if (args.len == 1) @bitCast(strtol.number(args[0], false).value) else Io.Timestamp.now(io, .real).toSeconds();
    if (as_number) {
        try out.print("{d}\n", .{now});
        return 0;
    }
    const zone: Zone = if (gmt) .{} else Zone.local(io, zone_path, now);
    return formatDate(now, zone, out);
}

pub fn writeDate(io: Io, zone_path: ?Str, now: i64, out: *Io.Writer) !void {
    _ = try formatDate(now, Zone.local(io, zone_path, now), out);
}

/// lib9 uses zero-based months and days of year, and years since 1900.
pub const Tm = struct {
    sec: i32 = 0,
    min: i32 = 0,
    hour: i32 = 0,
    mday: i32 = 0,
    mon: i32 = 0,
    year: i64 = 0,
    wday: i32 = 0,
    yday: i32 = 0,
    zone: [4]u8 = "GMT\x00".*,
    tzoff: i32 = 0,

    pub fn fromSeconds(stamp: i64, zone: Zone) Tm {
        const civil = Civil.fromSeconds(stamp, zone);
        return .{
            .sec = civil.time.getSecondsIntoMinute(),
            .min = civil.time.getMinutesIntoHour(),
            .hour = civil.time.getHoursIntoDay(),
            .mday = civil.day,
            .mon = @intCast(civil.month - 1),
            .year = civil.year - 1900,
            .wday = @intCast(civil.weekday),
            .yday = civil.yearday,
            .zone = zone.name ++ .{0},
            .tzoff = zone.offset,
        };
    }
};

pub fn gmtime(stamp: i64) Tm {
    return Tm.fromSeconds(stamp, .{});
}

pub fn localtime(io: Io, path: ?Str, stamp: i64) Tm {
    return Tm.fromSeconds(stamp, Zone.local(io, path, stamp));
}

fn leapsThrough(year: i128) i128 {
    return @divFloor(year, 4) - @divFloor(year, 100) + @divFloor(year, 400);
}

/// lib9 counts forward from 1970 even if the supplied year is earlier.
/// A zero mday selects yday. Only the literal zone GMT skips local lookup.
pub fn tm2sec(io: Io, path: ?Str, tm: Tm) !i64 {
    const year = @as(i128, tm.year) + 1900;
    var days: i128 = if (year > 1970) (year - 1970) * 365 + leapsThrough(year - 1) - leapsThrough(1969) else 0;
    if (tm.mday != 0) {
        if (tm.mon > 12) return error.InvalidMonth;
        const lengths = [_]u8{ 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
        for (lengths[0..@intCast(@max(0, tm.mon))]) |n| days += n;
        if (tm.mon > 1) days += leapsThrough(year) - leapsThrough(year - 1);
        days += @as(i128, tm.mday) - 1;
    } else days += tm.yday;
    var seconds = days * 86400 + @as(i128, tm.hour) * 3600 + @as(i128, tm.min) * 60 + tm.sec;
    if (!std.mem.eql(u8, std.mem.sliceTo(&tm.zone, 0), "GMT")) {
        const stamp = std.math.cast(i64, seconds) orelse return error.Overflow;
        seconds -= Zone.resolve(io, path, stamp, true).offset;
    }
    return std.math.cast(i64, @max(0, seconds)) orelse error.Overflow;
}

fn ctNumber(pair: *[2]u8, n: i64) void {
    pair[0] = if (n < 10) ' ' else @intCast('0' + @rem(@divTrunc(n, 10), 10));
    pair[1] = @intCast('0' + @rem(n, 10));
}

/// Copy the fixed 30-byte lib9 record, including bytes after a short zone.
pub fn asctime(buf: *[30]u8, tm: Tm) Str {
    buf.* = "Thu Jan 01 00:00:00 GMT 1970\n\x00".*;
    if (tm.wday >= 0 and tm.wday < 7) @memcpy(buf[0..3], weekdays[@intCast(tm.wday)]) else @memcpy(buf[0..3], "???");
    if (tm.mon >= 0 and tm.mon < 12) @memcpy(buf[4..7], months[@intCast(tm.mon)][0..3]) else @memcpy(buf[4..7], "???");
    ctNumber(buf[8..10], tm.mday);
    ctNumber(buf[11..13], @as(i64, tm.hour) + 100);
    ctNumber(buf[14..16], @as(i64, tm.min) + 100);
    ctNumber(buf[17..19], @as(i64, tm.sec) + 100);
    @memcpy(buf[20..23], tm.zone[0..3]);
    if (tm.year >= 100) @memcpy(buf[24..26], "20");
    ctNumber(buf[26..28], tm.year +% 100);
    return std.mem.sliceTo(buf, 0);
}

pub fn ctime(io: Io, path: ?Str, buf: *[30]u8, stamp: i64) Str {
    return asctime(buf, localtime(io, path, stamp));
}

pub fn formatDate(now: i64, zone: Zone, out: *Io.Writer) !u8 {
    var buf: [30]u8 = undefined;
    try out.writeAll(asctime(&buf, Tm.fromSeconds(now, zone)));
    return 0;
}

test "date accepts base prefixes, pre-epoch and leap day timestamps" {
    const cases = [_]struct { Args, Str }{
        .{ &.{ "-n", "0x123" }, "291\n" },
        .{ &.{ "-n", "\x0b123" }, "123\n" },
        .{ &.{ "-n", "--", "-18446744073709551617" }, "-1\n" },
        .{ &.{ "-u", "--", "-5059651971" }, "Fri Sep  1 05:07:09 GMT 19 9\n" },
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

test "TZif transitions before 1970 take effect at the epoch" {
    const t = std.testing;
    var data: [58]u8 = @splat(0);
    @memcpy(data[0..4], "TZif");
    data[35] = 1;
    data[39] = 1;
    data[43] = 3;
    std.mem.writeInt(i32, data[44..48], -3600, .big);
    std.mem.writeInt(i32, data[49..53], 3600, .big);
    @memcpy(data[55..57], "AB");
    try t.expectEqual(Zone{}, Zone.lookup(&data, -1));
    var buf: [64]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    try t.expectEqual(0, try formatDate(0, Zone.lookup(&data, 0), &out));
    try t.expectEqualStrings("Thu Jan  1 01:00:00 AB", out.buffered());
}

fn isMonth(s: Str, month: usize) bool {
    const name = months[month - 1];
    return std.ascii.eqlIgnoreCase(s, name[0..3]) or std.ascii.eqlIgnoreCase(s, name);
}

fn exactNumber(s: Str, value: usize) bool {
    return s.len != 0 and (s.len == 1 or s[0] != '0') and std.mem.findNone(u8, s, "0123456789") == null and numeric(s) == value;
}

fn matchYear(rest: Str, year: i64) bool {
    // -y tests immediately after one separator. A second separator or a
    // punctuation suffix prevents the following number from being a year.
    if (rest.len == 0) return false;
    const text = rest[1..];
    if (text.len == 0) return false;
    const end = std.mem.findNone(u8, text, "0123456789") orelse text.len;
    if (end == 0 or (end < text.len and text[end] != ' ' and text[end] != '\t')) return true;
    return exactNumber(text[0..end], @intCast(year)) or exactNumber(text[0..end], @intCast(@mod(year, 100)));
}

fn reminder(line: Str, day: Civil, check_year: bool) bool {
    var words = std.mem.tokenizeAny(u8, line, " \t");
    var prev: Str = "";
    while (words.next()) |word| {
        const matches = if (std.mem.cutScalar(u8, word, '/')) |parts|
            exactNumber(parts[0], day.month) and exactNumber(parts[1], day.day)
        else
            (isMonth(prev, day.month) and exactNumber(word, day.day)) or
                (exactNumber(prev, day.day) and isMonth(word, day.month));
        if (matches and (!check_year or matchYear(line[words.index..], day.year))) return true;
        prev = word;
    }
    return false;
}

fn patterns(out: *Io.Writer, day: Civil, check_year: bool) !void {
    var name: [32]u8 = undefined;
    const full = std.ascii.lowerString(&name, months[day.month - 1]);
    var buf: [64]u8 = undefined;
    const mo = if (full.len == 3) full else try std.fmt.bufPrint(&buf, "{s}({s})?", .{ full[0..3], full[3..] });
    var suffix: [128]u8 = undefined;
    const year: Str = if (check_year) try std.fmt.bufPrint(&suffix, "((({d}|{d})( |\t|$))|[^0-9]|([0-9]+[^0-9 \t]))", .{ day.year, @mod(day.year, 100) }) else "";
    try out.print("(^| |\t)(({s}( |\t)+)|({d}/)){d}( |\t|$){s}\n", .{ mo, day.month, day.day, year });
    try out.print("(^| |\t){d}( |\t)+({s})( |\t|$){s}\n", .{ day.day, mo, year });
}

fn usage() u8 {
    std.debug.print("usage: calendar [-y] [-d] [files ...]\n", .{});
    return 1;
}

pub fn calendar(io: Io, env: *const std.process.Environ.Map, argv: Args, out: *Io.Writer) !u8 {
    var args = argv;
    var check_year = false;
    var debug = false;
    var ahead: i32 = 0;
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        const flag = args[0];
        args = args[1..];
        if (std.mem.eql(u8, flag, "--")) break;
        for (flag[1..], 2..) |c, i| switch (c) {
            'y' => check_year = true,
            'd' => debug = true,
            'p' => {
                const s = if (i < flag.len) flag[i..] else blk: {
                    if (args.len == 0) return usage();
                    const arg = args[0];
                    args = args[1..];
                    break :blk arg;
                };
                ahead = strtol.atoi(s);
                break;
            },
            else => return usage(),
        };
    }
    const now = Io.Timestamp.now(io, .real).toSeconds();
    const zone_path = env.get("timezone");
    var dates: [5]Civil = undefined;
    var n: usize = 0;
    while (n < 4) {
        const t = now + @as(i64, @intCast(n)) * 86400;
        dates[n] = Civil.fromSeconds(t, Zone.local(io, zone_path, t));
        const weekday = dates[n].weekday;
        n += 1;
        if (n >= 2 and weekday != 0 and weekday != 6) break;
    }
    if (ahead != 0) {
        const t = now + (ahead *% 86400);
        dates[n] = Civil.fromSeconds(t, Zone.local(io, zone_path, t));
        n += 1;
    }
    if (debug) for (dates[0..n]) |day| try patterns(out, day, check_year);
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    for (0..@max(1, args.len)) |i| {
        const path: Str = if (args.len > 0) args[i] else try std.fmt.bufPrint(&path_buf, "{s}/lib/calendar", .{env.get("HOME") orelse ""});
        const file = Io.Dir.cwd().openFile(io, path, .{}) catch |err| {
            std.debug.print("calendar: can't open {s}: {s}\n", .{ path, @import("metadata.zig").errorText(err) });
            return 1;
        };
        defer file.close(io);
        var buf: [8192]u8 = undefined;
        var reader = file.readerStreaming(io, &buf);
        while (true) {
            // Brdline stops scanning this file when no full line fits in
            // the Biobuf, including an unterminated final line.
            const raw = reader.interface.takeSentinel('\n') catch |err| switch (err) {
                error.EndOfStream, error.StreamTooLong, error.ReadFailed => break,
            };
            const line = std.mem.sliceTo(raw, 0);
            for (dates[0..n]) |day| {
                if (reminder(line[0..@min(line.len, 1023)], day, check_year)) {
                    try @import("utf.zig").writeFmtString(out, line);
                    try out.writeByte('\n');
                    break;
                }
            }
        }
    }
    return 0;
}

test "calendar date boundaries, abbreviations, and year matching" {
    const day = Civil.fromSeconds(951782400, .{});
    try std.testing.expect(reminder("event 29 Feb 2000", day, true));
    try std.testing.expect(reminder("2/29 tomorrow", day, true));
    try std.testing.expect(reminder("FEBRUARY\t29", day, false));
    try std.testing.expect(!reminder("2/29 1996", day, true));
    try std.testing.expect(!reminder("02/29", day, false));
    try std.testing.expect(!reminder("Feb 29", day, true));
    try std.testing.expect(reminder("Feb 29  1996", day, true));
}

pub fn archiveTime(out: *Io.Writer, tz: Str, seconds: i64) !void {
    const c = Civil.fromSeconds(seconds, Zone.lookup(tz, seconds));
    try out.print("{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}", .{ @as(u32, @intCast(c.year)), c.month, c.day, c.time.getHoursIntoDay(), c.time.getMinutesIntoHour() });
}

pub fn fileTime(out: *Io.Writer, tz: Str, now: i64, seconds: i64) !void {
    const civil = Civil.fromSeconds(seconds, Zone.lookup(tz, seconds));
    try out.print("{s} {d:>2} ", .{ months[civil.month - 1][0..3], civil.day });
    if (seconds < now - 180 * 86400 or seconds > now + 86400) {
        try out.print(" {d:0>4}", .{@as(u32, @intCast(civil.year))});
    } else try out.print("{d:0>2}:{d:0>2}", .{ civil.time.getHoursIntoDay(), civil.time.getMinutesIntoHour() });
}

pub const DosTime = struct {
    time: u16,
    date: u16,

    pub fn pack(io: Io, path: ?Str, stamp: i64) DosTime {
        const c = Civil.fromSeconds(stamp, Zone.local(io, path, stamp));
        return .{
            .time = (@as(u16, c.time.getHoursIntoDay()) << 11) | (@as(u16, c.time.getMinutesIntoHour()) << 5) | (c.time.getSecondsIntoMinute() >> 1),
            .date = (@as(u16, @intCast(@mod(c.year - 1980, 128))) << 9) | (@as(u16, @intCast(c.month)) << 5) | c.day,
        };
    }

    pub fn seconds(d: DosTime, io: Io, path: ?Str) i64 {
        const year: u16 = 1980 + (d.date >> 9);
        const month = (d.date >> 5) & 15;
        const day = d.date & 31;
        if (month < 1 or month > 12 or day == 0) return 0;
        var days: i64 = day - 1;
        for (1970..year) |y| days += epoch.getDaysInYear(@intCast(y));
        for (1..month) |m| days += epoch.getDaysInMonth(year, @fromBackingInt(@intCast(m)));
        const local = days * 86400 + @as(i64, d.time >> 11) * 3600 + @as(i64, (d.time >> 5) & 63) * 60 + @as(i64, d.time & 31) * 2;
        return local - Zone.local(io, path, local).offset;
    }
};

pub fn isoDate(stamp: u32) [7]u8 {
    const c = Civil.fromSeconds(stamp, .{});
    return .{ @intCast(c.year - 1900), @intCast(c.month), c.day, c.time.getHoursIntoDay(), c.time.getMinutesIntoHour(), c.time.getSecondsIntoMinute(), 0 };
}

pub fn mailDate(io: Io, now: i64, out: *Io.Writer) !void {
    const zone = Zone.local(io, null, now);
    const civil = Civil.fromSeconds(now, zone);
    const offset = @abs(zone.offset) / 60;
    try out.print("{s}, {d} {s} {d} {d:0>2}:{d:0>2}:{d:0>2} {c}{d:0>2}{d:0>2}\n", .{
        weekdays[civil.weekday], civil.day, months[civil.month - 1][0..3], civil.year, civil.time.getHoursIntoDay(), civil.time.getMinutesIntoHour(), civil.time.getSecondsIntoMinute(), if (zone.offset < 0) @as(u8, '-') else '+', offset / 60, offset % 60,
    });
}

test "lib9 Tm handles year days, pre-epoch years and leap centuries" {
    const t = std.testing;
    for ([_]i64{ 0, 1, 86400, 951782400, 2147483647, 4107542400, 13574563200 }) |stamp| {
        var tm = gmtime(stamp);
        try t.expectEqual(stamp, try tm2sec(t.io, null, tm));
        tm.mday = 0;
        try t.expectEqual(stamp, try tm2sec(t.io, null, tm));
    }
    try t.expectEqual(365 * 86400 - 1, try tm2sec(t.io, null, gmtime(-1)));
    var buf: [30]u8 = undefined;
    try t.expectEqualStrings("Thu Jan  1 00:00:00 GMT 1970\n", asctime(&buf, gmtime(0)));
    try t.expectEqual(0, try tm2sec(t.io, null, .{ .year = 70, .sec = -1 }));
}
