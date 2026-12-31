// Use only on a disposable desktop. Rio manages independent applications.
const std = @import("std");
const win = std.os.windows;
const HWND = win.HWND;
const Wide = [*:0]const u16;
const wide = std.unicode.utf8ToUtf16LeStringLiteral;
const Rect = extern struct { left: i32, top: i32, right: i32, bottom: i32 };
extern "kernel32" fn TerminateProcess(win.HANDLE, u32) callconv(.winapi) i32;
extern "kernel32" fn GetProcessId(win.HANDLE) callconv(.winapi) u32;
extern "kernel32" fn GetCurrentProcessId() callconv(.winapi) u32;
extern "kernel32" fn Sleep(u32) callconv(.winapi) void;
extern "user32" fn FindWindowExW(?HWND, ?HWND, Wide, ?Wide) callconv(.winapi) ?HWND;
extern "user32" fn GetWindowThreadProcessId(HWND, *u32) callconv(.winapi) u32;
extern "user32" fn GetWindowRect(HWND, *Rect) callconv(.winapi) i32;
extern "user32" fn IsWindowVisible(HWND) callconv(.winapi) i32;
extern "user32" fn IsWindow(HWND) callconv(.winapi) i32;
extern "user32" fn GetForegroundWindow() callconv(.winapi) ?HWND;
extern "user32" fn PostMessageW(HWND, u32, usize, isize) callconv(.winapi) i32;
const client_class = wide("Plan9ZigFramebuffer");

fn child(init: std.process.Init, title: []const u8) !void {
    var window: @import("win32window.zig") = undefined;
    try window.openResizable(init.io, init.gpa, init.environ_map, title, 180, 125);
    defer window.close();
    // Bound the lifetime even if a controller or manager stops responding.
    const start = std.Io.Clock.awake.now(init.io);
    while (start.durationTo(std.Io.Clock.awake.now(init.io)).toSeconds() < 45) {
        if (try window.waitEvent(100)) if (try window.event() == .close) return;
    }
}
fn manager(pid: u32) !HWND {
    for (0..200) |_| {
        var after: ?HWND = null;
        while (FindWindowExW(null, after, wide("Plan9Rio"), null)) |w| {
            var owner: u32 = 0;
            _ = GetWindowThreadProcessId(w, &owner);
            if (owner == pid) return w;
            after = w;
        }
        Sleep(50);
    }
    return error.RioNotStarted;
}
fn send(w: HWND, id: usize) !void {
    if (PostMessageW(w, 0x111, id, 0) == 0) return error.PostFailed;
}
fn newClient(w: HWND, title: Wide, previous: ?HWND) !HWND {
    try send(w, 1);
    return waitForClient(title, previous);
}
fn waitForClient(title: Wide, previous: ?HWND) !HWND {
    for (0..160) |_| {
        var after: ?HWND = null;
        while (FindWindowExW(null, after, client_class, title)) |h| {
            if (h != previous and IsWindowVisible(h) != 0) return h;
            after = h;
        }
        Sleep(50);
    }
    return error.NoNewClient;
}
fn cleanup(title: Wide) void {
    for (0..50) |_| {
        const client = FindWindowExW(null, null, client_class, title) orelse return;
        _ = PostMessageW(client, 0x10, 0, 0);
        Sleep(40);
    }
}
fn visible(a: HWND, b: HWND, count: usize) !void {
    for (0..100) |_| {
        const n: usize = @intFromBool(IsWindowVisible(a) != 0);
        if (n + @as(usize, @intFromBool(IsWindowVisible(b) != 0)) == count) return;
        Sleep(50);
    }
    return error.UnexpectedVisibleCount;
}
fn tile(w: HWND, a: HWND, b: HWND) !void {
    try send(w, 2);
    for (0..100) |_| {
        var first: Rect = undefined;
        var second: Rect = undefined;
        if (GetWindowRect(a, &first) != 0 and GetWindowRect(b, &second) != 0 and
            (first.right <= second.left or second.right <= first.left or first.bottom <= second.top or second.bottom <= first.top)) return;
        Sleep(50);
    }
    return error.NotTiled;
}
fn focus(w: HWND, a: HWND, b: HWND) !void {
    if (GetForegroundWindow() != a and GetForegroundWindow() != b) try send(w, 3);
    for (0..100) |_| {
        if (GetForegroundWindow()) |h| if (h == a or h == b) {
            try send(w, 3);
            const other = if (h == a) b else a;
            for (0..100) |_| {
                if (GetForegroundWindow() == other) return;
                Sleep(50);
            }
            return error.FocusNotCycled;
        };
        Sleep(50);
    }
    return error.NoFocus;
}
fn shove(init: std.process.Init, h: HWND, name: []const u8) !void {
    const run = @import("xshove.zig").run;
    const a = init.arena.allocator();
    var listing = std.Io.Writer.Allocating.init(a);
    const id = try std.fmt.allocPrintSentinel(a, "{x:0>8}", .{@intFromPtr(h)}, 0);
    _ = try run(init.io, a, init.environ_map, &.{}, &listing.writer);
    if (std.mem.indexOf(u8, listing.written(), id) == null or std.mem.indexOf(u8, listing.written(), name) == null) return error.NoListedClient;
    _ = try run(init.io, a, init.environ_map, &.{ id, "320x170@40,50" }, &listing.writer);
    _ = try run(init.io, a, init.environ_map, &.{ "-s0", id, "+10,15" }, &listing.writer);
    var box: Rect = undefined;
    if (GetWindowRect(h, &box) == 0 or box.left != 50 or box.top != 65 or box.right != 370 or box.bottom != 235) return error.ShoveFailed;
    std.debug.print("xshove listing, absolute geometry and relative motion passed\n", .{});
}
pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    if (args.len == 3 and std.mem.eql(u8, args[1], "--child")) return child(init, args[2]);
    if (args.len != 2) return error.ExpectedRioExecutable;
    const path = try std.process.executablePathAlloc(init.io, a);
    const name = try std.fmt.allocPrint(a, "rio-smoke-{d}", .{GetCurrentProcessId()});
    const title = try std.unicode.wtf8ToWtf16LeAllocZ(a, name);
    if (FindWindowExW(null, null, client_class, title) != null) return error.TestAlreadyRunning;
    const command = try std.fmt.allocPrint(a, "\"{s}\" --child {s}", .{ path, name });
    const other_name = try std.fmt.allocPrint(a, "{s}-independent", .{name});
    const other_title = try std.unicode.wtf8ToWtf16LeAllocZ(a, other_name);
    var independent = try std.process.spawn(init.io, .{ .argv = &.{ path, "--child", other_name } });
    defer {
        cleanup(other_title);
        _ = independent.wait(init.io) catch {};
    }
    const first = try waitForClient(other_title, null);
    var owner_pid: u32 = 0;
    _ = GetWindowThreadProcessId(first, &owner_pid);
    if (owner_pid != GetProcessId(independent.id.?)) return error.NotTestClient;
    try shove(init, first, other_name);
    var before: Rect = undefined;
    if (GetWindowRect(first, &before) == 0) return error.NoIndependentWindow;
    var rio = try std.process.spawn(init.io, .{ .argv = &.{ args[1], "-virtuals", "2", "-term", command } });
    defer if (rio.id) |id| {
        _ = TerminateProcess(id, 1);
        _ = rio.wait(init.io) catch {};
    };
    const w = try manager(GetProcessId(rio.id.?));
    defer cleanup(title);
    std.debug.print("rio started\n", .{});
    const second = try newClient(w, title, null);
    std.debug.print("two clients opened\n", .{});
    Sleep(500);
    try tile(w, first, second);
    std.debug.print("tile passed\n", .{});
    try focus(w, first, second);
    std.debug.print("focus passed\n", .{});
    try send(w, 5);
    try visible(first, second, 1);
    try send(w, 6);
    try visible(first, second, 2);
    for ([_]usize{ 102, 101 }) |desk| {
        try send(w, 5);
        try visible(first, second, if (desk == 102) 1 else 0);
        try send(w, desk);
        try visible(first, second, if (desk == 102) 0 else 1);
        try send(w, 6);
        try visible(first, second, if (desk == 102) 1 else 2);
    }
    // Force focus onto the second client. Merely selecting the first
    // visible client on return must not pass this test.
    for (0..100) |i| {
        if (GetForegroundWindow() == second) break;
        if (i % 10 == 5) try send(w, 3);
        Sleep(50);
    } else return error.NoSecondClientFocus;
    std.debug.print("cross-desktop restore passed\n", .{});
    std.debug.print("hide and restore passed\n", .{});
    try send(w, 102);
    try visible(first, second, 0);
    std.debug.print("independent client managed on desktop switch\n", .{});
    try send(w, 101);
    try visible(first, second, 2);
    std.debug.print("desktop switch passed\n", .{});
    // Visibility changes precede foreground activation on Windows.
    for (0..100) |_| {
        if (GetForegroundWindow() == second) break;
        Sleep(50);
    } else return error.UnexpectedFocus;
    // A focus change while this request is queued must never close an
    // unrelated application. Require the expected HWND in the manager too.
    if (PostMessageW(w, 0x111, 4, @bitCast(@intFromPtr(second))) == 0) return error.PostFailed;
    for (0..100) |_| {
        if (IsWindow(first) == 0) return error.WrongClientClosed;
        if (IsWindow(second) == 0) break;
        Sleep(50);
    } else return error.DeleteFailed;
    std.debug.print("delete passed\n", .{});
    // A destroyed HWND can be reused. Only inspect the surviving client,
    // and never hide a different application that received activation.
    for (0..100) |i| {
        if (IsWindow(first) == 0) return error.IndependentClientLost;
        if (IsWindowVisible(first) == 0) break;
        if (i % 10 == 0) {
            if (GetForegroundWindow() == first) {
                if (PostMessageW(w, 0x111, 5, @bitCast(@intFromPtr(first))) == 0) return error.PostFailed;
            } else try send(w, 3);
        }
        Sleep(50);
    } else {
        std.debug.print("surviving window has focus {}\n", .{GetForegroundWindow() == first});
        return error.HideAfterDeleteFailed;
    }
    try send(w, 7);
    for (0..100) |_| {
        if (IsWindow(w) == 0) break;
        Sleep(50);
    } else return error.ExitFailed;
    if (!(try rio.wait(init.io)).success()) return error.RioFailed;
    if (IsWindowVisible(first) == 0) return error.ExitRestoreFailed;
    var after: Rect = undefined;
    if (GetWindowRect(first, &after) == 0 or !std.meta.eql(before, after)) return error.GeometryNotRestored;
    std.debug.print("delete and exit restore passed\n", .{});
}
