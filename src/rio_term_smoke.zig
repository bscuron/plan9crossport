// Run in an isolated graphical test session with the installed rio.exe.
// Verify the real default 9term and shell without replacing -term.
const std = @import("std");
const win = std.os.windows;
const HWND = win.HWND;
const Wide = [*:0]const u16;
const wide = std.unicode.utf8ToUtf16LeStringLiteral;
extern "kernel32" fn Sleep(u32) callconv(.winapi) void;
extern "kernel32" fn GetProcessId(win.HANDLE) callconv(.winapi) u32;
extern "kernel32" fn OpenProcess(u32, i32, u32) callconv(.winapi) ?win.HANDLE;
extern "kernel32" fn CloseHandle(win.HANDLE) callconv(.winapi) i32;
extern "kernel32" fn TerminateProcess(win.HANDLE, u32) callconv(.winapi) i32;
extern "kernel32" fn WaitForSingleObject(win.HANDLE, u32) callconv(.winapi) u32;
extern "user32" fn FindWindowExW(?HWND, ?HWND, Wide, Wide) callconv(.winapi) ?HWND;
extern "user32" fn GetWindowThreadProcessId(HWND, *u32) callconv(.winapi) u32;
extern "user32" fn IsWindowVisible(HWND) callconv(.winapi) i32;
extern "user32" fn PostMessageW(HWND, u32, usize, isize) callconv(.winapi) i32;

const Rect = extern struct { left: i32, top: i32, right: i32, bottom: i32 };
extern "user32" fn GetWindowRect(HWND, *Rect) callconv(.winapi) i32;

const Point = extern struct { x: i32, y: i32 };
extern "user32" fn WindowFromPoint(Point) callconv(.winapi) ?HWND;
extern "user32" fn SetCursorPos(i32, i32) callconv(.winapi) i32;
extern "user32" fn mouse_event(u32, u32, u32, u32, usize) callconv(.winapi) void;
extern "user32" fn GetPropW(HWND, Wide) callconv(.winapi) ?win.HANDLE;

fn mouse(manager: HWND, msg: u32, x: u16, y: u16) !void {
    const coords = (@as(isize, y) << 16) | x;
    if (PostMessageW(manager, msg, if (msg == 0x205) 0 else 2, coords) == 0) return error.MouseFailed;
}

fn owner(h: HWND) u32 {
    var pid: u32 = 0;
    _ = GetWindowThreadProcessId(h, &pid);
    return pid;
}
fn childOf(pid: u32, parent: u32) bool {
    const proc = OpenProcess(0x400, 0, pid) orelse return false;
    defer _ = CloseHandle(proc);
    var info: win.PROCESS.BASIC_INFORMATION = undefined;
    if (win.ntdll.NtQueryInformationProcess(proc, .BasicInformation, &info, @sizeOf(@TypeOf(info)), null) != .SUCCESS) return false;
    return info.InheritedFromUniqueProcessId == parent;
}
fn find(process: win.HANDLE, terminal: bool) !HWND {
    const parent = GetProcessId(process);
    const class: Wide = if (terminal) wide("Plan9ZigFramebuffer") else wide("Plan9Rio");
    const title: Wide = if (terminal) wide("9term") else wide("rio");
    for (0..400) |_| {
        var after: ?HWND = null;
        while (FindWindowExW(null, after, class, title)) |w| {
            after = w;
            if (IsWindowVisible(w) == 0) continue;
            const pid = owner(w);
            if (if (terminal) childOf(pid, parent) else pid == parent) return w;
        }
        switch (WaitForSingleObject(process, 50)) {
            0 => return error.RioExitedBeforeReady,
            258 => continue, // WAIT_TIMEOUT
            else => return error.WaitFailed,
        }
    }
    return if (terminal) error.NoDefaultTerminal else error.NoRio;
}
fn waitForPopup(pid: u32, class: Wide) bool {
    for (0..100) |_| {
        var after: ?HWND = null;
        while (FindWindowExW(null, after, class, wide(""))) |w| {
            if (owner(w) == pid and IsWindowVisible(w) != 0) return true;
            after = w;
        }
        Sleep(25);
    }
    return false;
}

fn moveToDesktop(host: HWND, x: i32, y: i32) !void {
    const point = Point{ .x = x, .y = y };
    // A visible window may still be moving into position.
    for (0..20) |_| {
        if (WindowFromPoint(point) == host) break;
        Sleep(25);
    } else return error.UnexpectedInputTarget;
    if (SetCursorPos(x, y) == 0) return error.CursorMove;
    Sleep(100);
    if (WindowFromPoint(point) != host) return error.UnexpectedInputTarget;
}

fn realSweep(host: HWND, pid: u32) !void {
    var r: Rect = undefined;
    if (GetWindowRect(host, &r) == 0) return error.NoWorkArea;
    // On the first menu New is directly under the cursor.
    try moveToDesktop(host, r.left + 150, r.top + 100);
    {
        mouse_event(8, 0, 0, 0, 0);
        defer mouse_event(16, 0, 0, 0, 0);
        if (!waitForPopup(pid, wide("Plan9RioMenu"))) return error.MenuMissing;
    }
    for (0..100) |_| {
        if (GetPropW(host, wide("_9WM_CURSOR")) != null) break;
        Sleep(25);
    } else return error.SweepNotArmed;
    try moveToDesktop(host, r.left + 40, r.top + 60);
    mouse_event(8, 0, 0, 0, 0);
    defer mouse_event(16, 0, 0, 0, 0);
    Sleep(100);
    if (SetCursorPos(r.left + 340, r.top + 240) == 0) return error.CursorMove;
    if (!waitForPopup(pid, wide("Plan9RioOutline"))) return error.SweepNotStarted;
    if (SetCursorPos(r.left + 540, r.top + 380) == 0) return error.CursorMove;
    Sleep(100);
}

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    const real = args.len == 3 and std.mem.eql(u8, args[1], "--mouse");
    if (!real and args.len != 2) return error.ExpectedRioExecutable;
    if (real and !std.mem.eql(u8, init.environ_map.get("RIO_TEST_PRIVATE_DESKTOP") orelse "", "1"))
        return error.PrivateDesktopRequired;
    var env = try init.environ_map.clone(a);
    defer env.deinit();
    // An inherited installation path may no longer exist.
    if (real) try env.put("PLAN9", "C:\\missing-rio-test-installation");
    var rio = try std.process.spawn(init.io, .{ .argv = &.{args[args.len - 1]}, .environ_map = &env });
    defer if (rio.id) |id| {
        _ = TerminateProcess(id, 1);
        _ = rio.wait(init.io) catch {};
    };
    const pid = GetProcessId(rio.id.?);
    const manager = try find(rio.id.?, false);
    if (real) {
        try realSweep(manager, pid);
    } else {
        // Exercise the actual button-3 menu and sweep handlers. Posting to
        // the manager confines test input to our own window on hosted CI.
        try mouse(manager, 0x204, 150, 100);
        try mouse(manager, 0x205, 150, 100);
        try mouse(manager, 0x204, 40, 60);
        try mouse(manager, 0x200, 340, 240);
        try mouse(manager, 0x205, 540, 380);
    }
    const term = try find(rio.id.?, true);
    const client = owner(term);
    defer if (owner(term) == client) {
        _ = PostMessageW(term, 0x10, 0, 0);
    };
    // Exercise both keyboard input and shell environment expansion. A shell
    // which never sees this line stays open and fails the timeout below.
    var desktop: Rect = undefined;
    var box = std.mem.zeroes(Rect);
    if (GetWindowRect(manager, &desktop) == 0) return error.NoWorkArea;
    for (0..100) |_| {
        if (GetWindowRect(term, &box) != 0 and
            box.left == desktop.left + 44 and box.top == desktop.top + 64 and
            box.right == desktop.left + 536 and box.bottom == desktop.top + 376) break;
        Sleep(50);
    } else {
        std.debug.print("desktop {any} terminal {any} still owned {}\n", .{ desktop, box, owner(term) == client });
        return error.SweepGeometry;
    }
    Sleep(700);
    for ("if (~ $TERM_PROGRAM 9term) exit\r") |c| {
        if (owner(term) != client or PostMessageW(term, 0x102, c, 0) == 0) return error.KeyFailed;
    }
    for (0..200) |_| {
        if (owner(term) != client) break;
        Sleep(50);
    } else return error.ShellDidNotExit;
    if (owner(manager) != pid or PostMessageW(manager, 0x111, 7, 0) == 0) return error.ExitFailed;
    if (WaitForSingleObject(rio.id.?, 5000) != 0 or !(try rio.wait(init.io)).success()) return error.RioFailed;
    std.debug.print("rio right-button New, sweep geometry, default 9term and interactive rc input passed\n", .{});
}
