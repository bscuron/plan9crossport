// Windows represents the difference from UTC in minutes west, with
// separate adjustments for standard and daylight time.
const std = @import("std");
const FileTime = std.os.windows.FILETIME;
const SystemTime = extern struct {
    year: u16 = 0,
    month: u16 = 0,
    weekday: u16 = 0,
    day: u16 = 0,
    hour: u16 = 0,
    minute: u16 = 0,
    second: u16 = 0,
    ms: u16 = 0,
};
const Info = extern struct {
    bias: i32 = 0,
    standard: [32]u16 = @splat(0),
    standard_date: SystemTime = .{},
    standard_bias: i32 = 0,
    daylight: [32]u16 = @splat(0),
    daylight_date: SystemTime = .{},
    daylight_bias: i32 = 0,
};
extern "kernel32" fn FileTimeToSystemTime(*const FileTime, *SystemTime) callconv(.winapi) i32;
extern "kernel32" fn SystemTimeToFileTime(*const SystemTime, *FileTime) callconv(.winapi) i32;
extern "kernel32" fn GetTimeZoneInformationForYear(u16, ?*anyopaque, *Info) callconv(.winapi) i32;
extern "kernel32" fn SystemTimeToTzSpecificLocalTime(*const Info, *const SystemTime, *SystemTime) callconv(.winapi) i32;

pub const Local = struct { offset: i32, name: [3]u8 };

fn abbreviation(label: []const u16, offset: i32) [3]u8 {
    // Windows zone names are localized. Use initials when possible,
    // otherwise use the signed hour offset in Plan 9's three columns.
    var name: [3]u8 = undefined;
    var count: usize = 0;
    var initial = true;
    for (label) |ch| {
        if (ch == 0) break;
        if (initial and ch < 128 and std.ascii.isAlphabetic(@intCast(ch))) {
            name[count] = std.ascii.toUpper(@intCast(ch));
            count += 1;
            if (count == 3) return name;
        }
        initial = ch == ' ' or ch == '-';
    }
    if (offset == 0) return "GMT".*;
    const hour = @abs(offset) / 3600;
    return .{ if (offset < 0) '-' else '+', @intCast('0' + hour / 10), @intCast('0' + hour % 10) };
}

fn convert(utc: SystemTime, ticks: u64, info: *const Info) ?Local {
    var local: SystemTime = undefined;
    if (SystemTimeToTzSpecificLocalTime(info, &utc, &local) == 0) return null;
    var ft: FileTime = undefined;
    if (SystemTimeToFileTime(&local, &ft) == 0) return null;
    const local_ticks = (@as(u64, ft.dwHighDateTime) << 32) | ft.dwLowDateTime;
    const seconds = @divTrunc(@as(i128, local_ticks) - ticks, 10_000_000);
    if (@abs(seconds) > 86400) return null;
    const offset: i32 = @intCast(seconds);
    const dst = info.daylight_date.month != 0 and seconds != -60 * (@as(i64, info.bias) + info.standard_bias);
    return .{ .offset = offset, .name = abbreviation(if (dst) &info.daylight else &info.standard, offset) };
}

pub fn localTime(seconds: i64) ?Local {
    const ticks = std.math.cast(u64, (@as(i128, seconds) + 11_644_473_600) * 10_000_000) orelse return null;
    const ft = FileTime{ .dwLowDateTime = @truncate(ticks), .dwHighDateTime = @truncate(ticks >> 32) };
    var utc: SystemTime = undefined;
    if (FileTimeToSystemTime(&ft, &utc) == 0) return null;
    var info: Info = undefined;
    if (GetTimeZoneInformationForYear(utc.year, null, &info) == 0) return null;
    return convert(utc, ticks, &info);
}

test "Win32 local time uses daylight transitions at the UTC boundary" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const t = std.testing;
    var info = Info{ .bias = 300, .daylight_bias = -60, .daylight_date = .{ .month = 3, .day = 2, .hour = 2 }, .standard_date = .{ .month = 11, .day = 1, .hour = 2 } };
    for ("Eastern Standard Time", 0..) |c, i| info.standard[i] = c;
    for ("Eastern Daylight Time", 0..) |c, i| info.daylight[i] = c;
    for ([_]u16{ 6, 7 }, [_]i32{ -18000, -14400 }, [_][]const u8{ "EST", "EDT" }) |hour, offset, name| {
        const utc = SystemTime{ .year = 2024, .month = 3, .day = 10, .hour = hour };
        var ft: FileTime = undefined;
        try t.expect(SystemTimeToFileTime(&utc, &ft) != 0);
        const got = convert(utc, (@as(u64, ft.dwHighDateTime) << 32) | ft.dwLowDateTime, &info) orelse return error.ZoneConversion;
        try t.expectEqual(offset, got.offset);
        try t.expectEqualStrings(name, &got.name);
    }
    try t.expect(localTime(1704067200) != null);
}
