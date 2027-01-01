// Use only on a disposable desktop. Rio manages independent applications.
const std = @import("std");
const win = std.os.windows;
const HWND = win.HWND;
const Wide = [*:0]const u16;
const wide = std.unicode.utf8ToUtf16LeStringLiteral;
const Rect = extern struct { left: i32, top: i32, right: i32, bottom: i32 };
extern "kernel32" fn TerminateProcess(win.HANDLE, u32) callconv(.winapi) i32;
extern "kernel32" fn OpenProcess(u32, i32, u32) callconv(.winapi) ?win.HANDLE;
extern "kernel32" fn GetExitCodeProcess(win.HANDLE, *u32) callconv(.winapi) i32;
extern "kernel32" fn CloseHandle(win.HANDLE) callconv(.winapi) i32;
extern "kernel32" fn GetProcessId(win.HANDLE) callconv(.winapi) u32;
extern "kernel32" fn GetCurrentProcessId() callconv(.winapi) u32;
extern "kernel32" fn Sleep(u32) callconv(.winapi) void;
extern "user32" fn FindWindowExW(?HWND, ?HWND, Wide, ?Wide) callconv(.winapi) ?HWND;
extern "user32" fn GetWindowThreadProcessId(HWND, *u32) callconv(.winapi) u32;
extern "user32" fn GetWindowRect(HWND, *Rect) callconv(.winapi) i32;
extern "user32" fn SetWindowPos(HWND, ?HWND, i32, i32, i32, i32, u32) callconv(.winapi) i32;
extern "user32" fn GetWindowLongW(HWND, i32) callconv(.winapi) u32;
extern "user32" fn SetWindowLongW(HWND, i32, u32) callconv(.winapi) u32;
extern "user32" fn ShowWindow(HWND, i32) callconv(.winapi) i32;
extern "user32" fn IsZoomed(HWND) callconv(.winapi) i32;
extern "user32" fn IsWindowVisible(HWND) callconv(.winapi) i32;
extern "user32" fn IsWindow(HWND) callconv(.winapi) i32;
extern "user32" fn GetForegroundWindow() callconv(.winapi) ?HWND;
extern "user32" fn PostMessageW(HWND, u32, usize, isize) callconv(.winapi) i32;
const client_class = wide("Plan9ZigFramebuffer");

const cursor_property = wide("RioTestCursor");
extern "user32" fn GetCursor() callconv(.winapi) ?win.HANDLE;
fn child(init: std.process.Init, title: []const u8) !void {
    var window: @import("win32window.zig") = undefined;
    try window.openResizable(init.io, init.gpa, init.environ_map, title, 180, 125);
    defer window.close();
    // Bound the lifetime even if a controller or manager stops responding.
    const start = std.Io.Clock.awake.now(init.io);
    while (start.durationTo(std.Io.Clock.awake.now(init.io)).toSeconds() < 45) {
        if (std.mem.startsWith(u8, title, "rio-new-")) {
            if (GetCursor()) |cursor| _ = SetPropW(window.hwnd, cursor_property, cursor);
        }
        if (try window.waitEvent(100)) if (try window.event() == .close) return;
    }
}
fn manager(pid: u32) !HWND {
    return waitForWindow(pid, wide("Plan9Rio"));
}
fn waitForWindow(pid: u32, class: Wide) !HWND {
    for (0..200) |_| {
        var after: ?HWND = null;
        while (FindWindowExW(null, after, class, null)) |w| {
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
fn expectFocus(client: HWND, action: []const u8) !void {
    for (0..100) |_| {
        if (GetForegroundWindow() == client) return;
        Sleep(50);
    }
    var pid: u32 = 0;
    const foreground = GetForegroundWindow();
    if (foreground) |h| _ = GetWindowThreadProcessId(h, &pid);
    std.debug.print("rio {s} expected focus {*}, got {?*} (pid {d})\n", .{ action, client, foreground, pid });
    return error.UnexpectedFocus;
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
// Queue mouse messages directly to the test manager. Never move the user's
// real cursor or inject input into any application on the desktop.
extern "user32" fn SendMessageTimeoutW(HWND, u32, usize, isize, u32, u32, *usize) callconv(.winapi) isize;

fn menuMouse(host: HWND, msg: u32, keys: usize, y: i32) !void {
    var rc: usize = 0;
    if (SendMessageTimeoutW(host, msg, keys, @as(isize, y) << 16 | 210, 2, 3000, &rc) == 0) return error.MenuTimeout;
}

fn menuChords(host: HWND, pid: u32) !void {
    var row: i32 = 0;
    for ([_]u32{ 0x204, 0x207 }) |button| {
        const key: usize = if (button == 0x204) 2 else 16;
        try menuMouse(host, button, key, 220);
        const popup = try waitForWindow(pid, wide("Plan9RioMenu"));
        var initial: Rect = undefined;
        if (GetWindowRect(popup, &initial) == 0) return error.MenuMissing;
        // The action menu has five entries and no hidden clients yet.
        if (button == 0x204) row = @divExact(initial.bottom - initial.top - 4, 5);
        try menuMouse(host, 0x201, key | 1, 220 + row);
        try menuMouse(host, button + 1, 1, 220 + row);
        if (IsWindow(popup) == 0) return error.ChordReleasedEarly;
        try menuMouse(host, 0x202, 0, 220 + row);
        if (IsWindow(popup) != 0) return error.MenuStuck;

        // menuhit remembers the release row even when cancelling.
        try menuMouse(host, button, key, 220);
        const next = try waitForWindow(pid, wide("Plan9RioMenu"));
        var moved: Rect = undefined;
        if (GetWindowRect(next, &moved) == 0 or moved.top != initial.top - row) return error.WrongMenuRow;
        try menuMouse(host, 0x201, key | 1, 220);
        try menuMouse(host, 0x202, key, 220);
        try menuMouse(host, 0x20a, 0xff880000 | key, 220);
        if (IsWindow(next) == 0) return error.SecondaryRelease;
        try menuMouse(host, button + 1, 0, 10);
        if (IsWindow(next) != 0) return error.OutsideRelease;
    }
    std.debug.print("menu chords passed\n", .{});
}

fn actionRow(host: HWND, pid: u32, index: i32, count: i32) !void {
    try mouse(host, 0x204, 210, 220);
    try releaseRow(host, try waitForWindow(pid, wide("Plan9RioMenu")), index, count);
}
fn releaseRow(host: HWND, menu: HWND, index: i32, count: i32) !void {
    var popup: Rect = undefined;
    var area: Rect = undefined;
    if (GetWindowRect(host, &area) == 0 or GetWindowRect(menu, &popup) == 0) return error.MenuMissing;
    const height = popup.bottom - popup.top - 4;
    if (@mod(height, count) != 0) return error.WrongMenuRows;
    const row = @divExact(height, count);
    try mouse(host, 0x205, 210, popup.top - area.top + 2 + index * row + @divTrunc(row, 2));
    for (0..100) |_| {
        if (IsWindow(menu) == 0) return;
        Sleep(50);
    }
    return error.MenuStuck;
}

fn grabbedTabs(host: HWND, pid: u32, first: HWND, second: HWND) !void {
    try menuMouse(host, 0x207, 16, 220);
    const desktop = try waitForWindow(pid, wide("Plan9RioMenu"));
    altTab(false);
    if (GetForegroundWindow() == first or IsWindow(desktop) == 0) return error.EarlyDesktopTab;
    try menuMouse(host, 0x208, 0, 10);
    try expectFocus(first, "Alt+Tab after desktop menu");

    // Releasing over Hide continues the grab until a client is picked
    // or the selection is cancelled. Preserve the order and direction
    // of the two key presses across that transition.
    try mouse(host, 0x204, 210, 220);
    const actions = try waitForWindow(pid, wide("Plan9RioMenu"));
    altTab(false);
    try releaseRow(host, actions, 4, 5);
    altTab(true);
    if (GetForegroundWindow() == second) return error.EarlySelectionTab;
    try menuMouse(host, 0x201, 1, 220);
    try menuMouse(host, 0x202, 0, 220);
    try expectFocus(second, "Alt+Tab after cancelling Hide");
    // Shift+Alt+Tab lowered second while keeping keyboard focus.
    altTab(false);
    try expectFocus(second, "Alt+Tab after queued lower");
    std.debug.print("Alt+Tab during menus and target selection passed\n", .{});
}

fn inactiveActions(host: HWND, pid: u32, first: HWND, title: Wide) !void {
    const second = try newClient(host, title, null);
    Sleep(450);
    try tile(host, first, second);
    try expectFocus(second, "before inactive picks");
    var a: Rect = undefined;
    var b: Rect = undefined;
    var area: Rect = undefined;
    if (GetWindowRect(host, &area) == 0 or GetWindowRect(first, &a) == 0 or GetWindowRect(second, &b) == 0) return error.LostClient;
    const x = a.left - area.left + 30;
    const y = a.top - area.top + 30;
    const bx = b.left - area.left + 30;
    const by = b.top - area.top + 30;
    // Release over a different client. Neither should receive Delete.
    try actionRow(host, pid, 3, 5);
    try mouse(host, 0x204, x, y);
    try mouse(host, 0x205, bx, by);
    try expectFocus(second, "cancelled Delete");
    try visible(first, second, 2);
    try actionRow(host, pid, 4, 5);
    try mouse(host, 0x204, x, y);
    try mouse(host, 0x205, x, y);
    try visible(first, second, 1);
    try expectFocus(second, "Hide inactive");
    try actionRow(host, pid, 5, 6);
    try visible(first, second, 2);
    try expectFocus(first, "Restore from menu");
    try actionRow(host, pid, 3, 5);
    try mouse(host, 0x204, bx, by);
    try mouse(host, 0x205, bx, by);
    for (0..100) |_| {
        if (IsWindow(second) == 0) break;
        Sleep(50);
    } else return error.DeleteFailed;
    try expectFocus(first, "Delete inactive");
    std.debug.print("inactive Hide, menu Restore and Delete passed\n", .{});
}

fn desktopCommand(host: HWND, id: usize, client: HWND, shown: bool) !void {
    var rc: usize = 0;
    if (SendMessageTimeoutW(host, 0x111, id, 0, 2, 3000, &rc) == 0) return error.DesktopTimeout;
    if (rc == 1) {
        // Rio queued the command during a client refresh. Never resend it.
        for (0..60) |_| {
            if ((IsWindowVisible(client) != 0) == shown) break;
            Sleep(50);
        }
    } else if (rc != 0) return error.PostFailed;
    if ((IsWindowVisible(client) != 0) != shown) {
        std.debug.print("desktop command {d}, client {*}, expected visible={}, queued={}\n", .{ id, client, shown, rc == 1 });
        return error.DesktopVisibility;
    }
}

fn clientVisibility(host: HWND, pid: u32, client: HWND) !void {
    // A native ShowWindow cannot bring a window hidden by switching
    // desktops onto the current desktop.
    try desktopCommand(host, 102, client, false);
    _ = ShowWindow(client, 4);
    for (0..60) |_| {
        if (IsWindowVisible(client) == 0) break;
        Sleep(50);
    } else return error.ClientEscapedDesktop;
    try desktopCommand(host, 101, client, true);
    try expectFocus(client, "return to owning desktop");

    // Unlike a desktop switch, Hide allows a client to restore itself
    // on a different desktop, leaving the hidden menu in the process.
    try desktopCommand(host, 5, client, false);
    try desktopCommand(host, 102, client, false);
    _ = ShowWindow(client, 4);
    try expectFrames(pid, 4);
    try expectFocus(client, "client restored from Hide");
    try desktopCommand(host, 101, client, false);
    try desktopCommand(host, 102, client, true);

    // A withdrawn client must not reappear on a desktop round trip.
    // When it maps itself elsewhere it retains its original desktop.
    _ = ShowWindow(client, 0);
    // Switch before the periodic refresh can observe the withdrawal.
    try menuMouse(host, 0x20a, 120 << 16, 220);
    try expectFrames(pid, 0);
    try desktopCommand(host, 102, client, false);
    try desktopCommand(host, 101, client, false);
    _ = ShowWindow(client, 4);
    try expectFrames(pid, 4);
    try desktopCommand(host, 102, client, true);
    try desktopCommand(host, 101, client, false);
    try desktopCommand(host, 102, client, true);

    // Return the independent fixture to desktop one.
    try desktopCommand(host, 5, client, false);
    try desktopCommand(host, 101, client, false);
    try desktopCommand(host, 6, client, true);
    try expectFocus(client, "Restore after client withdrawal");
    std.debug.print("native hide and remap across desktops passed\n", .{});
}

fn mouse(w: HWND, msg: u32, x: i32, y: i32) !void {
    const xy = @as(isize, @intCast(y)) << 16 | x;
    if (PostMessageW(w, msg, if (msg == 0x205) 0 else 2, xy) == 0) return error.PostFailed;
}
fn expectBox(client: HWND, want: Rect) !void {
    var actual: Rect = undefined;
    for (0..60) |_| {
        if (GetWindowRect(client, &actual) == 0) return error.LostClient;
        if (std.meta.eql(want, actual)) return;
        Sleep(50);
    }
    std.debug.print("rio gesture expected {}, got {}\n", .{ want, actual });
    return error.GestureFailed;
}
fn twoMonitors(init: std.process.Init, host: HWND, first: HWND, second: HWND) !void {
    const a = init.arena.allocator();
    const monitors = @import("riomonitors.zig");
    const full = try @import("winmonitors.zig").Survey.read(a, false);
    for (full.areas.items, 0..) |area, i| std.debug.print("monitor {d} full area {any}\n", .{ i, area });
    const survey = try @import("winmonitors.zig").Survey.read(a, true);
    const areas = survey.areas.items;
    for (areas, 0..) |area, i| std.debug.print("monitor {d} work area {any}\n", .{ i, area });
    if (areas.len < 2) return;
    const bounds = monitors.bounds(areas);
    try expectBox(host, .{ .left = bounds.left, .top = bounds.top, .right = bounds.right, .bottom = bounds.bottom });
    const primary = areas[0];
    const secondary = areas[1];
    if (secondary.right - secondary.left < 400 or secondary.bottom - secondary.top < 240) return;
    // Move only our fixture. The second monitor may lie left of the primary.
    if (SetWindowPos(second, null, secondary.left + 20, secondary.top + 10, 320, 170, 0x14) == 0) return error.SecondaryPlacement;
    Sleep(350);
    var listing = std.Io.Writer.Allocating.init(a);
    _ = try @import("xshove.zig").run(init.io, a, init.environ_map, &.{"-s1"}, &listing.writer);
    const id = try std.fmt.allocPrint(a, "{x:0>8} ", .{@intFromPtr(second)});
    if (std.mem.find(u8, listing.written(), id) == null) return error.SecondaryListing;
    try send(host, 2);
    for ([_]HWND{ first, second }, areas[0..2]) |client, area| {
        // One pixel of tile separation and the four-pixel frame.
        try expectBox(client, .{ .left = area.left + 5, .top = area.top + 5, .right = area.right - 5, .bottom = area.bottom - 5 });
    }
    if (SetWindowPos(second, null, primary.left + 20, primary.top + 10, 320, 170, 0x14) == 0) return error.PrimaryPlacement;
    Sleep(350);
    std.debug.print("secondary xshove listing and independent monitor tiling passed\n", .{});
}
// Only runs in the disposable desktop suite. Drive the actual input
// queue so a WM_COMMAND shortcut cannot stand in for a global grab.
extern "user32" fn keybd_event(u8, u8, u32, usize) callconv(.winapi) void;
fn altTab(shift: bool) void {
    keybd_event(0x12, 0x38, 0, 0);
    if (shift) keybd_event(0x10, 0x2a, 0, 0);
    Sleep(50);
    keybd_event(9, 0x0f, 0, 0);
    keybd_event(9, 0x0f, 2, 0);
    Sleep(50);
    if (shift) keybd_event(0x10, 0x2a, 2, 0);
    keybd_event(0x12, 0x38, 2, 0);
    Sleep(150);
}
fn pullEdge(host: HWND, pid: u32, x: i32, y: i32, to_x: i32, to_y: i32) !void {
    var area: Rect = undefined;
    if (GetWindowRect(host, &area) == 0) return error.LostClient;
    // The client can reach its new rectangle before syncFrame has
    // repositioned the four strips after the previous drag.
    for (0..60) |_| {
        var after: ?HWND = null;
        while (FindWindowExW(null, after, wide("Plan9RioFrame"), null)) |edge| {
            after = edge;
            var owner: u32 = 0;
            var r: Rect = undefined;
            _ = GetWindowThreadProcessId(edge, &owner);
            if (owner != pid or IsWindowVisible(edge) == 0 or GetWindowRect(edge, &r) == 0) continue;
            if (x < r.left or x >= r.right or y < r.top or y >= r.bottom) continue;
            const press = (@as(isize, y - r.top) << 16) | (x - r.left);
            const end = (@as(isize, to_y - area.top) << 16) | (to_x - area.left);
            if (PostMessageW(edge, 0x201, 1, press) == 0 or PostMessageW(host, 0x200, 1, end) == 0 or PostMessageW(host, 0x202, 0, end) == 0) return error.PostFailed;
            return;
        }
        Sleep(50);
    }
    return error.MissingEdge;
}

fn expectFrames(pid: u32, want: usize) !void {
    for (0..60) |_| {
        var n: usize = 0;
        var after: ?HWND = null;
        while (FindWindowExW(null, after, wide("Plan9RioFrame"), null)) |edge| {
            after = edge;
            var owner: u32 = 0;
            _ = GetWindowThreadProcessId(edge, &owner);
            if (owner == pid and IsWindowVisible(edge) != 0) n += 1;
        }
        if (n == want) return;
        Sleep(50);
    }
    return error.WrongFrameCount;
}

// Run before New so every strip belongs to the independent fixture.
fn screenSized(init: std.process.Init, host: HWND, pid: u32, client: HWND) !void {
    const survey = try @import("winmonitors.zig").Survey.read(init.arena.allocator(), false);
    const primary = survey.areas.items[0];
    const width = primary.right - primary.left;
    const height = primary.bottom - primary.top;
    if (width < 700 or height < 450) return;
    try expectFrames(pid, 4);
    var area: Rect = undefined;
    if (GetWindowRect(host, &area) == 0) return error.LostClient;
    // Mirror the offset screen-sized request in rio-hints.py edges.
    // A full-width request one pixel short must restore all four strips.
    for ([_]i32{ height, height - 1, height }) |h| {
        if (SetWindowPos(client, null, primary.left + 200, primary.top, width, h, 0x14) == 0) return error.ScreenPlacement;
        try expectFrames(pid, if (h == height) 0 else 4);
    }
    // Move starts one border outside the borderless client. The next
    // Move must reuse that logical origin without accumulating offsets.
    const px = primary.left - area.left;
    const py = primary.top - area.top;
    for ([_]i32{ -65, 65 }, [_]i32{ 131, 196 }) |dx, left| {
        if (PostMessageW(host, 0x111, 10, -1) == 0) return error.PostFailed;
        try mouse(host, 0x204, px + 400, py + 220);
        try mouse(host, 0x200, px + 400 + dx, py + 220);
        try mouse(host, 0x205, px + 400 + dx, py + 220);
        try expectBox(client, .{ .left = primary.left + left, .top = primary.top - 4, .right = primary.right + left, .bottom = primary.bottom - 4 });
        try expectFrames(pid, 0);
    }
    // Start outside the work area to deliver a screen-sized reverse
    // sweep even on the private single-monitor desktop.
    if (PostMessageW(host, 0x111, 11, -1) == 0) return error.PostFailed;
    try mouse(host, 0x204, px + 400, py + 220);
    try mouse(host, 0x205, px + 400, py + 220);
    try mouse(host, 0x204, px + 310 + width + 8, py + 190 + height + 8);
    try mouse(host, 0x205, px + 310, py + 190);
    try expectBox(client, .{ .left = primary.left + 310, .top = primary.top + 190, .right = primary.right + 310, .bottom = primary.bottom + 190 });
    try expectFrames(pid, 0);
    // Plain Hide preserves the borderless client's visible origin.
    // A size-only request uses rio's logical origin one border inside.
    try desktopCommand(host, 5, client, false);
    try desktopCommand(host, 6, client, true);
    try expectBox(client, .{ .left = primary.left + 310, .top = primary.top + 190, .right = primary.right + 310, .bottom = primary.bottom + 190 });
    try expectFrames(pid, 0);
    try desktopCommand(host, 5, client, false);
    if (SetWindowPos(client, null, 0, 0, width + 20, height + 10, 0x16) == 0) return error.ScreenPlacement;
    try desktopCommand(host, 6, client, true);
    try expectBox(client, .{ .left = primary.left + 314, .top = primary.top + 194, .right = primary.right + 334, .bottom = primary.bottom + 204 });
    try expectFrames(pid, 0);
    try desktopCommand(host, 5, client, false);
    if (SetWindowPos(client, null, 0, 0, 320, 180, 0x16) == 0) return error.ScreenPlacement;
    _ = ShowWindow(client, 4);
    try expectFrames(pid, 4);
    try expectFocus(client, "hidden client restored at smaller size");
    try expectBox(client, .{ .left = primary.left + 314, .top = primary.top + 194, .right = primary.left + 634, .bottom = primary.top + 374 });
    try desktopCommand(host, 5, client, false);
    if (SetWindowPos(client, null, primary.left + 200, primary.top + 100, width, height, 0x14) == 0) return error.ScreenPlacement;
    try desktopCommand(host, 6, client, true);
    try expectFrames(pid, 0);
    try expectBox(client, .{ .left = primary.left + 200, .top = primary.top + 100, .right = primary.right + 200, .bottom = primary.bottom + 100 });
    const x = @min(primary.right, area.right) - 1;
    const y = @min(primary.bottom, area.bottom) - 1;
    const right = x - area.left;
    const bottom = y - area.top;
    if (PostMessageW(host, 0x111, 11, -1) == 0) return error.PostFailed;
    try mouse(host, 0x204, right - 250, bottom - 170);
    try mouse(host, 0x205, right - 250, bottom - 170);
    try mouse(host, 0x204, right, bottom);
    try mouse(host, 0x200, right - 350, bottom - 241);
    try mouse(host, 0x205, right - 350, bottom - 241);
    try expectBox(client, .{ .left = x - 346, .top = y - 237, .right = x - 4, .bottom = y - 4 });
    try expectFrames(pid, 4);
    try pullEdge(host, pid, x - 348, y - 239, x - 498, y - 314);
    try expectBox(client, .{ .left = x - 494, .top = y - 310, .right = x - 4, .bottom = y - 4 });
    std.debug.print("screen-sized client reshape and corner pull passed\n", .{});
}

extern "user32" fn GetDC(?HWND) callconv(.winapi) ?win.HDC;
extern "user32" fn ReleaseDC(?HWND, win.HDC) callconv(.winapi) i32;
extern "gdi32" fn GetPixel(win.HDC, i32, i32) callconv(.winapi) u32;

fn expectRedSpan(x: i32, y: i32, width: i32) !void {
    for (0..12) |_| {
        Sleep(25);
        const dc = GetDC(null) orelse return error.NoPreviewDC;
        defer _ = ReleaseDC(null, dc);
        var i: i32 = -1;
        while (i <= width) : (i += 1) {
            if ((GetPixel(dc, x + i, y) == 0xdd) != (i >= 0 and i < width)) break;
        } else return;
    }
    return error.WrongOutlineWidth;
}

// The last hidden row begins with 255 spaces. Only its tail has ink.
fn expectTitleTail(box: Rect) !void {
    const row = @divExact(box.bottom - box.top - 4, 6);
    for (0..20) |_| {
        Sleep(25);
        const dc = GetDC(null) orelse return error.NoMenuDC;
        defer _ = ReleaseDC(null, dc);
        var y = box.bottom - 2 - row;
        while (y < box.bottom - 2) : (y += 1) {
            var x = box.right - 50;
            while (x < box.right - 6) : (x += 1) {
                if (GetPixel(dc, x, y) == 0) return;
            }
        }
    }
    return error.HiddenTitleClipped;
}

fn hiddenLabelWidth(host: HWND, pid: u32, client: HWND, title: Wide) !i32 {
    var rc: usize = 0;
    if (SendMessageTimeoutW(client, 0xc, 0, @bitCast(@intFromPtr(title)), 2, 3000, &rc) == 0 or rc == 0) return error.RenameFailed;
    try menuMouse(host, 0x204, 2, 220);
    const popup = try waitForWindow(pid, wide("Plan9RioMenu"));
    var rect: Rect = undefined;
    if (GetWindowRect(popup, &rect) == 0) return error.MenuMissing;
    if (title[0] == ' ') try expectTitleTail(rect);
    try menuMouse(host, 0x205, 0, 10);
    return rect.right - rect.left;
}

fn gestures(host: HWND, client: HWND, pid: u32) !void {
    var r: Rect = undefined;
    var area: Rect = undefined;
    if (GetWindowRect(client, &r) == 0 or GetWindowRect(host, &area) == 0) return error.LostClient;
    const x = r.left - area.left;
    const y = r.top - area.top;
    // Reshape requires a complete pick before the second press begins
    // the sweep. Sweep in reverse to check the rectangle normalization.
    if (PostMessageW(host, 0x111, 11, -1) == 0) return error.PostFailed;
    try mouse(host, 0x204, x + 30, y + 30);
    try mouse(host, 0x205, x + 30, y + 30);
    try mouse(host, 0x204, x + 220, y + 150);
    try mouse(host, 0x200, x + 10, y + 10);
    try mouse(host, 0x205, x + 10, y + 10);
    const shaped = Rect{ .left = r.left + 14, .top = r.top + 14, .right = r.left + 216, .bottom = r.top + 146 };
    try expectBox(client, shaped);
    try expectFocus(client, "Reshape");
    // Pull the left strip through the right edge. The opposite outer
    // edge stays fixed. Pull the new right strip back across to undo.
    const mid = shaped.top + 60;
    const crossed = Rect{ .left = shaped.right + 8, .right = shaped.right + 154, .top = shaped.top, .bottom = shaped.bottom };
    try pullEdge(host, pid, shaped.left - 2, mid, crossed.right + 4, mid);
    try expectBox(client, crossed);
    try pullEdge(host, pid, crossed.right + 2, mid, shaped.left - 4, mid);
    try expectBox(client, shaped);
    std.debug.print("crossed border pulls passed\n", .{});
    // Move starts immediately on the target press, with no intervening
    // release. The pointer must keep its offset within the window.
    if (PostMessageW(host, 0x111, 10, -1) == 0) return error.PostFailed;
    try mouse(host, 0x204, x + 60, y + 60);
    try mouse(host, 0x200, 10, y + 83);
    try mouse(host, 0x205, 10, y + 83);
    try expectBox(client, .{ .left = area.left - 36, .top = shaped.top + 23, .right = area.left + 166, .bottom = shaped.bottom + 23 });
    try expectFocus(client, "Move");
    std.debug.print("Reshape selection and Move drag passed\n", .{});
}

// Two ordinary top-level windows with Win32 child controls. Unlike
// Plan9ZigFramebuffer they cannot forward missing transitions to rio.
const Point = extern struct { x: i32, y: i32 };
const Message = extern struct { hwnd: ?HWND, id: u32, w: usize, l: isize, time: u32, pt: Point, private: u32 };
extern "kernel32" fn GetModuleHandleW(?Wide) callconv(.winapi) ?win.HINSTANCE;
extern "user32" fn CreateWindowExW(u32, Wide, Wide, u32, i32, i32, i32, i32, ?HWND, ?win.HANDLE, win.HINSTANCE, ?*anyopaque) callconv(.winapi) ?HWND;
extern "user32" fn SetTimer(?HWND, usize, u32, ?*anyopaque) callconv(.winapi) usize;
extern "user32" fn GetMessageW(*Message, ?HWND, u32, u32) callconv(.winapi) i32;
extern "user32" fn DispatchMessageW(*const Message) callconv(.winapi) isize;
extern "user32" fn SetCursorPos(i32, i32) callconv(.winapi) i32;
extern "user32" fn WindowFromPoint(Point) callconv(.winapi) ?HWND;
extern "kernel32" fn GetCurrentThreadId() callconv(.winapi) u32;
extern "user32" fn AttachThreadInput(u32, u32, i32) callconv(.winapi) i32;
extern "user32" fn BringWindowToTop(HWND) callconv(.winapi) i32;
extern "user32" fn SetActiveWindow(HWND) callconv(.winapi) ?HWND;
extern "user32" fn SetForegroundWindow(HWND) callconv(.winapi) i32;
extern "user32" fn SetPropW(HWND, Wide, win.HANDLE) callconv(.winapi) i32;
extern "user32" fn GetPropW(HWND, Wide) callconv(.winapi) ?win.HANDLE;
extern "user32" fn mouse_event(u32, u32, u32, u32, usize) callconv(.winapi) void;
const activate_helper = 0x8002;
const leaked_button = wide("RioTestPickButton");
const control_titles = [_]Wide{ wide("rio-reshape-pick"), wide("rio-reshape-start") };

const third_control = wide("rio-startup-third");
fn controls(three: bool) !void {
    const instance = GetModuleHandleW(null) orelse return error.NoModule;
    var survivor: HWND = undefined;
    for (control_titles, [_]i32{ 90, 690 }) |title, x| {
        const top = CreateWindowExW(0x40000, wide("STATIC"), title, 0x90000100, x, 150, 400, 400, null, null, instance, null) orelse return error.CreateWindow;
        survivor = top;
        _ = CreateWindowExW(0, wide("BUTTON"), title, 0x50000000, 20, 20, 330, 320, top, null, instance, null) orelse return error.CreateControl;
        _ = CreateWindowExW(0, wide("EDIT"), title, 0x50000000, 360, 20, 36, 130, top, null, instance, null) orelse return error.CreateControl;
    }
    if (three) _ = CreateWindowExW(0x40000, wide("STATIC"), third_control, 0x90000100, 450, 300, 400, 400, null, null, instance, null) orelse return error.CreateWindow;
    const timer = SetTimer(null, 0, 60000, null);
    if (timer == 0) return error.HelperTimer;
    var msg: Message = undefined;
    while (GetMessageW(&msg, null, 0, 0) > 0) {
        if (msg.id == 0x113 and msg.hwnd == null and msg.w == timer) return;
        if (msg.id == activate_helper) {
            // Wine retains foreground on rio's capture window. Join
            // only the test manager's queue while activating our own
            // window, then detach before starting the target click.
            const h = msg.hwnd.?;
            const fg = GetForegroundWindow() orelse continue;
            var owner: u32 = 0;
            const thread = GetWindowThreadProcessId(fg, &owner);
            if (owner != msg.w) continue;
            const host = FindWindowExW(null, null, wide("Plan9Rio"), null) orelse continue;
            if (GetWindowThreadProcessId(host, &owner) != thread or owner != msg.w) continue;
            const me = GetCurrentThreadId();
            if (AttachThreadInput(thread, me, 1) == 0) return error.FocusQueue;
            _ = SetActiveWindow(h);
            _ = BringWindowToTop(h);
            _ = SetForegroundWindow(h);
            _ = AttachThreadInput(thread, me, 0);
            _ = SetForegroundWindow(h);
            continue;
        }
        if (msg.id >= 0x204 and msg.id <= 0x20e) {
            // Retain evidence of a leaked click after Delete closes the target.
            if (SetPropW(survivor, leaked_button, @ptrFromInt(1)) == 0) return error.MarkButton;
        }
        _ = DispatchMessageW(&msg);
    }
}

fn waitForTarget(window: HWND, x: i32, y: i32) !void {
    for (0..20) |_| {
        if (WindowFromPoint(.{ .x = x, .y = y }) == window) return;
        Sleep(25);
    }
    return error.UnexpectedInputTarget;
}

// The client can be in position before rio has placed the frame strips,
// especially during restart. Wait for the actual mouse hit target.
fn waitForEdge(host: HWND, manager_pid: u32, x: i32, y: i32) !HWND {
    for (0..60) |_| {
        if (WindowFromPoint(.{ .x = x, .y = y })) |edge| {
            var pid: u32 = 0;
            _ = GetWindowThreadProcessId(edge, &pid);
            if (pid == manager_pid and edge != host) return edge;
        }
        Sleep(50);
    }
    std.debug.print("rio border missing at ({d},{d})\n", .{ x, y });
    return error.MissingEdge;
}

fn moveTo(window: HWND, x: i32, y: i32) !void {
    // Popup creation precedes its first show. Wait for the right HWND
    // both before moving and after the resulting restack.
    try waitForTarget(window, x, y);
    if (SetCursorPos(x, y) == 0) return error.CursorMove;
    Sleep(100);
    try waitForTarget(window, x, y);
}

fn changedCursor(h: HWND, last: ?win.HANDLE) !win.HANDLE {
    for (0..40) |_| {
        if (GetPropW(h, cursor_property)) |cursor| if (cursor != last) return cursor;
        Sleep(25);
    }
    return error.CursorUnchanged;
}
fn expectCursor(h: HWND, want: win.HANDLE) !void {
    for (0..40) |_| {
        if (GetPropW(h, cursor_property) == want) return;
        Sleep(25);
    }
    return error.WrongCursor;
}
fn chooseAction(manager_pid: u32, host: HWND, index: i32, count: i32) !void {
    try moveTo(host, 610, 90);
    {
        mouse_event(8, 0, 0, 0, 0);
        defer mouse_event(16, 0, 0, 0, 0);
        const popup = try waitForWindow(manager_pid, wide("Plan9RioMenu"));
        var r: Rect = undefined;
        if (GetWindowRect(popup, &r) == 0) return error.MenuMissing;
        const row = @divExact(r.bottom - r.top - 4, count);
        try moveTo(popup, 610, r.top + 2 + index * row + @divTrunc(row, 2));
    }
    Sleep(200);
}
fn beginPick(manager_pid: u32, host: HWND, foreground: HWND, target: HWND, index: i32) !void {
    try chooseAction(manager_pid, host, index, 5);
    // Reproduce background capture, where Windows may deliver clicks
    // over a foreign HWND to that application instead of rio.
    if (PostMessageW(foreground, activate_helper, manager_pid, 0) == 0) return error.HelperActivation;
    try expectFocus(foreground, "foreign foreground during pick");
    try moveTo(target, 220, 350);
}

fn sweepNew(pid: u32, host: HWND, foreground: HWND, target: HWND, x: i32, y: i32) !void {
    try beginPick(pid, host, foreground, target, 0);
    mouse_event(8, 0, 0, 0, 0);
    defer mouse_event(16, 0, 0, 0, 0);
    Sleep(100);
    if (SetCursorPos(x, y) == 0) return error.CursorMove;
    Sleep(150);
}

fn closeDuringReshape(pid: u32, host: HWND, title: Wide, target: HWND, previous: HWND, button: HWND, chord: bool) !void {
    var box: Rect = undefined;
    if (GetWindowRect(target, &box) == 0) return error.LostClient;
    try expectFocus(target, "before Reshape pick");
    try chooseAction(pid, host, 1, 5);
    try moveTo(target, box.left + 15, box.top + 15);
    mouse_event(8, 0, 0, 0, 0);
    mouse_event(16, 0, 0, 0, 0);
    Sleep(150);
    cleanup(title);
    if (IsWindow(target) != 0) return error.TargetStillOpen;
    // Give the manager time for two refreshes before starting the sweep.
    Sleep(300);
    if (GetForegroundWindow() == previous) return error.FocusBeforeSweep;
    try moveTo(button, 920, 420);
    {
        mouse_event(8, 0, 0, 0, 0);
        defer mouse_event(16, 0, 0, 0, 0);
        Sleep(100);
        if (SetCursorPos(220, 350) == 0) return error.CursorMove;
        if (chord) {
            mouse_event(0x20, 0, 0, 0, 0);
            mouse_event(0x40, 0, 0, 0, 0);
        }
        Sleep(250);
        if (GetForegroundWindow() == previous) return error.FocusBeforeRelease;
    }
    try expectFrames(pid, 8);
    try expectFocus(previous, "closed Reshape target");
    if (GetPropW(previous, leaked_button) != null) return error.ClosedTargetLeaked;
}

// Disposable desktop only. Exercise the native mouse queue from opening
// the menu through the final release. The startup case also uses
// WM_COMMAND to set up hidden clients and check focus history.
fn realPicks(init: std.process.Init, rio_exe: []const u8, live: bool, startup: ?usize) !void {
    const a = init.arena.allocator();
    const path = try std.process.executablePathAlloc(init.io, a);
    var helper = try std.process.spawn(init.io, .{ .argv = &.{ path, if (startup != null) "--three" else "--controls" } });
    defer {
        _ = TerminateProcess(helper.id.?, 0);
        _ = helper.wait(init.io) catch {};
    }
    const pid = GetProcessId(helper.id.?);
    var top: [2]HWND = undefined;
    var buttons: [2]HWND = undefined;
    for (control_titles, 0..) |title, i| {
        for (0..250) |_| {
            if (FindWindowExW(null, null, wide("STATIC"), title)) |h| {
                var owner: u32 = 0;
                _ = GetWindowThreadProcessId(h, &owner);
                if (owner != pid) return error.NotTestClient;
                if (FindWindowExW(h, null, wide("BUTTON"), null)) |button| {
                    top[i] = h;
                    buttons[i] = button;
                    break;
                }
            }
            Sleep(50);
        } else return error.MissingControl;
    }
    var env = try init.environ_map.clone(a);
    defer env.deinit();
    try env.put("PLAN9_RIO_TEST_CLIENT_PID", try std.fmt.allocPrint(a, "{d}", .{pid}));
    var third: ?HWND = null;
    if (startup != null) {
        for (0..100) |_| {
            third = FindWindowExW(null, null, wide("STATIC"), third_control);
            if (third != null) break;
            Sleep(50);
        } else return error.MissingControl;
        var owner: u32 = 0;
        _ = GetWindowThreadProcessId(third.?, &owner);
        if (owner != pid) return error.NotTestClient;
        try expectFocus(third.?, "initial top window");
        // Win32 does not promise creation order for the two inactive
        // windows. Establish the same stack as the X11 fixture.
        for ([_]HWND{ top[0], top[1], third.? }) |h| {
            if (SetWindowPos(h, null, 0, 0, 0, 0, 0x13) == 0) return error.StackFailed;
        }
    }
    // Use our bounded framebuffer fixture as a terminal. New recognizes
    // the term suffix and waits for a sweep before starting this command.
    const name = try std.fmt.allocPrint(a, "rio-new-{d}-term", .{pid});
    const title = try std.unicode.wtf8ToWtf16LeAllocZ(a, name);
    const command = try std.fmt.allocPrint(a, "\"{s}\" --child {s}", .{ path, name });
    const argv: []const []const u8 = if (live)
        &.{ rio_exe, "-live", "-term", command }
    else if (startup == 1)
        &.{ rio_exe, "-font", "8**default*", "-term", command }
    else
        &.{ rio_exe, "-term", command };
    var rio = try std.process.spawn(init.io, .{ .environ_map = &env, .argv = argv });
    defer {
        _ = TerminateProcess(rio.id.?, 0);
        _ = rio.wait(init.io) catch {};
    }
    const manager_pid = GetProcessId(rio.id.?);
    const host = try manager(manager_pid);
    if (startup) |reverse| {
        try expectFrames(manager_pid, 12);
        const windows = [_]HWND{ top[0], top[1], third.? };
        for (0..reverse) |_| altTab(true);
        // Same startup order as tests/rio-grab-focus.py startup-0..3.
        const cycles = [_][]const u8{ "BCBC", "ABCA", "ABCA", "ABAB" };
        for (cycles[reverse]) |letter| {
            altTab(false);
            try expectFocus(windows[letter - 'A'], "startup Alt-Tab");
        }
        if (reverse == 1) {
            // ABCA leaves A, C, B in focus order. A tall menu font
            // puts the oldest hidden client below the screen cutoff
            // unless rio aligns the last row with the bottom edge.
            for ([_]HWND{ windows[0], windows[2], windows[1] }) |h| {
                try expectFocus(h, "before Hide");
                try desktopCommand(host, 5, h, false);
            }
            for ([_]HWND{ windows[0], windows[1], windows[2] }, 0..) |h, i| {
                try moveTo(host, 610, 90);
                {
                    mouse_event(8, 0, 0, 0, 0);
                    defer mouse_event(16, 0, 0, 0, 0);
                    const popup = try waitForWindow(manager_pid, wide("Plan9RioMenu"));
                    var rect: Rect = undefined;
                    if (GetWindowRect(popup, &rect) == 0) return error.MenuMissing;
                    // grab.c positions the menu by its content height.
                    // The 15-pixel font at 8x gives 121-pixel rows. On
                    // the second pass, cross the remembered last row's
                    // three-pixel margin to select the row above it.
                    const row = 15 * 8 + 1;
                    const border: i32 = std.math.clamp(rect.bottom - rect.top - 7 * row, 0, 4);
                    const offset: i32 = if (i == 1) row + 3 + border else 50;
                    try moveTo(popup, @divTrunc(rect.left + rect.right, 2), rect.bottom - offset);
                }
                try expectFocus(h, "restored client from tall hidden menu");
                if (i == 1) {
                    try desktopCommand(host, 5, h, false);
                    try expectFocus(windows[0], "Hide after restoring middle row");
                }
                if (IsWindowVisible(windows[1]) != 0) return error.WrongHiddenOrder;
            }
            try desktopCommand(host, 6, windows[1], true);
            try expectFocus(windows[1], "last hidden client");
            try desktopCommand(host, 5, windows[1], false);
            try expectFocus(windows[2], "Hide after restoring multiple clients");
            std.debug.print("Tall hidden menu order and focus passed\n", .{});
        }
        std.debug.print("startup Alt-Tab after {d} reverse steps passed\n", .{reverse});
        return;
    }
    try expectFrames(manager_pid, 8);
    Sleep(350);
    try moveTo(buttons[1], 920, 420);
    mouse_event(2, 0, 0, 0, 0);
    mouse_event(4, 0, 0, 0, 0);
    try expectFocus(top[1], "inactive Reshape target");
    var before: [2]Rect = undefined;
    for (top, 0..) |h, i| if (GetWindowRect(h, &before[i]) == 0) return error.LostClient;

    if (live) {
        // Pull with button 1 across another application, then add
        // buttons 2 and 3. Test releasing the initiating button both
        // first and last, with a wheel tick before the final release.
        for ([_][3]u32{ .{ 16, 0x40, 4 }, .{ 4, 0x40, 16 } }) |order| {
            const edge = try waitForEdge(host, manager_pid, before[0].left - 2, 315);
            try moveTo(edge, before[0].left - 2, 315);
            mouse_event(2, 0, 0, 0, 0);
            {
                errdefer mouse_event(4, 0, 0, 0, 0);
                Sleep(100);
                if (SetCursorPos(310, 315) == 0) return error.CursorMove;
                var shrinking = before[0];
                shrinking.left = 314;
                try expectBox(top[0], shrinking);
                if (PostMessageW(top[1], activate_helper, manager_pid, 0) == 0) return error.HelperActivation;
                try expectFocus(top[1], "foreign foreground during live resize");
                if (SetCursorPos(920, 420) == 0) return error.CursorMove;
                Sleep(150);
            }
            mouse_event(0x20, 0, 0, 0, 0);
            mouse_event(8, 0, 0, 0, 0);
            mouse_event(order[0], 0, 0, 0, 0);
            mouse_event(order[1], 0, 0, 0, 0);
            Sleep(100);
            mouse_event(0x800, 0, 0, @bitCast(@as(i32, -120)), 0);
            Sleep(100);
            {
                defer mouse_event(order[2], 0, 0, 0, 0);
                if (order[0] == 4) {
                    // With button 3 still down, pressing button 1 again
                    // over the inactive client must not activate it.
                    try moveTo(buttons[0], 220, 350);
                    mouse_event(2, 0, 0, 0, 0);
                    mouse_event(4, 0, 0, 0, 0);
                    Sleep(150);
                }
                try expectFocus(top[1], "held border chord");
            }
            Sleep(200);
            try expectFocus(top[1], "cancelled border chord");
            if (GetPropW(top[1], leaked_button) != null) return error.LiveChordLeaked;
            for (top, before) |h, box| try expectBox(h, box);
        }
        std.debug.print("live border cancellation passed\n", .{});
        return;
    }
    // With no helper activation, the foreground queue stays with rio's
    // grab until release. Cancelling must leave the previous client active.
    const Cancel = enum { mismatched_pick, tiny_sweep, chord, move_chord, hide_mismatch, delete_mismatch };
    for (std.enums.values(Cancel)) |reason| {
        const row: i32 = switch (reason) {
            .move_chord => 2,
            .delete_mismatch => 3,
            .hide_mismatch => 4,
            else => 1,
        };
        try chooseAction(manager_pid, host, row, 5);
        try moveTo(buttons[0], 220, 350);
        mouse_event(8, 0, 0, 0, 0);
        if (reason == .move_chord) {
            mouse_event(0x20, 0, 0, 0, 0);
            mouse_event(0x40, 0, 0, 0, 0);
        } else if (reason == .mismatched_pick or row >= 3) {
            errdefer mouse_event(16, 0, 0, 0, 0);
            try moveTo(buttons[1], 920, 420);
        }
        mouse_event(16, 0, 0, 0, 0);
        if (reason == .tiny_sweep or reason == .chord) {
            Sleep(100);
            try moveTo(buttons[1], 920, 420);
            mouse_event(8, 0, 0, 0, 0);
            if (reason == .chord) {
                mouse_event(0x20, 0, 0, 0, 0);
                mouse_event(0x40, 0, 0, 0, 0);
            }
            mouse_event(16, 0, 0, 0, 0);
        }
        Sleep(150);
        try expectFocus(top[1], @tagName(reason));
        if (IsWindowVisible(top[0]) == 0) return error.PickChordCommitted;
        for (top, before) |h, box| try expectBox(h, box);
    }
    // New goes directly from the menu to a sweep. Like grab.c:sweep,
    // consume a different button at the first corner and cancel.
    defer cleanup(title);
    try beginPick(manager_pid, host, top[1], buttons[0], 0);
    mouse_event(0x20, 0, 0, 0, 0);
    mouse_event(0x40, 0, 0, 0, 0);
    Sleep(200);
    if (GetPropW(top[1], leaked_button) != null) return error.NewCancelReachedControl;
    if (FindWindowExW(null, null, client_class, title) != null) return error.NewNotCancelled;
    // manage.c gives a terminal without size hints a 100 by 50 client
    // minimum. Sweep backwards from (220,350), including both borders.
    for ([_][2]i32{ .{ 113, 292 }, .{ 112, 293 } }) |end| {
        try sweepNew(manager_pid, host, top[1], buttons[0], end[0], end[1]);
        Sleep(700);
        if (FindWindowExW(null, null, client_class, title) != null) return error.UndersizedTerminal;
    }
    try sweepNew(manager_pid, host, top[1], buttons[0], 112, 292);
    const small = try waitForClient(title, null);
    try expectFrames(manager_pid, 12);
    try expectBox(small, .{ .left = 116, .top = 296, .right = 216, .bottom = 346 });
    try closeDuringReshape(manager_pid, host, title, small, top[1], buttons[1], true);
    for (top, before) |h, box| try expectBox(h, box);
    try sweepNew(manager_pid, host, top[1], buttons[0], 920, 180);
    const terminal = try waitForClient(title, null);
    try expectFrames(manager_pid, 12);
    try expectBox(terminal, .{ .left = 224, .top = 184, .right = 916, .bottom = 346 });
    if (GetPropW(top[1], leaked_button) != null) return error.NewSweepReachedControl;
    // Observe the framebuffer's own cursor while holding the pointer
    // still. Reshape changes target to aim on release, then box on press.
    try moveTo(terminal, 600, 255);
    const arrow = try changedCursor(terminal, null);
    try chooseAction(manager_pid, host, 1, 5);
    try moveTo(terminal, 600, 255);
    mouse_event(8, 0, 0, 0, 0);
    mouse_event(16, 0, 0, 0, 0);
    const aim = try changedCursor(terminal, arrow);
    const box_cursor = blk: {
        mouse_event(8, 0, 0, 0, 0);
        defer mouse_event(16, 0, 0, 0, 0);
        const cursor = try changedCursor(terminal, aim);
        // Terminal previews stay below the minimum until release.
        // drawbound skips two pixels and overlaps both strips at three.
        try expectRedSpan(600, 258, 0);
        if (SetCursorPos(602, 335) == 0) return error.CursorMove;
        Sleep(100);
        try expectRedSpan(601, 295, 0);
        if (SetCursorPos(603, 335) == 0) return error.CursorMove;
        try expectRedSpan(599, 295, 5);
        break :blk cursor;
    };
    if (box_cursor == arrow) return error.NoBox;
    try expectCursor(terminal, arrow);
    // Move goes directly to the same box cursor on the first press.
    try chooseAction(manager_pid, host, 2, 5);
    try moveTo(terminal, 600, 255);
    {
        mouse_event(8, 0, 0, 0, 0);
        defer mouse_event(16, 0, 0, 0, 0);
        try expectCursor(terminal, box_cursor);
    }
    try expectCursor(terminal, arrow);
    // The terminal keeps its minimum after New. Reject a reverse
    // Reshape one pixel short on either axis, then accept 100 by 50.
    for ([_][2]i32{ .{ 493, 197 }, .{ 492, 198 }, .{ 492, 197 } }, 0..) |end, i| {
        try chooseAction(manager_pid, host, 1, 5);
        try moveTo(terminal, 600, 255);
        mouse_event(8, 0, 0, 0, 0);
        mouse_event(16, 0, 0, 0, 0);
        try expectCursor(terminal, aim);
        {
            mouse_event(8, 0, 0, 0, 0);
            defer mouse_event(16, 0, 0, 0, 0);
            try expectCursor(terminal, box_cursor);
            if (SetCursorPos(end[0], end[1]) == 0) return error.CursorMove;
            Sleep(100);
        }
        Sleep(200);
        if (i < 2) {
            try expectBox(terminal, .{ .left = 224, .top = 184, .right = 916, .bottom = 346 });
        } else {
            try expectBox(terminal, .{ .left = 496, .top = 201, .right = 596, .bottom = 251 });
        }
    }
    // Cross the opposite edge, keeping the original left edge fixed.
    // The 99-pixel client must be rejected, 100 is accepted and a
    // second crossing returns the terminal to its original position.
    const original = Rect{ .left = 496, .top = 201, .right = 596, .bottom = 251 };
    const crossed = Rect{ .left = 388, .top = 201, .right = 488, .bottom = 251 };
    const Pull = struct { down: u32, from: i32, to: i32, expected: Rect };
    for ([_]Pull{
        .{ .down = 2, .from = 598, .to = 385, .expected = original },
        .{ .down = 0x20, .from = 598, .to = 384, .expected = crossed },
        .{ .down = 2, .from = 386, .to = 600, .expected = original },
    }) |pull| {
        const strip = WindowFromPoint(.{ .x = pull.from, .y = 226 }) orelse return error.MissingEdge;
        var owner: u32 = 0;
        _ = GetWindowThreadProcessId(strip, &owner);
        if (owner != manager_pid or strip == host) return error.MissingEdge;
        try moveTo(strip, pull.from, 226);
        {
            mouse_event(pull.down, 0, 0, 0, 0);
            defer mouse_event(pull.down << 1, 0, 0, 0, 0);
            Sleep(100);
            if (SetCursorPos(pull.to, 226) == 0) return error.CursorMove;
            Sleep(100);
        }
        Sleep(150);
        try expectBox(terminal, pull.expected);
        try expectFocus(terminal, "terminal border pull");
    }
    // The same corner pull is rejected before restart and accepted
    // afterwards. The C manager rescans an existing terminal as a normal
    // client. Restart itself must leave the client and its frame in place.
    for ([_]bool{ false, true }) |restarted| {
        if (restarted) {
            var restart = try std.process.spawn(init.io, .{ .environ_map = &env, .argv = &.{ rio_exe, "restart" } });
            if (!(try restart.wait(init.io)).success()) return error.RestartFailed;
            try expectBox(terminal, original);
        }
        const corner = try waitForEdge(host, manager_pid, 598, 253);
        try moveTo(corner, 598, 253);
        {
            mouse_event(2, 0, 0, 0, 0);
            defer mouse_event(4, 0, 0, 0, 0);
            Sleep(100);
            if (SetCursorPos(566, 231) == 0) return error.CursorMove;
            Sleep(100);
        }
        Sleep(200);
        try expectBox(terminal, if (restarted) .{ .left = 496, .top = 201, .right = 562, .bottom = 227 } else original);
    }
    try closeDuringReshape(manager_pid, host, title, terminal, top[1], buttons[1], false);
    for (top, before) |h, box| try expectBox(h, box);
    std.debug.print("New cancellation and sweep over foreign controls passed\n", .{});

    // selectwin, sweep and sweepdrag all cancel on a different button.
    // Wheel events are button pairs on X. Neither they nor the remainder
    // of a chord should reach the foreground controls or change desktops.
    const Stage = enum { target, pick, aim, sweep };
    for ([_]Stage{ .target, .pick, .aim, .sweep }) |stage| {
        try beginPick(manager_pid, host, top[1], buttons[0], 1);
        if (stage == .aim or stage == .sweep) {
            mouse_event(8, 0, 0, 0, 0);
            mouse_event(16, 0, 0, 0, 0);
            Sleep(100);
            try moveTo(buttons[1], 920, 420);
        }
        {
            const held = stage == .pick or stage == .sweep;
            if (held) mouse_event(8, 0, 0, 0, 0);
            defer if (held) mouse_event(16, 0, 0, 0, 0);
            Sleep(100);
            if (stage == .sweep) {
                // The outline covers the destination once the cursor moves.
                if (SetCursorPos(220, 350) == 0) return error.CursorMove;
                Sleep(100);
            }
            if (stage == .target or stage == .sweep) {
                mouse_event(0x800, 0, 0, @bitCast(@as(i32, -120)), 0);
            } else {
                mouse_event(0x20, 0, 0, 0, 0);
                mouse_event(0x40, 0, 0, 0, 0);
            }
            Sleep(100);
        }
        Sleep(200);
        if (GetPropW(top[1], leaked_button) != null) return error.CancelReachedControl;
        for (top, before) |h, box| {
            if (IsWindowVisible(h) == 0) return error.CancelSwitchedDesktop;
            try expectBox(h, box);
        }
    }
    try beginPick(manager_pid, host, top[1], buttons[0], 1);
    // A fast click can finish between two 16 ms capture polls.
    mouse_event(8, 0, 0, 0, 0);
    mouse_event(16, 0, 0, 0, 0);
    Sleep(200);
    for (top, 0..) |h, i| try expectBox(h, before[i]);
    if (GetPropW(top[1], leaked_button) != null) return error.PickReachedControl;

    try moveTo(buttons[1], 920, 420);
    var red = false;
    {
        mouse_event(8, 0, 0, 0, 0);
        defer mouse_event(16, 0, 0, 0, 0);
        // An ordinary client's zero minimum still has two frame edges.
        // Check the initial square and its anchor on a tiny reverse sweep.
        try expectRedSpan(920, 424, 8);
        if (SetCursorPos(918, 417) == 0) return error.CursorMove;
        try expectRedSpan(912, 416, 8);
        for (1..9) |i| {
            const n: i32 = @intCast(i);
            if (SetCursorPos(920 - 95 * n, 420 - @divTrunc(180 * n, 8)) == 0) return error.CursorMove;
            Sleep(50);
        }
        for (0..20) |_| {
            Sleep(25);
            const dc = GetDC(null) orelse return error.NoPreviewDC;
            defer _ = ReleaseDC(null, dc);
            if (GetPixel(dc, 161, 300) == 0xdd and GetPixel(dc, 918, 350) == 0xdd and
                GetPixel(dc, 440, 241) == 0xdd and GetPixel(dc, 720, 418) == 0xdd)
            {
                red = true;
                break;
            }
        }
    }
    Sleep(200);
    if (GetPropW(top[1], leaked_button) != null) return error.SweepReachedControl;
    try expectBox(top[1], before[1]);
    try expectBox(top[0], .{ .left = 164, .top = 244, .right = 916, .bottom = 416 });
    try expectFocus(top[0], "inactive Reshape target after sweep");
    if (!red) return error.MissingRedOutline;
    std.debug.print("two-stage Reshape over foreign child controls passed\n", .{});

    // A wheel tick cancels a button 1 pull. For button 2 pulls and
    // button 3 Moves, cancel with button 1 and scroll while it stays down.
    const Gesture = enum { menu, missed, border, left_pull, middle_pull };
    for ([_]Gesture{ .menu, .missed, .border, .left_pull, .middle_pull }) |start| {
        const on_border = start != .menu and start != .missed;
        if (on_border) {
            const edge = try waitForEdge(host, manager_pid, 162, 310);
            try moveTo(edge, 162, 310);
        } else {
            try beginPick(manager_pid, host, top[1], buttons[0], 2);
            if (start == .missed) try moveTo(host, 610, 140);
        }
        const down: u32 = switch (start) {
            .left_pull => 2,
            .middle_pull => 0x20,
            else => 8,
        };
        mouse_event(down, 0, 0, 0, 0);
        Sleep(120);
        if (SetCursorPos(310, 315) == 0) {
            mouse_event(down << 1, 0, 0, 0, 0);
            return error.CursorMove;
        }
        Sleep(100);
        if (start != .left_pull) {
            mouse_event(2, 0, 0, 0, 0);
            mouse_event(down << 1, 0, 0, 0, 0);
        }
        {
            defer mouse_event(4, 0, 0, 0, 0);
            if (on_border) {
                // Wheel input follows the foreground queue even when
                // native capture owns the remaining button release.
                if (PostMessageW(top[1], activate_helper, manager_pid, 0) == 0) return error.HelperActivation;
                try expectFocus(top[1], "foreign foreground during border gesture");
            }
            try moveTo(buttons[1], 920, 420);
            mouse_event(0x800, 0, 0, @bitCast(@as(i32, -120)), 0);
            Sleep(100);
        }
        Sleep(150);
        if (GetPropW(top[1], leaked_button) != null) {
            std.debug.print("Button input leaked during {s}\n", .{@tagName(start)});
            return error.GestureLeaked;
        }
        try expectBox(top[0], .{ .left = 164, .top = 244, .right = 916, .bottom = 416 });
        try expectBox(top[1], before[1]);
    }

    // Move starts on the press and tracks across a held interval. A
    // timer must not infer release when the hook swallowed the press.
    try beginPick(manager_pid, host, top[1], buttons[0], 2);
    {
        mouse_event(8, 0, 0, 0, 0);
        defer mouse_event(16, 0, 0, 0, 0);
        Sleep(100);
        if (SetCursorPos(180, 320) == 0) return error.CursorMove;
        Sleep(100);
    }
    Sleep(200);
    if (GetPropW(top[1], leaked_button) != null) return error.MoveReachedControl;
    const moved = Rect{ .left = 124, .top = 214, .right = 876, .bottom = 386 };
    try expectBox(top[0], moved);
    try expectFocus(top[0], "inactive Move target after drag");
    try expectBox(top[1], before[1]);

    // selectwin compares top-level windows. A release over a sibling
    // control is valid unless another button interrupted the pick.
    const sibling = FindWindowExW(top[0], null, wide("EDIT"), null) orelse return error.MissingControl;
    for ([_]i32{ 3, 4 }) |action| {
        try beginPick(manager_pid, host, top[1], buttons[0], action);
        {
            mouse_event(8, 0, 0, 0, 0);
            {
                errdefer mouse_event(16, 0, 0, 0, 0);
                try moveTo(sibling, 500, 300);
            }
            mouse_event(2, 0, 0, 0, 0);
            // Match the two release orders in rio-lifecycle.py. Scroll
            // over a different control while the last button stays down.
            mouse_event(if (action == 3) 4 else 16, 0, 0, 0, 0);
            defer mouse_event(if (action == 3) 16 else 4, 0, 0, 0, 0);
            try moveTo(buttons[0], 220, 350);
            mouse_event(0x800, 0, 0, 120, 0);
            Sleep(100);
        }
        Sleep(150);
        if (GetPropW(top[1], leaked_button) != null) return error.PickChordLeaked;
        if (IsWindowVisible(top[0]) == 0) return error.PickChordCommitted;
        // A release on an unrelated top-level window also cancels.
        try beginPick(manager_pid, host, top[1], buttons[0], action);
        {
            mouse_event(8, 0, 0, 0, 0);
            defer mouse_event(16, 0, 0, 0, 0);
            try moveTo(buttons[1], 920, 420);
        }
        Sleep(200);
        for (top) |h| if (IsWindowVisible(h) == 0) return error.CrossClientPick;
        if (GetPropW(top[1], leaked_button) != null) return error.PickReachedControl;
    }
    try beginPick(manager_pid, host, top[1], buttons[0], 4);
    {
        mouse_event(8, 0, 0, 0, 0);
        defer mouse_event(16, 0, 0, 0, 0);
        try moveTo(sibling, 500, 300);
        if (IsWindowVisible(top[0]) == 0) return error.HideBeforeRelease;
    }
    try expectFrames(manager_pid, 4);
    if (IsWindow(top[0]) == 0 or IsWindowVisible(top[0]) != 0) return error.WrongClientHidden;
    try chooseAction(manager_pid, host, 5, 6);
    try expectFrames(manager_pid, 8);
    try expectBox(top[0], moved);
    if (GetPropW(top[1], leaked_button) != null) return error.HideReachedControl;

    // Shift on release must never kill an adopted process and its
    // other windows, even when Delete is selected through a grab.
    try beginPick(manager_pid, host, top[1], buttons[0], 3);
    {
        mouse_event(8, 0, 0, 0, 0);
        errdefer mouse_event(16, 0, 0, 0, 0);
        try moveTo(sibling, 500, 300);
        if (IsWindowVisible(top[0]) == 0) return error.DeleteBeforeRelease;
        keybd_event(0x10, 0x2a, 0, 0);
        Sleep(50);
        mouse_event(16, 0, 0, 0, 0);
        keybd_event(0x10, 0x2a, 2, 0);
    }
    for (0..50) |_| {
        if (IsWindow(top[0]) == 0) break;
        Sleep(50);
    } else return error.DeleteMissedTarget;
    if (IsWindowVisible(top[1]) == 0) return error.WrongClientClosed;
    if (GetPropW(top[1], leaked_button) != null) return error.DeleteReachedControl;
    try expectBox(top[1], before[1]);
    std.debug.print("Move, Hide and Delete over foreign child controls passed\n", .{});
}

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    if (args.len == 2 and std.mem.eql(u8, args[1], "--controls")) return controls(false);
    if (args.len == 2 and std.mem.eql(u8, args[1], "--three")) return controls(true);
    if (args.len == 3 and std.mem.eql(u8, args[1], "--startup")) {
        for (0..4) |reverse| try realPicks(init, args[2], false, reverse);
        return;
    }
    if (args.len == 3 and std.mem.eql(u8, args[1], "--reshape")) return realPicks(init, args[2], false, null);
    if (args.len == 3 and std.mem.eql(u8, args[1], "--live-chord")) return realPicks(init, args[2], true, null);
    if (args.len == 3 and std.mem.eql(u8, args[1], "--child")) return child(init, args[2]);
    if (args.len != 2) return error.ExpectedRioExecutable;
    const path = try std.process.executablePathAlloc(init.io, a);
    const name = try std.fmt.allocPrint(a, "rio-smoke-{d}", .{GetCurrentProcessId()});
    const title = try std.unicode.wtf8ToWtf16LeAllocZ(a, name);
    if (FindWindowExW(null, null, client_class, title) != null) return error.TestAlreadyRunning;
    const command = try std.fmt.allocPrint(a, "\"{s}\" --child {s} >nul", .{ path, name });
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
    var env = try init.environ_map.clone(a);
    defer env.deinit();
    try env.put("PLAN9_RIO_TEST_CLIENT_PID", try std.fmt.allocPrint(a, "{d}", .{owner_pid}));
    var rio = try std.process.spawn(init.io, .{ .environ_map = &env, .argv = &.{ args[1], "-virtuals", "2", "-term", command } });
    defer if (rio.id) |id| {
        _ = TerminateProcess(id, 1);
        _ = rio.wait(init.io) catch {};
    };
    const w = try manager(GetProcessId(rio.id.?));
    defer cleanup(title);
    std.debug.print("rio started\n", .{});
    try screenSized(init, w, GetProcessId(rio.id.?), first);
    // A nonterminal -term command should start directly from New.
    try mouse(w, 0x204, 210, 220);
    try mouse(w, 0x205, 210, 220);
    const second = try waitForClient(title, null);
    var launched_pid: u32 = 0;
    _ = GetWindowThreadProcessId(second, &launched_pid);
    std.debug.print("two clients opened {*}/{d} and {*}/{d}\n", .{ first, owner_pid, second, launched_pid });
    Sleep(500);
    try twoMonitors(init, w, first, second);
    try tile(w, first, second);
    std.debug.print("tile passed\n", .{});
    try menuChords(w, GetProcessId(rio.id.?));
    if (IsWindowVisible(first) == 0 or IsWindowVisible(second) == 0) return error.MenuSwitchedDesktop;
    var tiled: Rect = undefined;
    if (GetWindowRect(first, &tiled) == 0) return error.LostClient;
    try gestures(w, first, GetProcessId(rio.id.?));
    var moved: Rect = undefined;
    if (GetWindowRect(first, &moved) == 0) return error.LostClient;
    try send(w, 8);
    // Hide and restore serialize the restart request without a fixed sleep.
    try send(w, 5);
    try visible(first, second, 1);
    try send(w, 6);
    try visible(first, second, 2);
    try expectFocus(first, "restart and restore");
    try expectBox(first, moved);
    // Move can leave the windows disjoint. Wait for Tile to actually
    // restore the original geometry before posting Next.
    try send(w, 2);
    try expectBox(first, tiled);
    try expectFocus(first, "Tile");
    try send(w, 3);
    try expectFocus(second, "Next");
    std.debug.print("focus passed\n", .{});
    try grabbedTabs(w, GetProcessId(rio.id.?), first, second);
    altTab(false);
    try expectFocus(first, "Alt+Tab");
    altTab(true);
    try expectFocus(first, "Shift+Alt+Tab keeps focus");
    // Lowering the focused client makes it the next window to raise.
    altTab(false);
    try expectFocus(first, "Alt+Tab after lowering");
    altTab(false);
    try expectFocus(second, "Alt+Tab after raising");
    std.debug.print("Alt+Tab raise and Shift+Alt+Tab lower passed\n", .{});
    try send(w, 5);
    try visible(first, second, 1);
    try send(w, 6);
    try visible(first, second, 2);
    // Move the second client to desktop 2 via Hide and Restore. Its
    // partial tile must not expand to fill the otherwise empty desktop.
    try expectFocus(second, "before desktop switch");
    try send(w, 5);
    try visible(first, second, 1);
    try send(w, 102);
    try visible(first, second, 0);
    try send(w, 6);
    try expectFocus(second, "desktop 2");
    try visible(first, second, 1);
    var on_second: Rect = undefined;
    if (GetWindowRect(second, &on_second) == 0) return error.LostClient;
    // Exercise the CLI as well as the direct restart command above.
    // A targeted Hide is queued after restart, so the visibility check
    // fails if restart changed desktops or lost the focused client.
    var restart = try std.process.spawn(init.io, .{ .environ_map = &env, .argv = &.{ args[1], "restart" } });
    if (!(try restart.wait(init.io)).success()) return error.RestartFailed;
    if (PostMessageW(w, 0x111, 5, @bitCast(@intFromPtr(second))) == 0) return error.PostFailed;
    try visible(first, second, 0);
    try expectBox(second, on_second);
    try expectBox(first, tiled);
    const manager_pid = GetProcessId(rio.id.?);
    const short = try hiddenLabelWidth(w, manager_pid, second, wide("x:discard this part"));
    const empty = try hiddenLabelWidth(w, manager_pid, second, wide(":discard this part"));
    const fallback = try hiddenLabelWidth(w, manager_pid, second, wide(""));
    if (fallback != 8 + 9 * client_class.len) return error.HiddenClassFallback;
    const work = try @import("winmonitors.zig").Survey.read(a, true);
    var host_box: Rect = undefined;
    if (GetWindowRect(w, &host_box) == 0) return error.LostClient;
    var available = host_box.right - host_box.left;
    for (work.areas.items) |area| {
        if (area.contains(host_box.left + 210, host_box.top + 220)) available = area.right - area.left;
    }
    const long: [450:0]u16 = @splat('n');
    if (try hiddenLabelWidth(w, manager_pid, second, &long) != @min(available, 8 + 400 * 9)) return error.HiddenTitleLimit;
    var tail: [275:0]u16 = @splat(' ');
    @memset(tail[255..], 'W');
    if (try hiddenLabelWidth(w, manager_pid, second, &tail) != @min(available, 8 + 275 * 9)) return error.HiddenTitleTail;
    var pair: [420:0]u16 = @splat('n');
    @memcpy(pair[399..401], wide("🪟"));
    const paired = try hiddenLabelWidth(w, manager_pid, second, &pair);
    pair[401] = 0;
    if (paired != @min(available, 8 + 401 * 9) or paired != try hiddenLabelWidth(w, manager_pid, second, &pair)) return error.HiddenSurrogateBoundary;
    const renamed = try hiddenLabelWidth(w, manager_pid, second, title);
    if (short != empty or renamed <= short) return error.HiddenLabel;
    std.debug.print("hidden window renames passed\n", .{});
    // Restart again with a hidden client. A switch back must show
    // only the independent window until the explicit Restore.
    try send(w, 8);
    try send(w, 101);
    try visible(first, second, 1);
    if (IsWindowVisible(first) == 0) return error.WrongDesktop;
    try send(w, 6);
    try visible(first, second, 2);
    try expectBox(second, on_second);
    std.debug.print("restart on desktop 2 preserved layout and hidden clients\n", .{});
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
    const newest = try newClient(w, title, second);
    // Give rio time to discover the HWND after native activation.
    Sleep(450);
    try expectFocus(newest, "third client");
    if (PostMessageW(w, 0x111, 5, @bitCast(@intFromPtr(newest))) == 0) return error.PostFailed;
    try expectFocus(second, "Hide restores prior focus");
    try send(w, 6);
    try expectFocus(newest, "first hidden client");
    if (PostMessageW(w, 0x111, 4, @bitCast(@intFromPtr(newest))) == 0) return error.PostFailed;
    for (0..100) |_| {
        if (IsWindow(newest) == 0) break;
        Sleep(50);
    } else return error.DeleteFailed;
    // Windows can reactivate second as soon as newest closes, before
    // rio has observed the deletion. Finish that refresh before forcing
    // focus onto a strip, or the pending fallback can undo the test setup.
    // Command zero only refreshes. A result of one means it was queued.
    for (0..60) |_| {
        var result: usize = 0;
        if (SendMessageTimeoutW(w, 0x111, 0, 0, 2, 3000, &result) == 0) return error.RefreshTimeout;
        if (result == 0) break;
        if (result != 1) return error.PostFailed;
        Sleep(50);
    } else return error.RefreshTimeout;
    try expectFocus(second, "Delete restores prior focus");
    std.debug.print("three-client focus history passed\n", .{});
    // Windows can activate a surviving border strip when the foreground
    // client closes. Force that activation before Delete to exercise the
    // same fallback without depending on the native stacking order.
    var survivor: Rect = undefined;
    if (GetWindowRect(first, &survivor) == 0) return error.LostClient;
    var prev_strip: ?HWND = null;
    while (FindWindowExW(null, prev_strip, wide("Plan9RioFrame"), null)) |edge| {
        prev_strip = edge;
        var frame_pid: u32 = 0;
        var r: Rect = undefined;
        _ = GetWindowThreadProcessId(edge, &frame_pid);
        if (frame_pid != manager_pid or IsWindowVisible(edge) == 0 or GetWindowRect(edge, &r) == 0) continue;
        if (r.right != survivor.left or r.top != survivor.top or r.bottom != survivor.bottom) continue;
        // The driver is a background process. Windows can refuse its
        // activation request while the second client owns the foreground.
        // Borrow only that verified test client's input queue, leaving the
        // manager on its own queue and detaching before testing Delete.
        if (SetForegroundWindow(edge) == 0 and GetForegroundWindow() == second) {
            var pid: u32 = 0;
            const thread = GetWindowThreadProcessId(second, &pid);
            const me = GetCurrentThreadId();
            if (pid != launched_pid or thread == 0 or AttachThreadInput(me, thread, 1) == 0) return error.FocusQueue;
            defer _ = AttachThreadInput(me, thread, 0);
            _ = SetForegroundWindow(edge);
        }
        try expectFocus(edge, "surviving border");
        break;
    } else return error.MissingEdge;
    // A focus change while this request is queued must never close an
    // unrelated application. Require the expected HWND in the manager too.
    if (PostMessageW(w, 0x111, 4, @bitCast(@intFromPtr(second))) == 0) return error.PostFailed;
    for (0..100) |_| {
        if (IsWindow(first) == 0) return error.WrongClientClosed;
        if (IsWindow(second) == 0) break;
        Sleep(50);
    } else return error.DeleteFailed;
    std.debug.print("delete passed\n", .{});
    // Crossing desktops discarded the earlier activation of first.
    // Closing second now returns focus to rio's input window.
    const sink = try waitForWindow(manager_pid, wide("STATIC"));
    try expectFocus(sink, "Delete after desktop round trip");

    try inactiveActions(w, manager_pid, first, title);
    try clientVisibility(w, manager_pid, first);
    // If the saved client closes on the inactive desktop, switching
    // back must leave its visible sibling inactive as well.
    const away = try newClient(w, title, null);
    Sleep(450);
    try expectFocus(away, "client before desktop switch");
    try send(w, 102);
    try visible(first, away, 0);
    try expectFocus(sink, "empty desktop before saved client closes");
    if (PostMessageW(away, 0x10, 0, 0) == 0) return error.PostFailed;
    for (0..100) |_| {
        if (IsWindow(away) == 0) break;
        Sleep(50);
    } else return error.DeleteFailed;
    try send(w, 101);
    try visible(first, away, 1);
    try expectFocus(sink, "saved client closed while away");
    std.debug.print("desktop focus history passed\n", .{});
    const third = try newClient(w, title, null);
    Sleep(450);
    var pid: u32 = 0;
    _ = GetWindowThreadProcessId(third, &pid);
    const process = OpenProcess(0x1000, 0, pid) orelse return error.OpenTestProcess;
    defer _ = CloseHandle(process);
    var r: Rect = undefined;
    var desktop: Rect = undefined;
    if (GetWindowRect(third, &r) == 0 or GetWindowRect(w, &desktop) == 0) return error.LostClient;
    const x = r.left - desktop.left + 40;
    const y = r.top - desktop.top + 40;
    if (x < 0 or y < 0) return error.OutsideDesktop;
    if (PostMessageW(w, 0x111, 4, -1) == 0) return error.PostFailed;
    try mouse(w, 0x204, x, y);
    // MK_SHIFT applies to the release over the selected fixture.
    if (PostMessageW(w, 0x205, 4, @as(isize, y) << 16 | x) == 0) return error.PostFailed;
    var code: u32 = 259;
    for (0..100) |_| {
        if (GetExitCodeProcess(process, &code) == 0) return error.MissingExitStatus;
        if (code != 259) break;
        Sleep(50);
    }
    std.debug.print("Shift-Delete fixture exit code {d}\n", .{code});
    // Plain keys on the background are not rio commands.
    for ([_]usize{ 'H', 'Q', 0x71 }) |key| {
        if (PostMessageW(w, 0x100, key, 0) == 0) return error.PostFailed;
    }
    Sleep(350);
    if (IsWindow(w) == 0) return error.PlainQExitedRio;
    if (IsWindowVisible(first) == 0) return error.DesktopKeyHidClient;
    if (code != 1 or IsWindow(first) == 0) return error.ShiftDeleteFailed;
    std.debug.print("Shift-Delete and desktop key handling passed\n", .{});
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

    // Model an independent app with custom chrome. It still provides
    // sizing and maximize controls but no standard caption.
    const custom = (GetWindowLongW(first, -16) & ~@as(u32, 0xc00000)) | 0x80000000;
    if (SetWindowLongW(first, -16, custom) == 0) return error.StyleFailed;
    _ = SetWindowPos(first, null, 0, 0, 0, 0, 0x37);
    _ = ShowWindow(first, 3);
    if (IsZoomed(first) == 0) return error.MaximizeFailed;
    // One desktop has no button 2 popup except for Shift-Control.
    var blit = try std.process.spawn(init.io, .{ .environ_map = &env, .argv = &.{ args[1], "-nostalgia", "-debug", "-font", "nonexistent-font-for-rio" } });
    defer if (blit.id) |id| {
        _ = TerminateProcess(id, 1);
        _ = blit.wait(init.io) catch {};
    };
    const blit_pid = GetProcessId(blit.id.?);
    const host = try manager(blit_pid);
    const edge = try waitForWindow(blit_pid, wide("Plan9RioFrame"));
    // attach creates the strips before restoring the maximized client.
    // A visible strip means the manager has reached syncFrame.
    for (0..100) |_| {
        if (IsWindowVisible(edge) != 0) break;
        Sleep(50);
    } else return error.MissingEdge;
    var rect: Rect = undefined;
    if (GetWindowRect(edge, &rect) == 0 or (rect.right - rect.left != 3 and rect.bottom - rect.top != 3)) return error.WrongBlitBorder;
    if (IsZoomed(first) != 0 or GetWindowLongW(first, -16) & 0xc40000 != 0x40000) return error.CustomFrameLost;

    const xy = (220 << 16) | 320;
    if (PostMessageW(host, 0x207, 0x1c, xy) == 0) return error.PostFailed;
    const popup = try waitForWindow(blit_pid, wide("Plan9RioMenu"));
    if (GetWindowRect(popup, &rect) == 0 or rect.right - rect.left < 200 or rect.bottom - rect.top > 50) return error.WrongVersionPopup;
    if (PostMessageW(host, 0x208, 0x0c, xy) == 0) return error.PostFailed;
    for (0..100) |_| {
        if (IsWindow(popup) == 0) break;
        Sleep(50);
    } else return error.VersionMenuStuck;
    try send(host, 7);
    for (0..100) |_| {
        if (IsWindow(host) == 0) break;
        Sleep(50);
    } else return error.ExitFailed;
    if (!(try blit.wait(init.io)).success()) return error.RioFailed;
    if (IsZoomed(first) == 0) return error.MaximizeNotRestored;
    _ = ShowWindow(first, 9);
    try expectBox(first, before);
    std.debug.print("Maximized captionless client adoption and restoration passed\n", .{});
    std.debug.print("Blit frames and Shift-Control version popup passed\n", .{});
}
