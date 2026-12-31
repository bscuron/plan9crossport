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
fn find(parent: u32, terminal: bool) !HWND {
    const class: Wide = if (terminal) wide("Plan9ZigFramebuffer") else wide("Plan9Rio");
    const title: Wide = if (terminal) wide("9term") else wide("rio");
    for (0..200) |_| {
        var after: ?HWND = null;
        while (FindWindowExW(null, after, class, title)) |w| {
            after = w;
            if (IsWindowVisible(w) == 0) continue;
            const pid = owner(w);
            if (if (terminal) childOf(pid, parent) else pid == parent) return w;
        }
        Sleep(50);
    }
    return if (terminal) error.NoDefaultTerminal else error.NoRio;
}
pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2) return error.ExpectedRioExecutable;
    var rio = try std.process.spawn(init.io, .{ .argv = &.{args[1]} });
    defer if (rio.id) |id| {
        _ = TerminateProcess(id, 1);
        _ = rio.wait(init.io) catch {};
    };
    const pid = GetProcessId(rio.id.?);
    const manager = try find(pid, false);
    if (PostMessageW(manager, 0x111, 1, 0) == 0) return error.NewFailed;
    const term = try find(pid, true);
    const client = owner(term);
    defer if (owner(term) == client) {
        _ = PostMessageW(term, 0x10, 0, 0);
    };
    // Exercise both keyboard input and shell environment expansion. A shell
    // which never sees this line stays open and fails the timeout below.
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
    std.debug.print("rio default 9term and interactive rc input passed\n", .{});
}
