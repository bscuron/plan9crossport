// A private Windows rio session. Only the primary GUI thread of each
// directly spawned child is queried. Never walk or rearrange the desktop.
const std = @import("std");
const win = std.os.windows;
const HWND = win.HWND;
const Handle = win.HANDLE;
const Str = []const u8;
const Alloc = std.mem.Allocator;
const wide = std.unicode.utf8ToUtf16LeStringLiteral;
const Wide = [*:0]const u16;
const class_name = wide("Plan9Rio");
const title = wide("rio");
const Point = extern struct { x: i32 = 0, y: i32 = 0 };
const Rect = extern struct { left: i32, top: i32, right: i32, bottom: i32 };
const Message = extern struct { hwnd: ?HWND, id: u32, w: usize, l: isize, time: u32, pt: Point, private: u32 };
const Class = extern struct {
    style: u32 = 0,
    proc: *const fn (HWND, u32, usize, isize) callconv(.winapi) isize = procedure,
    extra: i32 = 0,
    window_extra: i32 = 0,
    instance: win.HINSTANCE,
    icon: ?Handle = null,
    cursor: ?Handle,
    background: ?Handle = @ptrFromInt(13),
    menu: ?Wide = null,
    name: Wide = class_name,
};
extern "kernel32" fn GetModuleHandleW(?Wide) callconv(.winapi) ?win.HINSTANCE;
extern "kernel32" fn CreateJobObjectW(?*anyopaque, ?Wide) callconv(.winapi) ?Handle;
extern "kernel32" fn AssignProcessToJobObject(Handle, Handle) callconv(.winapi) i32;
extern "kernel32" fn IsProcessInJob(Handle, Handle, *i32) callconv(.winapi) i32;
extern "kernel32" fn ResumeThread(Handle) callconv(.winapi) u32;
extern "kernel32" fn TerminateProcess(Handle, u32) callconv(.winapi) i32;
extern "kernel32" fn CloseHandle(Handle) callconv(.winapi) i32;
extern "kernel32" fn WaitForSingleObject(Handle, u32) callconv(.winapi) u32;
extern "user32" fn FindWindowW(Wide, Wide) callconv(.winapi) ?HWND;
extern "user32" fn RegisterClassW(*const Class) callconv(.winapi) u16;
extern "user32" fn LoadCursorW(?win.HINSTANCE, Wide) callconv(.winapi) ?Handle;
extern "user32" fn CreateWindowExW(u32, Wide, Wide, u32, i32, i32, i32, i32, ?HWND, ?Handle, win.HINSTANCE, ?*anyopaque) callconv(.winapi) ?HWND;
extern "user32" fn DestroyWindow(HWND) callconv(.winapi) i32;
extern "user32" fn DefWindowProcW(HWND, u32, usize, isize) callconv(.winapi) isize;
extern "user32" fn GetMessageW(*Message, ?HWND, u32, u32) callconv(.winapi) i32;
extern "user32" fn TranslateMessage(*const Message) callconv(.winapi) i32;
extern "user32" fn DispatchMessageW(*const Message) callconv(.winapi) isize;
extern "user32" fn PostMessageW(HWND, u32, usize, isize) callconv(.winapi) i32;
extern "user32" fn SetTimer(HWND, usize, u32, ?*anyopaque) callconv(.winapi) usize;
extern "user32" fn EnumThreadWindows(u32, *const fn (HWND, isize) callconv(.winapi) i32, isize) callconv(.winapi) i32;
extern "user32" fn GetWindowThreadProcessId(HWND, *u32) callconv(.winapi) u32;
extern "user32" fn IsWindowVisible(HWND) callconv(.winapi) i32;
extern "user32" fn ShowWindow(HWND, i32) callconv(.winapi) i32;
extern "kernel32" fn GetCurrentThreadId() callconv(.winapi) u32;
extern "user32" fn AttachThreadInput(u32, u32, i32) callconv(.winapi) i32;
extern "user32" fn SetActiveWindow(HWND) callconv(.winapi) ?HWND;
extern "user32" fn GetForegroundWindow() callconv(.winapi) ?HWND;
extern "user32" fn SetForegroundWindow(HWND) callconv(.winapi) i32;
extern "user32" fn BringWindowToTop(HWND) callconv(.winapi) i32;
extern "user32" fn GetClientRect(HWND, *Rect) callconv(.winapi) i32;
extern "user32" fn ClientToScreen(HWND, *Point) callconv(.winapi) i32;
extern "user32" fn GetWindowTextW(HWND, [*]u16, i32) callconv(.winapi) i32;
extern "user32" fn SetWindowPos(HWND, ?HWND, i32, i32, i32, i32, u32) callconv(.winapi) i32;
extern "user32" fn MoveWindow(HWND, i32, i32, i32, i32, i32) callconv(.winapi) i32;
extern "user32" fn CreatePopupMenu() callconv(.winapi) ?Handle;
extern "user32" fn CreateMenu() callconv(.winapi) ?Handle;
extern "user32" fn AppendMenuW(Handle, u32, usize, Wide) callconv(.winapi) i32;
extern "user32" fn DestroyMenu(Handle) callconv(.winapi) i32;
extern "user32" fn TrackPopupMenu(Handle, u32, i32, i32, i32, HWND, ?*const Rect) callconv(.winapi) i32;
extern "user32" fn GetCursorPos(*Point) callconv(.winapi) i32;
const Client = struct {
    process: Handle,
    pid: u32,
    thread: u32,
    desktop: u8,
    hidden: bool = false,
    hwnd: ?HWND = null,
    fn live(c: Client) bool {
        return WaitForSingleObject(c.process, 0) == 258;
    }
    fn owns(c: Client, h: HWND) bool {
        var pid: u32 = 0;
        return GetWindowThreadProcessId(h, &pid) == c.thread and pid == c.pid and c.live();
    }
    fn window(c: Client) ?HWND {
        const h = c.hwnd orelse return null;
        return if (c.owns(h)) h else null;
    }
    fn find(h: HWND, context: isize) callconv(.winapi) i32 {
        const c: *Client = @ptrFromInt(@as(usize, @bitCast(context)));
        if (IsWindowVisible(h) == 0 or !c.owns(h)) return 1;
        c.hwnd = h;
        return 0;
    }
    fn visible(c: Client, desktop: u8) bool {
        return !c.hidden and c.desktop == desktop;
    }
};
const actions = [_]Wide{ wide("New"), wide("Tile"), wide("Next"), wide("Delete"), wide("Hide"), wide("Restore"), wide("Exit"), wide("Restart") };
const Manager = struct {
    a: Alloc,
    term: Str,
    job: Handle,
    count: u8,
    desktop: u8 = 0,
    clients: std.ArrayList(Client) = .empty,
    current: ?HWND = null,
    exit: bool = false,
    fn new(m: *Manager) !void {
        try m.clients.ensureUnusedCapacity(m.a, 1);
        const cmd = try std.unicode.wtf8ToWtf16LeAllocZ(m.a, m.term);
        defer m.a.free(cmd);
        var startup = std.mem.zeroes(win.STARTUPINFOW);
        startup.cb = @sizeOf(win.STARTUPINFOW);
        var p: win.PROCESS.INFORMATION = undefined;
        if (!win.kernel32.CreateProcessW(null, cmd.ptr, null, null, .FALSE, .{ .create_suspended = true }, null, null, &startup, &p).toBool()) return error.CreateProcess;
        defer _ = CloseHandle(p.hThread);
        errdefer {
            _ = TerminateProcess(p.hProcess, 1);
            _ = CloseHandle(p.hProcess);
        }
        var inside: i32 = 0;
        if (AssignProcessToJobObject(m.job, p.hProcess) == 0 or IsProcessInJob(p.hProcess, m.job, &inside) == 0 or inside == 0) return error.AssignJob;
        if (ResumeThread(p.hThread) == 0xffffffff) return error.ResumeThread;
        m.clients.appendAssumeCapacity(.{ .process = p.hProcess, .thread = p.dwThreadId, .pid = p.dwProcessId, .desktop = m.desktop });
    }
    fn focus(m: *Manager, h: HWND) void {
        m.current = h;
        // Win32 activation is per input queue. Join only the two verified
        // session clients for the duration of this focus transfer.
        const me = GetCurrentThreadId();
        var tid: u32 = 0;
        var other: u32 = 0;
        const current = GetForegroundWindow();
        for (m.clients.items) |c| {
            const winh = c.window() orelse continue;
            if (current == winh) other = c.thread;
            if (h == winh) tid = c.thread;
        }
        if (tid == 0 or tid == other) return;
        const attached = other != 0 and AttachThreadInput(me, other, 1) != 0;
        defer if (attached) {
            _ = AttachThreadInput(me, other, 0);
        };
        const target = AttachThreadInput(me, tid, 1) != 0;
        defer if (target) {
            _ = AttachThreadInput(me, tid, 0);
        };
        _ = SetActiveWindow(h);
        _ = BringWindowToTop(h);
        _ = SetForegroundWindow(h);
    }
    fn refresh(m: *Manager) void {
        const foreground = GetForegroundWindow();
        var i: usize = 0;
        while (i < m.clients.items.len) {
            const c = &m.clients.items[i];
            if (!c.live()) {
                _ = CloseHandle(c.process);
                if (c.hwnd == m.current) m.current = null;
                _ = m.clients.orderedRemove(i);
                continue;
            }
            if (c.window() == null) {
                c.hwnd = null;
                _ = EnumThreadWindows(c.thread, Client.find, @bitCast(@intFromPtr(c)));
                if (c.window()) |h| {
                    if (c.visible(m.desktop)) m.focus(h) else _ = ShowWindow(h, 0);
                }
            } else if (c.hwnd == foreground and c.visible(m.desktop)) m.current = c.hwnd;
            i += 1;
        }
    }
    fn deinit(m: *Manager) void {
        for (m.clients.items) |c| {
            if (!c.visible(m.desktop)) if (c.window()) |h| {
                _ = ShowWindow(h, 4);
            };
            _ = CloseHandle(c.process);
        }
        m.clients.deinit(m.a);
        _ = CloseHandle(m.job);
    }
    fn next(m: *Manager) void {
        const list = m.clients.items;
        var at: usize = 0;
        for (list, 0..) |c, i| if (c.hwnd == m.current) {
            at = i + 1;
            break;
        };
        for (0..list.len) |j| {
            const c = list[(at + j) % list.len];
            if (c.visible(m.desktop)) if (c.window()) |h| return m.focus(h);
        }
        m.current = null;
    }
    fn switchTo(m: *Manager, desktop: u8) void {
        if (desktop >= m.count or desktop == m.desktop) return;
        for (m.clients.items) |c| {
            if (c.visible(m.desktop) == c.visible(desktop)) continue;
            if (c.window()) |h| _ = ShowWindow(h, if (c.visible(desktop)) 4 else 0);
        }
        m.desktop = desktop;
        m.current = null;
        m.next();
    }
    fn tile(m: *Manager, host: HWND) void {
        var origin = Point{};
        var r: Rect = undefined;
        if (GetClientRect(host, &r) == 0 or ClientToScreen(host, &origin) == 0) return;
        var n: i32 = 0;
        for (m.clients.items) |c| if (c.visible(m.desktop) and c.window() != null) {
            n += 1;
        };
        if (n == 0) return;
        var cols: i32 = 1;
        while (cols * cols < n) cols += 1;
        const rows = @divTrunc(n + cols - 1, cols);
        const dx = @divTrunc(r.right, cols);
        const dy = @divTrunc(r.bottom, rows);
        if (dx < 10 or dy < 10) return;
        var i: i32 = 0;
        for (m.clients.items) |c| {
            if (!c.visible(m.desktop)) continue;
            const h = c.window() orelse continue;
            _ = MoveWindow(h, origin.x + @mod(i, cols) * dx + 3, origin.y + @divTrunc(i, cols) * dy + 3, dx - 6, dy - 6, 1);
            _ = BringWindowToTop(h);
            i += 1;
        }
    }
    fn raiseClients(m: *Manager) void {
        // The host and its managed clients are independent top-level windows.
        // Keep the rio background below visible clients when its menu is clicked.
        for ([_]bool{ false, true }) |last| for (m.clients.items) |c| {
            if (!c.visible(m.desktop) or (m.current == c.hwnd) != last) continue;
            const h = c.window() orelse continue;
            _ = SetWindowPos(h, null, 0, 0, 0, 0, 0x13);
        };
    }
    fn restore(m: *Manager, wanted: ?HWND) void {
        var i = m.clients.items.len;
        while (i > 0) {
            i -= 1;
            const c = &m.clients.items[i];
            if (!c.hidden or c.desktop != m.desktop) continue;
            const h = c.window() orelse continue;
            if (wanted != null and wanted != h) continue;
            c.hidden = false;
            _ = ShowWindow(h, 4);
            m.focus(h);
            return;
        }
    }
    fn command(m: *Manager, host: HWND, id: usize) void {
        m.refresh();
        switch (id) {
            1 => m.new() catch |err| std.debug.print("rio: {s}\n", .{@errorName(err)}),
            2 => m.tile(host),
            3 => m.next(),
            4, 5 => {
                if (m.current == null) m.next();
                for (m.clients.items) |*c| {
                    if (!c.visible(m.desktop) or c.hwnd != m.current) continue;
                    const h = c.window() orelse continue;
                    if (id == 4) _ = PostMessageW(h, 0x10, 0, 0) else {
                        c.hidden = true;
                        _ = ShowWindow(h, 0);
                        m.next();
                    }
                    break;
                }
            },
            6 => m.restore(null),
            10, 11 => {
                if (m.current == null) m.next();
                for (m.clients.items) |c| {
                    if (!c.visible(m.desktop) or c.hwnd != m.current) continue;
                    const h = c.window() orelse continue;
                    m.focus(h);
                    // Let Windows handle drag tracking, constraints and cancellation.
                    _ = PostMessageW(h, 0x112, if (id == 10) 0xf010 else 0xf000, 0);
                    break;
                }
            },
            7 => m.exit = true,
            8 => {
                m.switchTo(0);
                m.tile(host);
            },
            101...112 => m.switchTo(@intCast(id - 101)),
            else => {},
        }
    }
    fn menu(m: *Manager, host: HWND, desktops: bool) void {
        const popup = CreatePopupMenu() orelse return;
        defer _ = DestroyMenu(popup);
        var hidden: std.ArrayList(HWND) = .empty;
        defer hidden.deinit(m.a);
        if (desktops) {
            for (0..m.count) |i| {
                var buf: [24]u8 = undefined;
                const name = std.fmt.bufPrint(&buf, "Desktop {d}", .{i + 1}) catch continue;
                const label = std.unicode.utf8ToUtf16LeAllocZ(m.a, name) catch continue;
                defer m.a.free(label);
                _ = AppendMenuW(popup, if (i == m.desktop) 8 else 0, 101 + i, label);
            }
        } else {
            for (actions, 1..) |label, i| _ = AppendMenuW(popup, 0, i, label);
            _ = AppendMenuW(popup, 0, 10, wide("Move"));
            _ = AppendMenuW(popup, 0, 11, wide("Reshape"));
            for (m.clients.items) |c| {
                if (!c.hidden or c.desktop != m.desktop) continue;
                const h = c.window() orelse continue;
                if (hidden.items.len == 0) _ = AppendMenuW(popup, 0x800, 0, wide(""));
                var buf: [256:0]u16 = undefined;
                const n = GetWindowTextW(h, &buf, buf.len);
                hidden.append(m.a, h) catch break;
                _ = AppendMenuW(popup, 0, 200 + hidden.items.len, if (n <= 0) wide("Untitled") else &buf);
            }
        }
        var pt: Point = undefined;
        if (GetCursorPos(&pt) == 0) return;
        const id = TrackPopupMenu(popup, 0x102, pt.x, pt.y, 0, host, null);
        if (id >= 201) {
            const index: usize = @intCast(id - 201);
            if (index < hidden.items.len) m.restore(hidden.items[index]);
        } else if (id > 0) m.command(host, @intCast(id));
    }
};
threadlocal var active: ?*Manager = null;
fn procedure(hwnd: HWND, msg: u32, w: usize, l: isize) callconv(.winapi) isize {
    const m = active orelse return DefWindowProcW(hwnd, msg, w, l);
    switch (msg) {
        0x06 => {
            if ((w & 0xffff) != 0) _ = PostMessageW(hwnd, 0x8001, 0, 0);
            return DefWindowProcW(hwnd, msg, w, l);
        },
        0x8001 => m.raiseClients(),
        0x10 => m.exit = true,
        0x113 => m.refresh(),
        0x111 => if (w == 9) m.menu(hwnd, true) else m.command(hwnd, w & 0xffff),
        0x204 => m.menu(hwnd, false),
        0x207 => m.menu(hwnd, true),
        0x20a => {
            const delta: i16 = @bitCast(@as(u16, @truncate(w >> 16)));
            m.switchTo((m.desktop + if (delta > 0) m.count - 1 else @as(u8, 1)) % m.count);
        },
        0x100 => switch (w) {
            'N' => m.command(hwnd, 1),
            'T' => m.command(hwnd, 2),
            9 => m.command(hwnd, 3),
            'H' => m.command(hwnd, 5),
            'R' => m.command(hwnd, 6),
            'Q' => m.command(hwnd, 7),
            0x70...0x7b => m.command(hwnd, w - 0x70 + 101),
            else => return DefWindowProcW(hwnd, msg, w, l),
        },
        else => return DefWindowProcW(hwnd, msg, w, l),
    }
    return 0;
}
pub fn run(io: std.Io, a: Alloc, term: ?Str, count: u8, action: ?usize) !u8 {
    if (action) |id| {
        const hwnd = FindWindowW(class_name, title) orelse return error.NoRio;
        if (PostMessageW(hwnd, 0x111, id, 0) == 0) return error.SendCommand;
        return 0;
    }
    const instance = GetModuleHandleW(null) orelse return error.NoModule;
    const cls = Class{ .instance = instance, .cursor = LoadCursorW(null, @ptrFromInt(32512)) };
    if (RegisterClassW(&cls) == 0) return error.RegisterClass;
    const bin = try std.process.executableDirPathAlloc(io, a);
    defer a.free(bin);
    const default = try std.fmt.allocPrint(a, "\"{s}\\9.exe\" 9term", .{bin});
    defer a.free(default);
    var manager = Manager{ .a = a, .term = term orelse default, .count = count, .job = CreateJobObjectW(null, null) orelse return error.CreateJob };
    defer manager.deinit();
    active = &manager;
    defer active = null;
    const bar = CreateMenu() orelse return error.CreateMenu;
    for (actions[0..6], 1..) |label, i| _ = AppendMenuW(bar, 0, i, label);
    _ = AppendMenuW(bar, 0, 10, wide("Move"));
    _ = AppendMenuW(bar, 0, 11, wide("Reshape"));
    _ = AppendMenuW(bar, 0, 9, wide("Desktops"));
    _ = AppendMenuW(bar, 0, 7, wide("Exit"));
    const host = CreateWindowExW(0, class_name, title, 0x10cf0000, 40, 40, 960, 650, null, bar, instance, null) orelse {
        _ = DestroyMenu(bar);
        return error.CreateWindow;
    };
    defer _ = DestroyWindow(host);
    if (SetTimer(host, 1, 60, null) == 0) return error.Timer;
    while (!manager.exit) {
        var msg: Message = undefined;
        const rc = GetMessageW(&msg, null, 0, 0);
        if (rc <= 0) break;
        _ = TranslateMessage(&msg);
        _ = DispatchMessageW(&msg);
    }
    return 0;
}
