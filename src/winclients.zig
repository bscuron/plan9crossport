// Native counterpart of xclient.Query for xshove and winwatch. Keep HWND
// values pointer-sized and recheck the owner before acting on a snapshot.
const std = @import("std");
const win = std.os.windows;
const HWND = win.HWND;
const Str = []const u8;
const Alloc = std.mem.Allocator;
const Rect = @import("xclient.zig").Rect;
const Bounds = extern struct { left: i32, top: i32, right: i32, bottom: i32 };
const wide = std.unicode.utf8ToUtf16LeStringLiteral;

const DwmGet = *const fn (HWND, u32, *u32, u32) callconv(.winapi) i32;
extern "kernel32" fn LoadLibraryExW([*:0]const u16, ?win.HANDLE, u32) callconv(.winapi) ?win.HMODULE;
extern "kernel32" fn FreeLibrary(win.HMODULE) callconv(.winapi) i32;
extern "kernel32" fn GetProcAddress(win.HMODULE, [*:0]const u8) callconv(.winapi) ?*anyopaque;
extern "user32" fn IsHungAppWindow(HWND) callconv(.winapi) i32;
extern "user32" fn EnumWindows(*const fn (HWND, isize) callconv(.winapi) i32, isize) callconv(.winapi) i32;
extern "user32" fn GetWindowTextW(HWND, [*]u16, i32) callconv(.winapi) i32;
extern "user32" fn GetClassNameW(HWND, [*]u16, i32) callconv(.winapi) i32;
extern "user32" fn GetWindowThreadProcessId(HWND, *u32) callconv(.winapi) u32;
extern "user32" fn GetWindowRect(HWND, *Bounds) callconv(.winapi) i32;
extern "user32" fn SetForegroundWindow(HWND) callconv(.winapi) i32;
extern "user32" fn BringWindowToTop(HWND) callconv(.winapi) i32;
extern "user32" fn SetWindowPos(HWND, ?HWND, i32, i32, i32, i32, u32) callconv(.winapi) i32;
extern "user32" fn IsWindowVisible(HWND) callconv(.winapi) i32;
extern "user32" fn IsIconic(HWND) callconv(.winapi) i32;
extern "user32" fn GetShellWindow() callconv(.winapi) ?HWND;
extern "user32" fn GetWindow(HWND, u32) callconv(.winapi) ?HWND;
extern "user32" fn GetWindowLongW(HWND, i32) callconv(.winapi) u32;
extern "kernel32" fn OpenProcess(u32, i32, u32) callconv(.winapi) ?win.HANDLE;
extern "kernel32" fn QueryFullProcessImageNameW(win.HANDLE, u32, [*]u16, *u32) callconv(.winapi) i32;
extern "kernel32" fn CloseHandle(win.HANDLE) callconv(.winapi) i32;

fn instance(a: Alloc, pid: u32) !?Str {
    const h = OpenProcess(0x1000, 0, pid) orelse return null; // PROCESS_QUERY_LIMITED_INFORMATION
    defer _ = CloseHandle(h);
    var path: [1024]u16 = undefined;
    var n: u32 = path.len;
    if (QueryFullProcessImageNameW(h, 0, &path, &n) == 0) return null;
    const start = if (std.mem.lastIndexOfScalar(u16, path[0..n], '\\')) |i| i + 1 else 0;
    return try std.unicode.wtf16LeToWtf8Alloc(a, path[start..n]);
}
pub const Client = struct {
    id: usize,
    frame: usize,
    pid: u32,
    thread: u32,
    name: Str,
    instance: ?Str,
    class: ?Str,
    rect: Rect,
    fn window(c: Client) ?HWND {
        const h: HWND = @ptrFromInt(c.id);
        var pid: u32 = 0;
        return if (GetWindowThreadProcessId(h, &pid) == c.thread and pid == c.pid and IsWindowVisible(h) != 0) h else null;
    }
    pub fn activate(c: Client) void {
        const h = c.window() orelse return;
        _ = BringWindowToTop(h);
        _ = SetForegroundWindow(h);
    }
    pub fn configure(c: Client, r: Rect) !void {
        if (r.width <= 0 or r.height <= 0 or r.width > 65535 or r.height > 65535) return error.BadSize;
        const h = c.window() orelse return error.WindowGone;
        if (SetWindowPos(h, null, r.x, r.y, r.width, r.height, 0x14) == 0) return error.ConfigureWindow;
    }
};
pub const Query = struct {
    a: Alloc,
    const List = struct {
        a: Alloc,
        clients: std.ArrayList(Client) = .empty,
        failed: bool = false,
        dwm: ?DwmGet,
        fn add(self: *List, h: HWND) !void {
            if (IsWindowVisible(h) == 0 or IsIconic(h) != 0 or h == GetShellWindow() or GetWindow(h, 4) != null) return;
            // Ignore child windows, tool palettes, menus and shell surfaces.
            if (GetWindowLongW(h, -16) & 0x40000000 != 0 or GetWindowLongW(h, -20) & 0x08000080 != 0) return;
            if (IsHungAppWindow(h) != 0) return;
            // Other Windows virtual desktops can leave WS_VISIBLE set.
            if (self.dwm) |get| {
                var cloaked: u32 = 0;
                if (get(h, 14, &cloaked, 4) == 0 and cloaked != 0) return;
            }
            var cls: [256]u16 = undefined;
            const len = GetClassNameW(h, &cls, cls.len);
            if (len <= 0) return;
            const class = cls[0..@intCast(len)];
            inline for (.{ "Progman", "WorkerW", "Shell_TrayWnd", "Shell_SecondaryTrayWnd", "Windows.UI.Core.CoreWindow", "Plan9Rio", "Plan9RioFrame", "Plan9RioMenu", "#32768", "tooltips_class32" }) |skip|
                if (std.mem.eql(u16, class, wide(skip))) return;
            var title: [2048]u16 = undefined;
            const n = GetWindowTextW(h, &title, title.len);
            if (n <= 0) return;
            var pid: u32 = 0;
            const thread = GetWindowThreadProcessId(h, &pid);
            var r: Bounds = undefined;
            if (thread == 0 or GetWindowRect(h, &r) == 0 or r.right <= r.left or r.bottom <= r.top) return;
            const id = @intFromPtr(h);
            const name = try std.unicode.wtf16LeToWtf8Alloc(self.a, title[0..@intCast(n)]);
            const kind = try std.unicode.wtf16LeToWtf8Alloc(self.a, class);
            const app = if (std.mem.eql(u8, kind, "Plan9ZigFramebuffer")) std.mem.sliceTo(name, ' ') else try instance(self.a, pid);
            try self.clients.append(self.a, .{ .id = id, .frame = id, .pid = pid, .thread = thread, .name = name, .instance = app, .class = kind, .rect = .{ .x = r.left, .y = r.top, .width = r.right - r.left, .height = r.bottom - r.top } });
        }
        fn collect(h: HWND, data: isize) callconv(.winapi) i32 {
            const self: *List = @ptrFromInt(@as(usize, @bitCast(data)));
            self.add(h) catch {
                self.failed = true;
                return 0;
            };
            return 1;
        }
    };
    pub fn list(q: Query, _: u32) ![]Client {
        const dll = LoadLibraryExW(wide("dwmapi.dll"), null, 0x800);
        defer if (dll) |d| {
            _ = FreeLibrary(d);
        };
        var result = List{ .a = q.a, .dwm = if (dll) |d| @ptrCast(GetProcAddress(d, "DwmGetWindowAttribute")) else null };
        if (EnumWindows(List.collect, @bitCast(@intFromPtr(&result))) == 0)
            return if (result.failed) error.OutOfMemory else error.EnumWindows;
        return result.clients.items;
    }
};

pub fn position(h: HWND, x: i32, y: i32) !void {
    if (SetWindowPos(h, null, x, y, 0, 0, 0x15) == 0) return error.ConfigureWindow;
}
