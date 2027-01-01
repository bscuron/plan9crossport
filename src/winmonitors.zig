const std = @import("std");
const Alloc = std.mem.Allocator;
const Handle = std.os.windows.HANDLE;
const Rect = @import("riomonitors.zig").Rect;
const MonitorInfo = extern struct { size: u32 = @sizeOf(MonitorInfo), screen: Rect = undefined, work: Rect = undefined, flags: u32 = 0 };
extern "user32" fn EnumDisplayMonitors(?Handle, ?*const Rect, *const fn (Handle, ?Handle, *const Rect, isize) callconv(.winapi) i32, isize) callconv(.winapi) i32;
extern "user32" fn GetMonitorInfoW(Handle, *MonitorInfo) callconv(.winapi) i32;
extern "user32" fn MonitorFromWindow(std.os.windows.HWND, u32) callconv(.winapi) ?Handle;

pub fn screenForWindow(window: std.os.windows.HWND) ?Rect {
    const monitor = MonitorFromWindow(window, 2) orelse return null; // MONITOR_DEFAULTTONEAREST
    var info: MonitorInfo = .{};
    if (GetMonitorInfoW(monitor, &info) == 0) return null;
    const r = info.screen;
    return if (r.right > r.left and r.bottom > r.top) r else null;
}

pub const Survey = struct {
    a: Alloc,
    areas: std.ArrayList(Rect) = .empty,
    work: bool,
    pub fn read(a: Alloc, work: bool) !Survey {
        var survey = Survey{ .a = a, .work = work };
        errdefer survey.areas.deinit(a);
        if (EnumDisplayMonitors(null, null, add, @bitCast(@intFromPtr(&survey))) == 0 or survey.areas.items.len == 0) return error.NoScreen;
        return survey;
    }
    fn add(monitor: Handle, _: ?Handle, _: *const Rect, data: isize) callconv(.winapi) i32 {
        const survey: *Survey = @ptrFromInt(@as(usize, @bitCast(data)));
        var info: MonitorInfo = .{};
        if (GetMonitorInfoW(monitor, &info) == 0) return 0;
        const r = if (survey.work) info.work else info.screen;
        if (r.right <= r.left or r.bottom <= r.top) return 1;
        // EnumDisplayMonitors does not promise to visit the primary first.
        if (info.flags & 1 != 0) {
            survey.areas.insert(survey.a, 0, r) catch return 0;
        } else survey.areas.append(survey.a, r) catch return 0;
        return 1;
    }
};
