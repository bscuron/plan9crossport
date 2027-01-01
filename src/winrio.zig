// Windows rio. Keep regular applications top-level. Each decoration is
// a separate hollow window directly behind its client in the Z order.
const ui = @import("rioui.zig");
const border_cursors = @import("riocursors.zig");
const frame_class = wide("Plan9RioFrame");
threadlocal var border: i32 = 4;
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
const monitors = @import("riomonitors.zig");
const Rect = monitors.Rect;
extern "user32" fn SetWindowRgn(HWND, ?Handle, i32) callconv(.winapi) i32;
extern "gdi32" fn CreateRectRgn(i32, i32, i32, i32) callconv(.winapi) ?Handle;
extern "gdi32" fn CombineRgn(Handle, Handle, Handle, i32) callconv(.winapi) i32;
const Message = extern struct { hwnd: ?HWND, id: u32, w: usize, l: isize, time: u32, pt: Point, private: u32 };
const Class = extern struct {
    style: u32 = 0,
    proc: *const fn (HWND, u32, usize, isize) callconv(.winapi) isize = procedure,
    extra: i32 = 0,
    window_extra: i32 = 0,
    instance: win.HINSTANCE,
    icon: ?Handle = null,
    cursor: ?Handle,
    background: ?Handle = null,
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
extern "kernel32" fn GetExitCodeProcess(Handle, *u32) callconv(.winapi) i32;
extern "kernel32" fn WaitForSingleObject(Handle, u32) callconv(.winapi) u32;
extern "user32" fn FindWindowW(Wide, Wide) callconv(.winapi) ?HWND;
extern "user32" fn RegisterClassW(*const Class) callconv(.winapi) u16;
extern "user32" fn CreateWindowExW(u32, Wide, Wide, u32, i32, i32, i32, i32, ?HWND, ?Handle, win.HINSTANCE, ?*anyopaque) callconv(.winapi) ?HWND;
extern "user32" fn DestroyWindow(HWND) callconv(.winapi) i32;
extern "user32" fn DefWindowProcW(HWND, u32, usize, isize) callconv(.winapi) isize;
extern "user32" fn GetMessageW(*Message, ?HWND, u32, u32) callconv(.winapi) i32;
extern "user32" fn TranslateMessage(*const Message) callconv(.winapi) i32;
extern "user32" fn DispatchMessageW(*const Message) callconv(.winapi) isize;
extern "user32" fn PostMessageW(HWND, u32, usize, isize) callconv(.winapi) i32;
extern "user32" fn KillTimer(HWND, usize) callconv(.winapi) i32;
extern "user32" fn SetTimer(HWND, usize, u32, ?*anyopaque) callconv(.winapi) usize;
extern "user32" fn GetWindowThreadProcessId(HWND, *u32) callconv(.winapi) u32;
extern "user32" fn IsWindowVisible(HWND) callconv(.winapi) i32;
extern "user32" fn ShowWindow(HWND, i32) callconv(.winapi) i32;
extern "user32" fn BringWindowToTop(HWND) callconv(.winapi) i32;
extern "user32" fn SetWindowPos(HWND, ?HWND, i32, i32, i32, i32, u32) callconv(.winapi) i32;
extern "user32" fn GetWindowRect(HWND, *Rect) callconv(.winapi) i32;
extern "user32" fn GetWindowLongW(HWND, i32) callconv(.winapi) u32;
extern "user32" fn SetWindowLongW(HWND, i32, u32) callconv(.winapi) u32;
extern "user32" fn MapWindowPoints(?HWND, ?HWND, *Point, u32) callconv(.winapi) i32;
extern "user32" fn GetCapture() callconv(.winapi) ?HWND;
extern "user32" fn GetCursorPos(*Point) callconv(.winapi) i32;
extern "user32" fn SetWindowsHookExW(i32, *const fn (i32, usize, isize) callconv(.winapi) isize, win.HINSTANCE, u32) callconv(.winapi) ?Handle;
extern "user32" fn UnhookWindowsHookEx(Handle) callconv(.winapi) i32;
extern "user32" fn CallNextHookEx(?Handle, i32, usize, isize) callconv(.winapi) isize;
const shuffle_message = 0x8001;
threadlocal var tab_held = false;

// WH_KEYBOARD_LL runs on the installing thread. Only handle Alt+Tab.
// Keep enumeration and focus changes out of the input callback.
fn tabHook(code: i32, message: usize, data: isize) callconv(.winapi) isize {
    if (code == 0) {
        const event: *const extern struct { key: u32, scan: u32, flags: u32 } = @ptrFromInt(@as(usize, @bitCast(data)));
        if (event.key == 9) {
            if (event.flags & 0x80 != 0) {
                if (tab_held) {
                    tab_held = false;
                    return 1;
                }
            } else if ((event.flags & 0x20 != 0 or GetAsyncKeyState(0x12) < 0) and GetAsyncKeyState(0x11) >= 0 and
                GetAsyncKeyState(0x5b) >= 0 and GetAsyncKeyState(0x5c) >= 0)
            {
                if (active) |m| if (m.host) |h| {
                    if (PostMessageW(h, shuffle_message, @intFromBool(GetAsyncKeyState(0x10) < 0), 0) != 0) {
                        tab_held = true;
                        return 1;
                    }
                };
            }
        }
    }
    return CallNextHookEx(null, code, message, data);
}

// Background capture cannot guarantee a pick over a foreign window.
// During menu picks consume button edges (including wheel ticks), leaving
// motion and hit testing to the normal message loop. Consumed events
// need not update GetAsyncKeyState, so track the chord here for ungrab.
fn pickButton(code: i32, message: usize, data: isize) callconv(.winapi) isize {
    if (code == 0 and message >= 0x201 and message <= 0x20e) {
        if (active) |m| if (m.host) |host| {
            if (m.grabbingPick()) {
                const Mouse = extern struct { point: Point, data: u32 };
                const event: *const Mouse = @ptrFromInt(@as(usize, @bitCast(data)));
                const mask: usize = switch (message) {
                    0x201, 0x202 => 1,
                    0x204, 0x205 => 2,
                    0x207, 0x208 => 16,
                    0x20b, 0x20c => if (event.data >> 16 == 1) 32 else 64,
                    else => 0, // wheel ticks have no separate release
                };
                const buttons = switch (message) {
                    0x201, 0x204, 0x207, 0x20b => m.pick_buttons | mask,
                    else => m.pick_buttons & ~mask,
                };
                // Native capture must see the initiating button come up.
                // Consume the other buttons, which can otherwise reach
                // foreign controls when the drag loses foreground.
                if (mask != 0 and mask == m.native_button and buttons & mask == 0) {
                    // Only this release belongs to the native press. A
                    // second click during the chord belongs to ungrab.
                    m.native_button = 0;
                    m.pick_buttons = buttons;
                    return CallNextHookEx(null, code, message, data);
                }
                var p = event.point;
                _ = MapWindowPoints(null, host, &p, 1);
                // selectwin reports Shift at release, even if the key is
                // already up by the time Delete handles the queued click.
                const keys = if (message == 0x205 and m.select == 4 and GetAsyncKeyState(0x10) < 0) buttons | 4 else buttons;
                if (PostMessageW(host, ui.grab_message, message | (keys << 16), ui.mousePoint(p.x, p.y)) != 0) {
                    m.pick_buttons = buttons;
                    return 1;
                }
            }
        };
    }
    return CallNextHookEx(null, code, message, data);
}

extern "user32" fn GetAsyncKeyState(i32) callconv(.winapi) i16;
extern "user32" fn SetCapture(HWND) callconv(.winapi) ?HWND;
extern "user32" fn ReleaseCapture() callconv(.winapi) i32;
extern "user32" fn GetPropW(HWND, Wide) callconv(.winapi) ?Handle;
extern "user32" fn InvalidateRect(HWND, ?*const Rect, i32) callconv(.winapi) i32;
const Paint = extern struct { dc: Handle, erase: i32, rect: Rect, restore: i32, update: i32, reserved: [32]u8 };
extern "user32" fn BeginPaint(HWND, *Paint) callconv(.winapi) ?Handle;
extern "user32" fn EndPaint(HWND, *const Paint) callconv(.winapi) i32;
extern "user32" fn FillRect(Handle, *const Rect, Handle) callconv(.winapi) i32;
extern "gdi32" fn CreateSolidBrush(u32) callconv(.winapi) ?Handle;
extern "gdi32" fn DeleteObject(Handle) callconv(.winapi) i32;
fn point(l: isize) Point {
    const bits: usize = @bitCast(l);
    return .{ .x = @as(i16, @bitCast(@as(u16, @truncate(bits)))), .y = @as(i16, @bitCast(@as(u16, @truncate(bits >> 16)))) };
}
extern "kernel32" fn GetCurrentProcessId() callconv(.winapi) u32;
extern "kernel32" fn OpenProcess(u32, i32, u32) callconv(.winapi) ?Handle;
extern "user32" fn EnumWindows(*const fn (HWND, isize) callconv(.winapi) i32, isize) callconv(.winapi) i32;
extern "user32" fn GetShellWindow() callconv(.winapi) ?HWND;
extern "user32" fn GetWindow(HWND, u32) callconv(.winapi) ?HWND;
extern "user32" fn IsIconic(HWND) callconv(.winapi) i32;
extern "user32" fn IsZoomed(HWND) callconv(.winapi) i32;
extern "user32" fn IsHungAppWindow(HWND) callconv(.winapi) i32;
extern "user32" fn SystemParametersInfoW(u32, u32, *Rect, u32) callconv(.winapi) i32;
extern "user32" fn GetForegroundWindow() callconv(.winapi) ?HWND;
extern "user32" fn SetForegroundWindow(HWND) callconv(.winapi) i32;
extern "user32" fn GetClassNameW(HWND, [*]u16, i32) callconv(.winapi) i32;
extern "user32" fn WindowFromPoint(Point) callconv(.winapi) ?HWND;
extern "user32" fn GetAncestor(HWND, u32) callconv(.winapi) ?HWND;
extern "kernel32" fn GetCurrentThreadId() callconv(.winapi) u32;
extern "user32" fn AttachThreadInput(u32, u32, i32) callconv(.winapi) i32;
extern "user32" fn SetActiveWindow(HWND) callconv(.winapi) ?HWND;
extern "kernel32" fn LoadLibraryW(Wide) callconv(.winapi) ?win.HMODULE;
extern "kernel32" fn FreeLibrary(win.HMODULE) callconv(.winapi) i32;
extern "kernel32" fn GetProcAddress(win.HMODULE, [*:0]const u8) callconv(.winapi) ?*anyopaque;
const DwmGet = *const fn (HWND, u32, *anyopaque, u32) callconv(.winapi) i32;
// DWM reports physical pixels. Use that same coordinate space for our
// monitor survey, client rectangles, frame HWNDs and pointer coordinates.
const SetThreadDpi = *const fn (isize) callconv(.winapi) isize;
fn threadDpi() ?SetThreadDpi {
    const user32 = GetModuleHandleW(wide("user32.dll")) orelse return null;
    return @ptrCast(GetProcAddress(@ptrCast(user32), "SetThreadDpiAwarenessContext") orelse return null);
}

const FrameInsets = struct {
    left: i32 = 0,
    top: i32 = 0,
    right: i32 = 0,
    bottom: i32 = 0,

    fn measure(window: Rect, visible: Rect) FrameInsets {
        // Skip stale rectangles during minimize/restore and asynchronous
        // moves. A visible frame must be contained in the native one.
        if (visible.left < window.left or visible.top < window.top or
            visible.right > window.right or visible.bottom > window.bottom or
            visible.left >= visible.right or visible.top >= visible.bottom) return .{};
        return .{ .left = visible.left - window.left, .top = visible.top - window.top, .right = window.right - visible.right, .bottom = window.bottom - visible.bottom };
    }
    fn read(h: HWND, window: Rect) FrameInsets {
        const m = active orelse return .{};
        if (!m.physical) return .{};
        const query = m.dwm orelse return .{};
        var visible: Rect = undefined;
        // DWMWA_EXTENDED_FRAME_BOUNDS excludes invisible resize margins.
        if (query(h, 9, &visible, @sizeOf(Rect)) != 0) return .{};
        return measure(window, visible);
    }
    fn inner(d: FrameInsets, window: Rect) Rect {
        return .{ .left = window.left + d.left, .top = window.top + d.top, .right = window.right - d.right, .bottom = window.bottom - d.bottom };
    }
    fn outer(d: FrameInsets, frame: Rect, edge: i32) Rect {
        return .{ .left = frame.left + edge - d.left, .top = frame.top + edge - d.top, .right = frame.right - edge + d.right, .bottom = frame.bottom - edge + d.bottom };
    }
};
const bottom: HWND = @ptrFromInt(1);
fn workarea() Rect {
    var r: Rect = undefined;
    if (SystemParametersInfoW(0x30, 0, &r, 0) == 0) return .{ .left = 0, .top = 0, .right = 960, .bottom = 650 };
    return r;
}
const Box = struct {
    x: i32,
    y: i32,
    w: i32,
    h: i32,
    fn rect(b: Box) Rect {
        return .{ .left = b.x, .top = b.y, .right = b.x + b.w, .bottom = b.y + b.h };
    }
    fn interactive(box: Box, host: HWND) Box {
        // Preserve the grab offset when the pointer reaches a screen edge.
        // Fall back to placement only if the entire frame would disappear.
        if (active) |m| {
            for (m.areas.items) |r| {
                if (box.x < r.right and box.x + box.w > r.left and box.y < r.bottom and box.y + box.h > r.top) return box;
            }
        }
        return box.fit(host);
    }
    fn fit(b: Box, host: HWND) Box {
        var r: Rect = undefined;
        if (GetWindowRect(host, &r) == 0) return b;
        if (active) |m| {
            const areas = m.areas.items;
            if (areas.len > 1) {
                // Allow intentional cross-monitor sweeps. Keep a frame wholly
                // in the nearest work area if it would disappear in a gap.
                var hits: usize = 0;
                for (areas) |a| {
                    if (b.x < a.right and b.x + b.w > a.left and b.y < a.bottom and b.y + b.h > a.top) hits += 1;
                }
                if (hits < 2) r = areas[monitors.nearest(areas, b.rect())];
            }
        }
        const w = std.math.clamp(b.w, 64, @max(64, r.right - r.left));
        const h = std.math.clamp(b.h, 48, @max(48, r.bottom - r.top));
        return .{ .x = std.math.clamp(b.x, r.left, @max(r.left, r.right - w)), .y = std.math.clamp(b.y, r.top, @max(r.top, r.bottom - h)), .w = w, .h = h };
    }
    fn unpack(l: isize) ?Box {
        if (@sizeOf(usize) < 8 or l == 0) return null;
        const packed_rect: u64 = @intCast(@as(usize, @bitCast(l)));
        const x: i32 = @intCast(packed_rect & 65535);
        const y: i32 = @intCast((packed_rect >> 16) & 65535);
        const w = @as(i32, @intCast((packed_rect >> 32) & 65535)) - x;
        const h = @as(i32, @intCast(packed_rect >> 48)) - y;
        return if (w <= 0 or h <= 0) null else .{ .x = x, .y = y, .w = w, .h = h };
    }
};
const Saved = struct {
    style: u32,
    ex: u32,
    r: Rect,
    maximized: bool = false,
    stripped: bool = false,
};

const caption = 0x00c00000;
const thick_frame = 0x00040000;
const system_menu = 0x00080000;
const min_max_boxes = 0x00030000;
const app_window = 0x00040000;
const tool_window = 0x80;
const no_activate = 0x08000000;
const topmost = 8;

fn applicationWindow(style: u32, ex: u32, owned: bool, owner_visible: bool) bool {
    // An owner is not a parent. Taskbar applications can have a hidden
    // owner, while menus, transient dialogs and tool windows stay separate.
    if (style & 0x48000000 != 0 or ex & (no_activate | tool_window) != 0) return false;
    const app = ex & app_window != 0;
    const resizable = style & thick_frame != 0;
    if (owned and !app and (owner_visible or !resizable)) return false;
    if (ex & topmost != 0 and !app) return false;
    return app or resizable or style & caption == caption or style & (system_menu | min_max_boxes) != 0;
}

test "Win32 application windows can draw their own captions" {
    const expect = std.testing.expect;
    try expect(applicationWindow(0x80cf0000, 0, false, false));
    try expect(applicationWindow(0x80040000, 0, false, false));
    try expect(applicationWindow(0x80080000, 0, false, false));
    try expect(applicationWindow(0x80040000, 0, true, false));
    try expect(applicationWindow(0x80000000, app_window, true, true));
    try expect(!applicationWindow(0x80000000, 0, false, false));
    try expect(!applicationWindow(0x80cf0000, 0, true, true));
    try expect(!applicationWindow(0x40cf0000, app_window, false, false));
    try expect(!applicationWindow(0x80cf0000, tool_window, false, false));
    try expect(!applicationWindow(0x80cf0000, no_activate, false, false));
}
const corner = 25;
const Drag = struct {
    frame: HWND,
    base: Box,
    anchor: Point,
    left: bool,
    right: bool,
    top: bool,
    bottom: bool,
    pulled: bool = false,
    down: u32 = 0x201,
    last: ?Point = null,

    fn pointer(d: Drag) void {
        const b = d.base;
        if (d.down == 0x204) ui.pointer(.box) else border_cursors.hover(d.anchor.x - b.x, d.anchor.y - b.y, b.w, b.h, corner);
    }
    fn key(d: Drag) i32 {
        return switch (d.down) {
            0x201 => 1, // VK_LBUTTON
            0x204 => 2, // VK_RBUTTON
            0x207 => 4, // VK_MBUTTON
            else => unreachable,
        };
    }

    fn rect(d: *Drag, p: Point) Box {
        var b = d.base;
        if (!(d.left or d.right or d.top or d.bottom)) {
            b.x += p.x - d.anchor.x;
            b.y += p.y - d.anchor.y;
            return b;
        }
        // rio/grab.c pullcalc keeps a stationary click from changing the
        // size. Once the pointer leaves the border, the edge follows it
        // directly, even if the press was a few pixels inside the edge.
        if (!d.pulled) {
            const xoff = if (d.left) p.x - b.x else if (d.right) b.x + b.w - p.x else 0;
            const yoff = if (d.top) p.y - b.y else if (d.bottom) b.y + b.h - p.y else 0;
            const vertical_edge = d.anchor.x <= b.x + border or d.anchor.x >= b.x + b.w - border;
            const xlimit: i32 = if (vertical_edge) border else corner;
            const ylimit: i32 = if (vertical_edge) corner else border;
            if (xoff >= 0 and xoff <= xlimit and yoff >= 0 and yoff <= ylimit) return b;
            d.pulled = true;
        }
        // pullcalc permits dragging through the far side. Keep the
        // opposite outer edge fixed and normalize each axis independently.
        if (d.left or d.right) {
            const fixed = if (d.left) b.x + b.w else b.x;
            b.x = @min(p.x, fixed);
            b.w = @max(p.x, fixed) - b.x;
        }
        if (d.top or d.bottom) {
            const fixed = if (d.top) b.y + b.h else b.y;
            b.y = @min(p.y, fixed);
            b.h = @max(p.y, fixed) - b.y;
        }
        return b;
    }
};
const Client = struct {
    process: Handle,
    pid: u32,
    thread: u32,
    desktop: u8,
    activation: u64 = 0,
    stack_order: i64 = 0,
    // Explicit Hide, a desktop switch and a client withdrawing its own
    // window all clear WS_VISIBLE, but only Hide transfers on remap.
    state: enum { mapped, hidden, off_desktop, withdrawn } = .mapped,
    hold: bool = false,
    hwnd: ?HWND = null,
    frames: [4]?HWND = @splat(null),
    saved: Saved = undefined,
    box: Box = undefined,
    // Only a terminal created with a New sweep has a requested frame.
    // Keep that distinction for Reshape and border pulls until restart.
    requested: ?Box = null,
    // After a DPI change DWM can publish new margins one refresh later.
    placement: ?struct { frame: Rect, native: Rect } = null,
    borderless: bool = false,
    fn destroyFrames(c: *Client) void {
        for (&c.frames) |*f| if (f.*) |handle| {
            f.* = null;
            _ = DestroyWindow(handle);
        };
    }
    fn hideFrames(c: Client) void {
        for (c.frames) |maybe| if (maybe) |f| {
            if (IsWindowVisible(f) != 0) _ = ShowWindow(f, 0);
        };
    }
    fn repaint(c: Client) void {
        for (c.frames) |maybe| if (maybe) |f| {
            _ = InvalidateRect(f, null, 1);
        };
    }
    fn show(c: *Client, visible_: bool) void {
        const h = c.window() orelse return;
        _ = ShowWindow(h, if (visible_) 4 else 0);
        if (!visible_) {
            c.hideFrames();
        } else c.syncFrame();
    }
    fn position(c: *Client, h: HWND, frame: Rect, margins: FrameInsets) void {
        const native = margins.outer(frame, border);
        c.placement = null;
        if (SetWindowPos(h, null, native.left, native.top, @max(1, native.right - native.left), @max(1, native.bottom - native.top), 0x34) != 0)
            c.placement = .{ .frame = frame, .native = native };
    }
    fn fitFrame(c: *Client, h: HWND, frame: Rect) void {
        c.borderless = false;
        var raw: Rect = undefined;
        if (GetWindowRect(h, &raw) != 0) c.position(h, frame, FrameInsets.read(h, raw));
    }
    // A native maximized rectangle extends outside the work area. Give
    // the app that monitor's work area with all four rio edges reachable.
    fn fitMaximized(c: *Client, h: HWND, r: Rect) void {
        const areas = active.?.areas.items;
        const a = if (areas.len != 0) areas[monitors.nearest(areas, r)] else workarea();
        if (IsZoomed(h) != 0) _ = ShowWindow(h, 9);
        c.fitFrame(h, a);
    }
    fn syncFrame(c: *Client) void {
        if (c.frames[0] == null) return;
        const h = c.window() orelse return;
        if (IsWindowVisible(h) == 0 or IsIconic(h) != 0) {
            c.hideFrames();
            return;
        }
        var r: Rect = undefined;
        if (GetWindowRect(h, &r) == 0) return;
        if (IsZoomed(h) != 0) {
            c.fitMaximized(h, r);
            if (GetWindowRect(h, &r) == 0) return;
        }
        var margins = FrameInsets.read(h, r);
        if (c.placement) |last| {
            // If the app moved or constrained its own size, follow it.
            if (!std.meta.eql(last.native, r)) {
                c.placement = null;
            } else if (!std.meta.eql(margins.outer(last.frame, border), r)) {
                c.position(h, last.frame, margins);
                if (GetWindowRect(h, &r) == 0) return;
                margins = FrameInsets.read(h, r);
            }
        }
        r = margins.inner(r);
        const b = Box{ .x = r.left - border, .y = r.top - border, .w = r.right - r.left + 2 * border, .h = r.bottom - r.top + 2 * border };
        // Four narrow popups keep input and painting out of the client's
        // interior even when the host misplaces a shaped window region.
        const strips = [_]Box{
            .{ .x = b.x, .y = b.y, .w = b.w, .h = border },
            .{ .x = b.x, .y = r.bottom, .w = b.w, .h = border },
            .{ .x = b.x, .y = r.top, .w = border, .h = r.bottom - r.top },
            .{ .x = r.right, .y = r.top, .w = border, .h = r.bottom - r.top },
        };
        const moved = !std.meta.eql(b, c.box);
        c.box = b;
        // configurereq suppresses the frame for a client's screen-sized
        // request, even when offset. After Move the outline starts at
        // the client origin, so repeated moves preserve the same offset.
        if (c.placement == null) {
            c.borderless = if (@import("winmonitors.zig").screenForWindow(h)) |screen|
                r.right - r.left >= screen.right - screen.left and
                    r.bottom - r.top >= screen.bottom - screen.top
            else
                false;
        } else if (c.borderless) {
            c.box.x = r.left;
            c.box.y = r.top;
        }
        if (c.borderless) return c.hideFrames();
        var above = h;
        for (c.frames, strips) |maybe, edge| {
            const f = maybe orelse return;
            // The native resize margins can receive mouse input even
            // though they are transparent. Stack strips just above the
            // client so all four edges remain visible and draggable.
            const previous = GetWindow(above, 3);
            if (moved or previous != f or IsWindowVisible(f) == 0) {
                const after = if (previous) |prev| if (GetWindowLongW(prev, -20) & topmost != 0) null else prev else null;
                _ = SetWindowPos(f, after, edge.x, edge.y, edge.w, edge.h, if (previous == f) 0x54 else 0x50);
            }
            above = f;
        }
    }
    fn layout(c: *Client, host: HWND, box: Box) void {
        c.place(box.fit(host));
    }
    fn place(c: *Client, b: Box) void {
        const h = c.window() orelse return;
        if (IsZoomed(h) != 0 or IsIconic(h) != 0) _ = ShowWindow(h, 9);
        // menu.c moves the parent alone when the size is unchanged.
        // Its borderless child stays at the outline origin in that case.
        const keep = c.borderless and b.w == c.box.w and b.h == c.box.h;
        var frame = b;
        if (keep) {
            frame.x -= border;
            frame.y -= border;
        }
        c.fitFrame(h, frame.rect());
        c.borderless = keep;
        c.syncFrame();
    }
    fn attach(c: *Client, m: *Manager, host: HWND, order: usize, launched: bool, custom: bool) bool {
        const h = c.window() orelse return false;
        var r: Rect = undefined;
        if (GetWindowRect(h, &r) == 0) return false;
        c.saved = .{ .style = GetWindowLongW(h, -16), .ex = GetWindowLongW(h, -20), .r = r };
        const shift: i32 = @intCast((order % 7) * 24 + 14);
        const work = workarea();
        var b = Box{ .x = if (launched) work.left + shift else r.left, .y = if (launched) work.top + shift else r.top, .w = r.right - r.left, .h = r.bottom - r.top };
        if (c.requested) |req| b = req;
        for (&c.frames) |*edge| {
            edge.* = CreateWindowExW(0x08000080, frame_class, wide(""), 0x80000000, b.x, b.y, border, border, null, null, m.instance, null) orelse {
                c.destroyFrames();
                return false;
            };
        }
        c.box = .{ .x = 0, .y = 0, .w = 0, .h = 0 };
        // Query the actual restored rectangle in screen coordinates.
        // SetWindowPlacement does not restore another process's normal
        // rectangle reliably under Wine. Save it before changing styles.
        if (IsZoomed(h) != 0) {
            _ = ShowWindow(h, 9);
            if (IsZoomed(h) != 0 or GetWindowRect(h, &c.saved.r) == 0) {
                _ = ShowWindow(h, 3);
                c.destroyFrames();
                return false;
            }
            c.saved.maximized = true;
        }
        // Remove only native nonclient edges. Keep application menus and
        // taskbar membership. Never change the parent or owner.
        // Chromium and other custom frames use these style bits for
        // their own hit testing and layout. Leave their styles intact.
        if (!custom and c.saved.style & caption == caption) {
            const next = (c.saved.style & ~@as(u32, caption | thick_frame)) | 0x80000000;
            if (SetWindowLongW(h, -16, next) == 0) {
                if (c.saved.maximized) _ = ShowWindow(h, 3);
                c.destroyFrames();
                return false;
            }
            c.saved.stripped = true;
            _ = SetWindowLongW(h, -20, c.saved.ex & ~@as(u32, 0x20301));
        }
        if (launched) c.layout(host, b) else if (c.saved.maximized) {
            c.fitMaximized(h, r);
            c.syncFrame();
        } else {
            c.fitFrame(h, b.rect());
            c.syncFrame();
        }
        c.state = if (c.desktop == m.desktop) .mapped else .off_desktop;
        if (c.state == .off_desktop) c.show(false);
        return true;
    }
    fn detach(c: *Client) void {
        if (c.frames[0] == null) return;
        c.destroyFrames();
        if (c.window()) |h| {
            const r = c.saved.r;
            if (c.saved.stripped) {
                const style = GetWindowLongW(h, -16);
                _ = SetWindowLongW(h, -16, (style & ~@as(u32, 0x80c40000)) | (c.saved.style & 0x80c40000));
                _ = SetWindowLongW(h, -20, GetWindowLongW(h, -20) | (c.saved.ex & 0x20301));
            }
            _ = SetWindowPos(h, null, r.left, r.top, r.right - r.left, r.bottom - r.top, 0x34);
            if (c.state == .withdrawn) return;
            if (c.saved.maximized) {
                _ = ShowWindow(h, 3);
            } else if (c.state != .mapped) _ = ShowWindow(h, 4);
        }
    }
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
};
const Manager = struct {
    a: Alloc,
    term: Str,
    sweep_new: bool,
    shell_command: bool,
    env: std.process.Environ.WindowsBlock,
    instance: win.HINSTANCE,
    drag: ?Drag = null,
    live_resize: bool,
    select: ?usize = null,
    picked: ?HWND = null,
    pick_focus: ?HWND = null,
    pick_hook: ?Handle = null,
    pick_buttons: usize = 0,
    // Null for a menu grab. A border grab holds the native button
    // mask until its release, then zero while draining other presses.
    native_button: ?usize = null,
    adopt_pid: ?u32 = null,
    debug: bool = false,
    last_report: ?HWND = null,
    activation: u64 = 0,
    startup_slots: [2]i64 = .{ -1, 0 },
    last_focus: [12]?HWND = @splat(null),
    history: @import("riohidden.zig").History(HWND) = .{},
    hidden: std.ArrayList(HWND) = .empty,
    busy: bool = false,
    host: ?HWND = null,
    dwm: ?DwmGet = null,
    physical: bool = false,
    job: Handle,
    grey: bool,
    count: u8,
    desktop: u8 = 0,
    areas: std.ArrayList(Rect) = .empty,
    clients: std.ArrayList(Client) = .empty,
    current: ?HWND = null,
    exit: bool = false,
    fn launchFailure(stage: anyerror) error{LaunchReported} {
        // Capture the error before deferred handle cleanup overwrites it.
        const code = win.GetLastError();
        std.debug.print("rio: New failed at {s} (Windows error {d})\n", .{ @errorName(stage), @backingInt(code) });
        return error.LaunchReported;
    }

    fn new(m: *Manager, rect: ?Box) !void {
        try m.clients.ensureUnusedCapacity(m.a, 1);
        const cmd = try std.unicode.wtf8ToWtf16LeAllocZ(m.a, m.term);
        defer m.a.free(cmd);
        var startup = std.mem.zeroes(win.STARTUPINFOW);
        startup.cb = @sizeOf(win.STARTUPINFOW);
        startup.dwFlags = win.STARTF_FORCEOFFFEEDBACK;
        if (rect) |requested| {
            if (m.debug) std.debug.print("rio: New {d}x{d} at {d},{d}\n", .{ requested.w, requested.h, requested.x, requested.y });
            // Give the new terminal its final client area before its first paint.
            const b = requested.fit(m.host.?);
            startup.dwFlags |= win.STARTF_USEPOSITION | win.STARTF_USESIZE;
            startup.dwX = @bitCast(b.x + border);
            startup.dwY = @bitCast(b.y + border);
            startup.dwXSize = @intCast(b.w - 2 * border);
            startup.dwYSize = @intCast(b.h - 2 * border);
        }
        var p: win.PROCESS.INFORMATION = undefined;
        if (!win.kernel32.CreateProcessW(null, cmd.ptr, null, null, .FALSE, .{ .create_suspended = true, .create_no_window = true, .create_unicode_environment = true }, m.env.slice.ptr, null, &startup, &p).toBool()) return launchFailure(error.CreateProcess);
        defer _ = CloseHandle(p.hThread);
        errdefer {
            _ = TerminateProcess(p.hProcess, 1);
            _ = CloseHandle(p.hProcess);
        }
        var inside: i32 = 0;
        if (AssignProcessToJobObject(m.job, p.hProcess) == 0) return launchFailure(error.AssignJob);
        if (IsProcessInJob(p.hProcess, m.job, &inside) == 0) return launchFailure(error.IsProcessInJob);
        if (inside == 0) return error.JobMembership;
        if (ResumeThread(p.hThread) == 0xffffffff) return launchFailure(error.ResumeThread);
        if (m.debug) std.debug.print("rio: New started pid {d}\n", .{p.dwProcessId});
        m.clients.appendAssumeCapacity(.{ .process = p.hProcess, .thread = p.dwThreadId, .pid = p.dwProcessId, .desktop = m.desktop, .requested = rect });
    }
    fn update(m: *Manager, h: ?HWND) void {
        if (m.current == h) return;
        const last = m.current;
        m.current = h;
        if (h) |winh| {
            if (m.client(winh)) |c| {
                m.activation += 1;
                c.activation = m.activation;
                c.stack_order = @intCast(m.activation);
            }
        }
        for (m.clients.items) |c| if (c.hwnd == last or c.hwnd == h) {
            c.repaint();
        };
    }
    fn focus(m: *Manager, h: HWND) void {
        m.update(h);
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
        // One application can own multiple top-level windows on one queue.
        if (tid == 0 or current == h) return;
        const attached = other != 0 and other != tid and AttachThreadInput(me, other, 1) != 0;
        defer if (attached) {
            _ = AttachThreadInput(me, other, 0);
        };
        // Request activation while the destination still has its own
        // input queue. Changing the active window of a temporarily joined
        // queue need not leave the destination in front after detaching.
        if (SetForegroundWindow(h) != 0) return;
        const target = AttachThreadInput(me, tid, 1) != 0;
        defer if (target) {
            _ = AttachThreadInput(me, tid, 0);
        };
        if (target) _ = SetActiveWindow(h);
        _ = BringWindowToTop(h);
        _ = SetForegroundWindow(h);
    }
    fn ownsProcess(m: *Manager, pid: u32) bool {
        // Wine requires PROCESS_QUERY_INFORMATION for IsProcessInJob.
        const candidate = OpenProcess(0x400, 0, pid) orelse return false;
        defer _ = CloseHandle(candidate);
        var inside: i32 = 0;
        return IsProcessInJob(candidate, m.job, &inside) != 0 and inside != 0;
    }
    fn discover(h: HWND, _: isize) callconv(.winapi) i32 {
        const m = active orelse return 0;
        const host = m.host orelse return 0;
        if (h == host or h == GetShellWindow() or IsWindowVisible(h) == 0) return 1;
        const style = GetWindowLongW(h, -16);
        const ex = GetWindowLongW(h, -20);
        const owner = GetWindow(h, 4);
        if (IsIconic(h) != 0 or IsHungAppWindow(h) != 0) return 1;
        if (m.dwm) |query| {
            var cloaked: u32 = 0;
            if (query(h, 14, &cloaked, 4) == 0 and cloaked != 0) return 1;
        }
        var name: [128]u16 = undefined;
        const len = GetClassNameW(h, &name, name.len);
        if (len <= 0) return 1;
        inline for (.{ "Progman", "WorkerW", "Shell_TrayWnd", "Shell_SecondaryTrayWnd", "ConsoleWindowClass", "Windows.UI.Core.CoreWindow", "#32768", "#32770", "tooltips_class32", "Plan9Rio", "Plan9RioFrame" }) |cls| if (std.mem.eql(u16, name[0..@intCast(len)], wide(cls))) return 1;
        const class = name[0..@intCast(len)];
        // Rio-launched 9term asks for a bare popup with no system styles.
        const framebuffer = std.mem.eql(u16, class, wide("Plan9ZigFramebuffer"));
        if (!applicationWindow(style, ex, owner != null, if (owner) |o| IsWindowVisible(o) != 0 else false)) {
            if (!framebuffer or owner != null or style & 0x48000000 != 0 or ex & (no_activate | tool_window | topmost) != 0) return 1;
        }
        const custom = std.mem.startsWith(u16, class, wide("Chrome_WidgetWin_")) or std.mem.eql(u16, class, wide("WinUIDesktopWin32WindowClass"));
        var pid: u32 = 0;
        const thread = GetWindowThreadProcessId(h, &pid);
        if (pid == 0 or thread == 0 or pid == GetCurrentProcessId()) return 1;
        for (m.clients.items, 0..) |*c, i| {
            if (c.hwnd == h) return 1;
            if (c.pid == pid and c.hwnd == null and c.live()) {
                c.hwnd = h;
                c.thread = thread;
                if (!c.attach(m, host, i, true, custom)) {
                    c.hwnd = null;
                } else if (c.state == .mapped) m.focus(h);
                return 1;
            }
        }
        // A custom shell command can create a child with a different PID.
        // Only accept that exception after checking the manager's job.
        const launched = m.shell_command and m.ownsProcess(pid);
        if (!launched) {
            // Test controllers may only adopt their independent fixture.
            if (m.adopt_pid) |allowed| if (allowed != pid) return 1;
        }
        const process = OpenProcess(if (launched) 0x100401 else 0x100000, 0, pid) orelse return 1;
        var c = Client{ .process = process, .pid = pid, .thread = thread, .hwnd = h, .desktop = m.desktop };
        m.clients.ensureUnusedCapacity(m.a, 1) catch {
            _ = CloseHandle(process);
            return 1;
        };
        if (!c.attach(m, host, m.clients.items.len, launched, custom)) {
            _ = CloseHandle(process);
            return 1;
        }
        m.clients.appendAssumeCapacity(c);
        c.repaint();
        if (launched) m.focus(h) else if (GetForegroundWindow() == h) m.update(h);
        return 1;
    }
    fn refresh(m: *Manager) void {
        if (m.busy) return;
        m.busy = true;
        defer m.busy = false;
        var i: usize = 0;
        const foreground = GetForegroundWindow();
        // Windows can activate another window while we are still checking
        // clients. Defer recording it until we know whether the previous
        // client disappeared or withdrew during this pass.
        const had_focus = m.current != null;
        var activated: ?HWND = null;
        var restored: ?HWND = null;
        while (i < m.clients.items.len) {
            const c = &m.clients.items[i];
            if (!c.live() or (c.hwnd != null and c.window() == null)) {
                if (c.hwnd == null and c.requested != null) {
                    var code: u32 = 0;
                    if (GetExitCodeProcess(c.process, &code) != 0 and (m.debug or code != 0))
                        std.debug.print("rio: New pid {d} exited before rio found its window (status 0x{x})\n", .{ c.pid, code });
                }
                if (c.hwnd == m.current) m.update(null);
                if (c.hwnd) |h| {
                    m.history.remove(h);
                    for (&m.last_focus) |*saved| if (saved.* == h) {
                        saved.* = null;
                    };
                }
                c.detach();
                _ = CloseHandle(c.process);
                _ = m.clients.orderedRemove(i);
                continue;
            }
            if (c.frames[0] != null) {
                const h = c.hwnd.?;
                const shown = IsWindowVisible(h) != 0;
                switch (c.state) {
                    .mapped => if (!shown) {
                        c.state = .withdrawn;
                        c.activation = 0;
                        c.hideFrames();
                        if (m.current == h) m.update(null);
                    },
                    .withdrawn => if (shown) {
                        // mapreq maps immediately but retains c->virt.
                        c.state = .mapped;
                    },
                    .off_desktop => if (shown) c.show(false),
                    .hidden => if (shown) {
                        m.unhide(c, h);
                        restored = h;
                    },
                }
            }
            if (c.state == .mapped and c.frames[0] != null) {
                const hold = GetPropW(c.hwnd.?, wide("_9WM_HOLD_MODE")) != null;
                if (c.hold != hold) {
                    c.hold = hold;
                    c.repaint();
                }
                c.syncFrame();
                // The original keeps the old frame active while selecting
                // and dragging. Commit the focus change on release.
                if (c.hwnd == foreground and m.drag == null and m.select == null and !ui.sweeping()) activated = c.hwnd;
            }
            i += 1;
        }
        if (restored) |h| {
            m.focus(h);
        } else if (had_focus and m.current == null) {
            // A grab in the C manager consumes only button events. Retire
            // stale handles now but defer fallback until the last release.
            if (m.pick_focus == null or (!m.picking() and !ui.draining())) m.fallback();
        } else if (activated) |h| {
            m.update(h);
        } else if (m.current == null) {
            // DestroyWindow can activate a surviving strip *after* the
            // nofocus sink was selected. A frame is never a key target.
            if (foreground) |h| if (m.ownsFrame(h)) m.noFocus();
        }
        _ = EnumWindows(discover, 0);
        if (m.debug and m.last_report != foreground) {
            m.last_report = foreground;
            if (foreground) |h| {
                // Class and style bits identify unusual frames without
                // recording browser tab titles or document names.
                var name: [256]u16 = undefined;
                const len = GetClassNameW(h, &name, name.len);
                if (len <= 0) return;
                const client_window = m.client(h);
                const managed = if (client_window) |c| c.frames[0] != null else false;
                std.debug.print("rio: foreground class={f} style=0x{x} ex=0x{x} owned={} managed={}\n", .{
                    std.unicode.fmtUtf16Le(name[0..@intCast(len)]), GetWindowLongW(h, -16), GetWindowLongW(h, -20), GetWindow(h, 4) != null, managed,
                });
            }
        }
    }
    fn deinit(m: *Manager) void {
        for (m.clients.items) |*c| {
            c.detach();
            _ = CloseHandle(c.process);
        }
        m.areas.deinit(m.a);
        m.clients.deinit(m.a);
        m.hidden.deinit(m.a);
        _ = CloseHandle(m.job);
    }
    fn ownsFrame(m: *Manager, h: HWND) bool {
        const c = m.client(h) orelse return false;
        var pid: u32 = 0;
        return c.hwnd != h and GetWindowThreadProcessId(h, &pid) == GetCurrentThreadId();
    }
    fn noFocus(m: *Manager) void {
        m.update(null);
        m.focusSink();
    }
    fn focusSink(m: *Manager) void {
        // Windows may have activated another client automatically.
        // Use rio's input window like client.c's nofocus sink, leaving
        // an unrelated foreground application alone.
        const sink = input_window orelse return;
        if (GetForegroundWindow()) |h| {
            if (h == sink) return;
            if (h != m.host and !m.ownsFrame(h)) {
                const c = m.client(h) orelse return;
                if (c.window() != h) return;
                // Like focus(), transfer activation from the verified
                // client while its input queue still owns the foreground.
                const me = GetCurrentThreadId();
                const thread = c.thread;
                const attached = thread != me and AttachThreadInput(me, thread, 1) != 0;
                defer if (attached) {
                    _ = AttachThreadInput(me, thread, 0);
                };
                if (GetForegroundWindow() == h) _ = SetForegroundWindow(sink);
                return;
            }
        }
        _ = SetForegroundWindow(sink);
    }
    fn fallback(m: *Manager) void {
        var latest: u64 = 0;
        var previous: ?HWND = null;
        for (m.clients.items) |c| {
            if (c.activation <= latest or c.state != .mapped or c.frames[0] == null) continue;
            previous = c.window() orelse continue;
            latest = c.activation;
        }
        if (previous) |h| m.focus(h) else m.noFocus();
    }
    fn shuffle(m: *Manager, lower: bool) void {
        // Win32 can activate a window without raising it. Keep rio's
        // logical stack separate from the focus history used by Hide.
        // scanwins includes the menu and sweep windows above the
        // initial clients. Forward shuffle skips the tail link even
        // when it belongs to a mapped window. A reverse rotation can
        // move either of those unmapped entries into that position.
        var floor = @min(m.startup_slots[0], m.startup_slots[1]);
        for (m.clients.items) |c| floor = @min(floor, c.stack_order);
        var top: ?*Client = null;
        var last: ?*Client = null;
        for (m.clients.items) |*c| {
            if (c.state != .mapped or c.frames[0] == null) continue;
            const handle = c.window() orelse continue;
            if (IsWindowVisible(handle) == 0 or IsIconic(handle) != 0) continue;
            if (top == null or c.stack_order >= top.?.stack_order) top = c;
            if (!lower and c.stack_order == floor) continue;
            if (last == null or c.stack_order < last.?.stack_order) last = c;
        }
        const first = top orelse return;
        const target = last orelse return;
        const h = target.hwnd.?;
        if (lower) {
            const slot = if (m.startup_slots[0] > m.startup_slots[1]) &m.startup_slots[0] else &m.startup_slots[1];
            if (slot.* > first.stack_order) {
                slot.* = floor - 1;
                return;
            }
            if (first == target) return;
            // Startup entries rotate past the unmapped slots. Retain
            // the Windows lower-and-raise gesture for raised clients.
            first.stack_order = if (first.stack_order < 0) floor - 1 else target.stack_order - 1;
            _ = SetWindowPos(first.hwnd.?, h, 0, 0, 0, 0, 0x13);
        } else {
            if (m.current == h) {
                m.activation += 1;
                target.stack_order = @intCast(m.activation);
            }
            m.focus(h);
            _ = SetWindowPos(h, null, 0, 0, 0, 0, 0x13);
        }
        first.syncFrame();
        target.syncFrame();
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
            if (c.frames[0] != null and c.state == .mapped) if (c.window()) |h| return m.focus(h);
        }
        m.update(null);
    }
    fn switchTo(m: *Manager, desktop: u8) void {
        if (desktop >= m.count or desktop == m.desktop) return;
        m.last_focus[m.desktop] = m.current;
        // On Windows SW_HIDE can give the shell the foreground. Park
        // input first, preserving current for the revert chain below.
        // Wine loses activation on Restore if the sink was activated
        // before hiding, so use the original unmap-then-nofocus order.
        const ntdll = GetModuleHandleW(wide("ntdll.dll"));
        const wine = if (ntdll) |dll| GetProcAddress(@ptrCast(dll), "wine_get_version") != null else false;
        if (!wine) m.focusSink();
        for (m.clients.items) |*c| {
            if (c.frames[0] == null) continue;
            switch (c.state) {
                .hidden, .withdrawn => continue,
                .mapped => if (c.desktop == desktop) continue,
                .off_desktop => if (c.desktop != desktop) continue,
            }
            // switch_to saves only the current client. Once unmapped,
            // older clients leave the revert chain but keep their stack order.
            if (c.state == .mapped and c.hwnd != m.current) c.activation = 0;
            c.state = if (c.desktop == desktop) .mapped else .off_desktop;
            c.show(c.state == .mapped);
        }
        m.desktop = desktop;
        ui.desktopChanged();
        m.update(null);
        if (m.last_focus[desktop]) |h| {
            if (m.client(h)) |c| {
                if (c.state == .mapped and c.window() == h) return m.focus(h);
            }
        }
        m.noFocus();
    }
    fn tile(m: *Manager, host: HWND) void {
        tileClients(host, m.clients.items, m.areas.items);
    }
    fn tileClients(host: HWND, clients: []Client, areas: []const Rect) void {
        for (areas, 0..) |area, index| {
            var n: i32 = 0;
            for (clients) |c| {
                if (c.state == .mapped and c.frames[0] != null and monitors.nearest(areas, c.box.rect()) == index) n += 1;
            }
            var i: i32 = 0;
            for (clients) |*c| {
                if (c.state != .mapped or c.frames[0] == null or monitors.nearest(areas, c.box.rect()) != index) continue;
                const r = area.tile(n, i) orelse break;
                c.layout(host, .{ .x = r.left, .y = r.top, .w = r.right - r.left, .h = r.bottom - r.top });
                i += 1;
            }
        }
    }
    fn sweepBox(host: HWND, l: isize) ?Box {
        var box = Box.unpack(l) orelse return null;
        var origin: Point = .{};
        _ = MapWindowPoints(host, null, &origin, 1);
        box.x += origin.x;
        box.y += origin.y;
        return box;
    }
    fn restore(m: *Manager, wanted: ?HWND) void {
        const h = wanted orelse if (m.history.len > 0) m.history.ids[0] else return;
        const c = m.client(h) orelse return;
        if (c.state != .hidden or c.window() != h) return;
        m.unhide(c, h);
        c.show(true);
        m.focus(h);
    }
    fn unhide(m: *Manager, c: *Client, h: HWND) void {
        // After a borderless Move, the visible origin and rio's logical
        // origin differ by one border. configurereq uses the latter when
        // the hidden client requests a resize without moving.
        if (c.borderless) if (c.placement) |last| {
            var r: Rect = undefined;
            if (GetWindowRect(h, &r) != 0 and !std.meta.eql(last.native, r) and
                r.left == last.native.left and r.top == last.native.top)
            {
                _ = SetWindowPos(h, null, r.left + border, r.top + border, 0, 0, 0x15);
            }
        };
        m.history.remove(h);
        c.desktop = m.desktop;
        c.state = .mapped;
    }
    fn picking(m: *Manager) bool {
        return m.select != null or ui.sweeping() or m.drag != null;
    }
    fn grabbingPick(m: *Manager) bool {
        return m.pick_hook != null and (m.picking() or ui.draining());
    }
    fn grabPick(m: *Manager, host: HWND) void {
        if (m.pick_hook == null) m.pick_hook = SetWindowsHookExW(14, pickButton, m.instance, 0);
        _ = SetTimer(host, 2, 16, null);
    }
    fn releasePick(m: *Manager) void {
        const hook = m.pick_hook orelse return;
        m.pick_hook = null;
        m.pick_buttons = 0;
        m.native_button = null;
        _ = UnhookWindowsHookEx(hook);
    }
    fn selectTarget(m: *Manager, host: HWND, id: usize) void {
        m.releasePick();
        m.select = id;
        m.pick_focus = m.current;
        m.picked = null;
        captureForeground(host);
        _ = SetCapture(host);
        m.grabPick(host);
        ui.grabPointer(host, .target);
    }
    fn finishPick(m: *Manager) void {
        const h = m.pick_focus orelse return;
        if (m.picking() or ui.menuOpen()) return;
        m.pick_focus = null;
        // C's pointer grab never changes keyboard focus on cancellation.
        // Give it back only if our capture window still has it. A successful
        // Move or Reshape focuses its target, and Hide may change focus.
        if (GetForegroundWindow() != input_window) return;
        if (m.current == null) return m.fallback();
        if (m.current != h) return;
        const c = m.client(h) orelse return;
        if (c.state == .mapped and c.window() == h and IsWindowVisible(h) != 0) m.focus(h);
    }
    fn command(m: *Manager, host: HWND, id: usize, l: isize) void {
        std.debug.assert(!m.busy);
        m.refresh();
        if (id == 11 and l != -1) {
            const f = m.picked orelse return;
            m.picked = null;
            const c = m.client(f) orelse return;
            if (c.frames[0] != f or c.state != .mapped) return;
            const box = sweepBox(host, l) orelse return;
            if (!ui.acceptsSweep(box.w, box.h, c.requested != null)) return;
            c.place(box);
            m.focus(c.window() orelse return);
            return;
        }
        if (l == -1 and (id == 4 or id == 5 or id == 10 or id == 11)) {
            m.selectTarget(host, id);
            return;
        }
        switch (id) {
            1 => m.new(sweepBox(host, l)) catch |err| {
                if (err != error.LaunchReported) std.debug.print("rio: New failed at {s}\n", .{@errorName(err)});
            },
            2 => m.tile(host),
            3 => m.next(),
            4, 5, 10, 11 => {
                if (m.current == null) m.next();
                const c = m.client(m.current orelse return) orelse return;
                if (c.state != .mapped) return;
                const h = c.window() orelse return;
                if ((id == 4 or id == 5) and l != 0 and @as(usize, @bitCast(l)) != @intFromPtr(h)) return;
                if (id == 4) _ = PostMessageW(h, 0x10, 0, 0) else if (id == 5) {
                    if (!m.history.push(h)) return;
                    c.state = .hidden;
                    c.show(false);
                    m.fallback();
                } else {
                    m.selectTarget(host, id);
                }
            },
            6 => m.restore(null),
            7 => m.exit = true,
            8 => {
                // Keep this process and its job object alive across restart.
                // Rebuild monitor geometry and frames without moving clients.
                m.cancel();
                ui.cancel(host);
                placeDesktop(host);
                m.refresh();
                for (m.clients.items) |*c| {
                    // scanwins after exec sees existing clients with isNew
                    // clear. Retain the startup frame for pending launches.
                    if (c.hwnd != null) c.requested = null;
                    c.repaint();
                }
            },
            101...112 => m.switchTo(@intCast(id - 101)),
            201...65535 => if (id - 201 < m.hidden.items.len) m.restore(m.hidden.items[id - 201]),
            else => {},
        }
    }
    fn client(m: *Manager, h: HWND) ?*Client {
        for (m.clients.items) |*c| if (c.hwnd == h or std.mem.indexOfScalar(?HWND, &c.frames, h) != null) return c;
        return null;
    }
    fn begin(m: *Manager, c: *Client, p: Point, down: u32) void {
        const resize = down != 0x204;
        _ = c.window() orelse return;
        const b = c.box;
        const near_x = resize and (p.x <= b.x + corner or p.x >= b.x + b.w - corner);
        const near_y = resize and (p.y <= b.y + corner or p.y >= b.y + b.h - corner);
        const horiz = resize and (near_x or !near_y);
        const vert = resize and (near_y or !near_x);
        const left = p.x < b.x + @divTrunc(b.w, 2);
        const top = p.y < b.y + @divTrunc(b.h, 2);
        m.drag = .{ .frame = c.frames[0] orelse return, .base = b, .anchor = p, .down = down, .last = p, .left = horiz and left, .top = vert and top, .right = horiz and !left, .bottom = vert and !top };
        // Move inherits the target selection's capture. Reacquiring it
        // can synchronously send WM_CAPTURECHANGED and cancel this drag.
        const host = m.host orelse return;
        if (GetCapture() != host) {
            captureForeground(host);
            _ = SetCapture(host);
        }
        // A native border press predates the hook. Include that button
        // in the chord until its matching release.
        if (m.pick_hook == null) {
            // A rejected border pull leaves the original client focused,
            // just like a cancelled menu Reshape.
            m.pick_focus = m.current;
            m.grabPick(host);
            if (m.pick_hook != null) {
                m.native_button = switch (down) {
                    0x201 => 1,
                    0x204 => 2,
                    0x207 => 16,
                    else => unreachable,
                };
                m.pick_buttons = m.native_button.?;
            }
        } else _ = SetTimer(host, 2, 16, null);
        if (!resize) ui.grabPointer(host, .box) else m.drag.?.pointer();
        ui.preview(m.host.?, b.x, b.y, b.w, b.h);
    }
    // A background thread with capture may only receive mouse messages
    // over its own windows. Follow the gesture across client windows until
    // its button comes up, including after Move changes selection to drag.
    fn checkSelection(m: *Manager, host: HWND) void {
        // Background capture can miss the final native release too.
        if (m.native_button != null and ui.draining()) {
            if (m.pick_buttons & ~m.native_button.? != 0) return;
            for ([_]i32{ 1, 2, 4, 5, 6 }) |key| if (GetAsyncKeyState(key) < 0) return;
            ui.cancel(host);
            _ = KillTimer(host, 2);
            return;
        }
        // During a menu pick, keep the outline tracking the desktop cursor
        // even if Windows granted only a background grab.
        if ((m.pick_hook == null and GetCapture() != host) or
            (m.select == null and m.drag == null and !ui.sweeping()))
        {
            _ = KillTimer(host, 2);
            return;
        }
        var p: Point = .{};
        if (GetCursorPos(&p) == 0) return;
        if (m.drag) |d| {
            // Crossing a foreign client can restore its class cursor.
            // Keep rio's original grab cursor until the button comes up.
            d.pointer();
            const pressed = (m.pick_hook != null and m.native_button == null) or GetAsyncKeyState(d.key()) < 0;
            _ = m.motion(host, if (pressed) 0x200 else d.down + 1, p, false);
            return;
        }
        // Consumed button messages need not update GetAsyncKeyState.
        // Use the timer only for motion when the grab supplies both edges.
        if (m.pick_hook != null) {
            if (m.select != null) {
                ui.pointer(.target);
            } else {
                _ = MapWindowPoints(null, host, &p, 1);
                ui.updateSweepMotion(host, p.x, p.y);
            }
            return;
        }
        const pressed = GetAsyncKeyState(2) < 0;
        if (m.select != null) {
            ui.pointer(.target);
            if (pressed == (m.picked != null)) return;
            _ = m.motion(host, if (pressed) 0x204 else 0x205, p, GetAsyncKeyState(0x10) < 0);
        } else {
            _ = MapWindowPoints(null, host, &p, 1);
            ui.updateSweep(host, pressed, p.x, p.y);
        }
    }
    fn hoverFrame(m: *Manager) void {
        var pt: Point = undefined;
        if (GetCursorPos(&pt) == 0) return;
        const under = WindowFromPoint(pt) orelse return;
        const c = m.client(under) orelse return;
        if (under == c.hwnd) return;
        const b = c.box;
        border_cursors.hover(pt.x - b.x, pt.y - b.y, b.w, b.h, corner);
    }
    fn atPoint(m: *Manager, p: Point) ?*Client {
        // A window activation can restack the background before our
        // periodic refresh. Always pick against the current client stack.
        if (m.host) |host| lowerDesktop(host);
        const at = WindowFromPoint(p) orelse return null;
        const c = m.client(GetAncestor(at, 2) orelse at) orelse return null;
        return if (c.state == .mapped and c.frames[0] != null) c else null;
    }
    fn track(m: *Manager, host: HWND, msg: u32, w: usize, l: isize) bool {
        if (m.select == null and m.drag == null) return false;
        if (msg == 0x215 or msg == 0x1f) {
            m.cancel();
            return true;
        }
        if (msg < 0x200 or msg > 0x209) return false;
        var p = point(l);
        _ = MapWindowPoints(host, null, &p, 1);
        return m.motion(host, msg, p, w & 4 != 0);
    }
    fn motion(m: *Manager, host: HWND, msg: u32, p: Point, shift: bool) bool {
        if (m.select) |id| {
            if (msg == 0x200) {
                ui.pointer(.target);
                return true;
            }
            if (m.picked) |f| {
                if (msg == 0x204) return true; // already observed by the timer
                // selectwin(release=1) requires the same client under both
                // endpoints. Keep capture continuously from pick to sweep.
                const picked = if (msg == 0x205) m.atPoint(p) else null;
                if (picked == null or picked.?.frames[0] != f) {
                    m.cancel();
                    return true;
                }
                if (id == 11) {
                    m.select = null;
                    ui.sweep(host, 11, picked.?.requested != null);
                    return true;
                }
                m.cancel();
                const c = m.client(f) orelse return true;
                if (c.window()) |h| {
                    if (id == 4) {
                        // Only a process in this manager's job can be forced
                        // to exit. An adopted application may own other
                        // unrelated windows on the Windows desktop.
                        var inside: i32 = 0;
                        if (shift and IsProcessInJob(c.process, m.job, &inside) != 0 and inside != 0 and
                            c.window() == h and TerminateProcess(c.process, 1) != 0) return true;
                        _ = PostMessageW(h, 0x10, 0, 0);
                    } else {
                        if (!m.history.push(h)) return true;
                        c.state = .hidden;
                        c.show(false);
                        if (m.current == h) m.fallback();
                    }
                }
                return true;
            }
            if (msg != 0x204) {
                m.cancel();
                return true;
            }
            const c = m.atPoint(p) orelse {
                // selectwin calls ungrab on a missed press. The button
                // is still down, so consume the release and any chord.
                m.select = null;
                ui.cancelButtons(host, 2);
                return true;
            };
            if (id == 10) {
                m.select = null;
                m.begin(c, p, msg);
            } else m.picked = c.frames[0];
            return true;
        }
        const drag = &m.drag.?;
        if (msg == drag.down) return true; // already observed by the timer
        if (msg != 0x200 and msg != drag.down + 1) {
            m.cancel();
            return true;
        }
        if (msg == 0x200 and drag.last != null and std.meta.eql(drag.last.?, p)) return true;
        drag.last = p;
        const c = m.client(drag.frame) orelse {
            m.cancel();
            return true;
        };
        const b = drag.rect(p);
        // Keep tracking through zero so the pointer can cross the edge.
        if (drag.down != 0x204 and !ui.acceptsSweep(b.w, b.h, c.requested != null)) {
            if (msg == 0x200) ui.preview(host, b.x, b.y, b.w, b.h) else m.cancel();
            return true;
        }
        if (msg == 0x200) {
            const box = b.interactive(host);
            if (m.live_resize and drag.down != 0x204 and !std.meta.eql(c.box, box)) {
                c.place(box);
                if (m.drag == null) return true; // lost capture during layout
            }
            ui.preview(host, box.x, box.y, box.w, box.h);
        } else {
            m.endGesture();
            c.place(b.interactive(host));
            if (c.window()) |h| m.focus(h);
        }
        return true;
    }
    fn cancel(m: *Manager) void {
        const drag = m.drag;
        m.endGesture();
        m.restoreDrag(drag);
    }
    fn restoreDrag(m: *Manager, drag: ?Drag) void {
        if (!m.live_resize) return;
        const d = drag orelse return;
        if (d.down == 0x204) return;
        const c = m.client(d.frame) orelse return;
        if (!std.meta.eql(c.box, d.base)) c.place(d.base);
    }
    fn endGesture(m: *Manager) void {
        m.releasePick();
        m.select = null;
        m.picked = null;
        if (m.host) |host| _ = KillTimer(host, 2);
        if (m.host) |host| ui.grabPointer(host, null);
        m.drag = null;
        ui.clearOutline();
        if (GetCapture() == m.host) _ = ReleaseCapture();
        ui.pointer(.arrow);
    }
};
// Capture across process boundaries requires a foreground input queue.
// Activating the desktop itself would briefly cover every client.
threadlocal var input_window: ?HWND = null;
fn lowerDesktop(host: HWND) void {
    if (GetWindow(host, 2) != null) _ = SetWindowPos(host, bottom, 0, 0, 0, 0, 0x13);
}
fn captureForeground(host: HWND) void {
    if (input_window) |h| _ = SetForegroundWindow(h);
    lowerDesktop(host);
}
threadlocal var active: ?*Manager = null;
fn frameProc(hwnd: HWND, msg: u32, w: usize, l: isize) callconv(.winapi) isize {
    const m = active orelse return DefWindowProcW(hwnd, msg, w, l);
    const c = m.client(hwnd) orelse return DefWindowProcW(hwnd, msg, w, l);
    if (m.host) |host| {
        if (msg == 0x20 and ui.clientPointer(host)) return 1;
        if (msg >= 0x200 and msg <= 0x209 and (m.select != null or m.drag != null or ui.sweeping())) {
            var p = point(l);
            _ = MapWindowPoints(hwnd, host, &p, 1);
            return procedure(host, msg, w, ui.mousePoint(p.x, p.y));
        }
    }
    switch (msg) {
        0x20, 0x200 => {
            // Track the pointer across each strip, including transitions
            // from a straight edge to a corner without leaving its HWND.
            var p: Point = undefined;
            if (GetCapture() == null and GetCursorPos(&p) != 0) {
                const b = c.box;
                border_cursors.hover(p.x - b.x, p.y - b.y, b.w, b.h, corner);
                return if (msg == 0x20) 1 else 0;
            }
            return DefWindowProcW(hwnd, msg, w, l);
        },
        0x14 => return 1,
        0xf => {
            var paint: Paint = undefined;
            const dc = BeginPaint(hwnd, &paint) orelse return 0;
            defer _ = EndPaint(hwnd, &paint);
            const focused = c.hwnd == m.current;
            const color: u32 = if (c.hold) (if (focused) @as(u32, 0x990000) else 0xbb5d00) else (if (focused) @as(u32, 0xaaaa55) else 0xeeee9e);
            const brush = CreateSolidBrush(color) orelse return 0;
            defer _ = DeleteObject(brush);
            _ = FillRect(dc, &paint.rect, brush);
            return 0;
        },
        0x201, 0x204, 0x207 => {
            var p = point(l);
            _ = MapWindowPoints(hwnd, null, &p, 1);
            m.begin(c, p, msg);
            return 0;
        },
        0x21 => return 3,
        0x10 => return 0,
        else => return DefWindowProcW(hwnd, msg, w, l),
    }
}
fn procedure(hwnd: HWND, msg: u32, w: usize, l: isize) callconv(.winapi) isize {
    const m = active orelse return DefWindowProcW(hwnd, msg, w, l);
    // ShowWindow and SetWindowPos can dispatch a synchronous WM_COMMAND
    // while refresh is iterating the client list. Queue it for the outer
    // message loop before touching focus, capture or the list itself.
    if (m.busy and msg == 0x111)
        return if (PostMessageW(hwnd, msg, w, l) != 0) 1 else -1;
    defer if (!m.grabbingPick()) m.releasePick();
    if (msg == 0x21) return 3; // MA_NOACTIVATE
    if (msg == 0x20) {
        if (m.drag) |drag| {
            drag.pointer();
            return 1;
        }
        if (m.select != null) {
            ui.pointer(.target);
            return 1;
        }
    }
    if (msg == ui.grab_message) {
        // A delayed client event must never open a new menu.
        const button: u32 = @intCast(w & 0xffff);
        const tracking = button <= 0x209 and (m.select != null or m.drag != null or ui.sweeping());
        if (button >= 0x201 and button <= 0x20e and (tracking or m.grabbingPick()))
            return procedure(hwnd, button, w >> 16, l);
        return 0;
    }
    // A native release does not report buttons swallowed by the hook.
    if (ui.draining() and m.native_button != null and m.pick_buttons != 0 and msg >= 0x201 and msg <= 0x20e) return 0;
    // selectwin, sweep and sweepdrag cancel on any other button.
    // Like ungrab, swallow the rest of a chord until all buttons are up.
    const down = if (m.drag) |d| d.down else 0x204;
    if (m.picking() and msg >= 0x201 and msg <= 0x20e and msg != down and msg != down + 1) {
        const drag = m.drag;
        m.select = null;
        m.picked = null;
        m.drag = null;
        ui.cancelButtons(hwnd, w);
        m.restoreDrag(drag);
        return 0;
    }
    if (m.track(hwnd, msg, w, l)) return 0;
    if ((msg == 0x204 or msg == 0x207) and !ui.sweeping() and !ui.menuOpen()) captureForeground(hwnd);
    if (msg == 0x204 and !ui.menuOpen()) {
        m.hidden.clearRetainingCapacity();
        // A client may exit while the button is held. Freeze the menu IDs.
        m.hidden.appendSlice(m.a, m.history.items()) catch {};
    }
    if (ui.message(hwnd, msg, w, l, .{ .desktop = m.desktop, .areas = m.areas.items, .grey = m.grey, .count = m.count, .active = m.current, .hidden = m.hidden.items, .sweep_new = m.sweep_new })) |rc| {
        // New starts a sweep directly, without selectTarget's grab.
        if (msg == 0x205 and ui.sweeping()) m.grabPick(hwnd);
        return rc;
    }
    switch (msg) {
        0x10 => m.exit = true,
        0x113 => {
            if (w == 2) {
                m.checkSelection(hwnd);
                return 0;
            }
            m.refresh();
            // Restacking can put a strip under a stationary pointer without
            // delivering another mouse movement to it.
            if (GetCapture() == null) m.hoverFrame();
            lowerDesktop(hwnd);
        },
        0x1a, 0x7e => placeDesktop(hwnd),
        0x111 => m.command(hwnd, w & 0xffff, l),
        0x20a => {
            // Observe any client withdrawal before hiding the desktop,
            // just as a switch via the desktop menu does.
            m.refresh();
            const delta: i16 = @bitCast(@as(u16, @truncate(w >> 16)));
            if (delta > 0 and m.desktop > 0) m.switchTo(m.desktop - 1);
            if (delta < 0 and m.desktop + 1 < m.count) m.switchTo(m.desktop + 1);
        },
        else => return DefWindowProcW(hwnd, msg, w, l),
    }
    return 0;
}
// Clip out gaps between monitors and leave each taskbar accessible. The
// system owns a region after a successful SetWindowRgn.
pub fn shapeDesktop(hwnd: HWND, areas: []const Rect, origin: Rect) bool {
    if (areas.len == 1) return SetWindowRgn(hwnd, null, 1) != 0;
    const region = CreateRectRgn(0, 0, 0, 0) orelse return false;
    var owned = true;
    defer if (owned) {
        _ = DeleteObject(region);
    };
    for (areas) |screen| {
        const r = screen.relative(origin);
        const piece = CreateRectRgn(r.left, r.top, r.right, r.bottom) orelse return false;
        defer _ = DeleteObject(piece);
        if (CombineRgn(region, region, piece, 2) == 0) return false;
    }
    if (SetWindowRgn(hwnd, region, 1) == 0) return false;
    owned = false;
    return true;
}

fn placeDesktop(hwnd: HWND) void {
    const m = active orelse return;
    const Survey = @import("winmonitors.zig").Survey;
    var survey = Survey.read(m.a, true) catch blk: {
        var fallback = Survey{ .a = m.a, .work = true };
        fallback.areas.append(m.a, workarea()) catch return;
        break :blk fallback;
    };
    defer survey.areas.deinit(m.a);
    var r = monitors.bounds(survey.areas.items);
    if (!shapeDesktop(hwnd, survey.areas.items, r)) {
        r = workarea();
        survey.areas.clearRetainingCapacity();
        survey.areas.appendAssumeCapacity(r);
        _ = SetWindowRgn(hwnd, null, 1);
    }
    std.mem.swap(std.ArrayList(Rect), &m.areas, &survey.areas);
    _ = SetWindowPos(hwnd, bottom, r.left, r.top, r.right - r.left, r.bottom - r.top, 0x50);
}
// X11 uses WM_CLASS to decide which New clients need a rectangle.
// Windows terminals and editors share the framebuffer window class.
fn terminalCommand(command: Str) bool {
    var words = std.mem.tokenizeAny(u8, command, " \t\"");
    while (words.next()) |word| {
        const name = std.fs.path.stem(std.fs.path.basenameWindows(word));
        if (std.ascii.endsWithIgnoreCase(name, "term")) return true;
    }
    return false;
}
pub fn run(io: std.Io, a: Alloc, env: *const std.process.Environ.Map, term: ?Str, font: ?Str, grey: bool, scrolling: bool, live_resize: bool, nostalgia: bool, debug: bool, count: u8, action: ?usize) !u8 {
    if (action) |id| {
        const hwnd = FindWindowW(class_name, title) orelse return error.NoRio;
        if (PostMessageW(hwnd, 0x111, id, 0) == 0) return error.SendCommand;
        return 0;
    }
    if (FindWindowW(class_name, title) != null) return error.ManagerAlreadyRunning;
    const set_dpi = threadDpi();
    const old_dpi = if (set_dpi) |set| blk: {
        const previous = set(-4); // PER_MONITOR_AWARE_V2
        break :blk if (previous != 0) previous else set(-3);
    } else 0;
    defer if (old_dpi != 0) {
        _ = set_dpi.?(old_dpi);
    };
    const instance = GetModuleHandleW(null) orelse return error.NoModule;
    ui.loadMenuFont(io, a, font) catch |err| {
        if (font == null or err == error.OutOfMemory) return err;
        std.debug.print("rio: warning: can't load font {s}\n", .{font.?});
        try ui.loadMenuFont(io, a, null);
    };
    defer ui.releaseMenuFont();
    defer border_cursors.releaseBorders();
    defer ui.releasePointers();
    border = if (nostalgia) 3 else 4;
    var cls = Class{ .instance = instance, .cursor = ui.desktopPointer(nostalgia) };
    if (RegisterClassW(&cls) == 0) return error.RegisterClass;
    cls.name = frame_class;
    cls.proc = frameProc;
    if (RegisterClassW(&cls) == 0) return error.RegisterFrame;
    const bin = try std.process.executableDirPathAlloc(io, a);
    defer a.free(bin);
    const default = try std.fmt.allocPrint(a, "\"{s}\\9.exe\" 9term {s} \"{s}\\9.exe\" rc -i", .{ bin, if (scrolling) "-ws" else "-w", bin });
    defer a.free(default);
    const shell = if (term) |arg| std.mem.findAny(u8, arg, "&|<>^%") != null else false;
    const command = if (shell) try std.fmt.allocPrint(a, "\"{s}\" /d /s /c \"{s}\"", .{ env.get("COMSPEC") orelse "cmd.exe", term.? }) else term orelse default;
    defer if (shell) a.free(command);
    var vars = try env.clone(a);
    defer vars.deinit();
    const adopt_pid = if (vars.get("PLAN9_RIO_TEST_CLIENT_PID")) |pid| try std.fmt.parseInt(u32, pid, 10) else null;
    _ = vars.swapRemove("PLAN9_RIO_TEST_CLIENT_PID");
    try vars.put("PLAN9_RIO", "1");
    // Windows PROMPT contains cmd.exe escapes such as $P$G.
    if (term == null) try vars.put("prompt", "% ");
    const block = try vars.createWindowsBlock(a, .{});
    defer block.deinit(a);
    const dwm = LoadLibraryW(wide("dwmapi.dll"));
    defer if (dwm) |dll| {
        _ = FreeLibrary(dll);
    };
    var manager = Manager{ .physical = old_dpi != 0, .debug = debug, .adopt_pid = adopt_pid, .instance = instance, .live_resize = live_resize, .a = a, .term = command, .sweep_new = if (term) |arg| terminalCommand(arg) else true, .shell_command = shell, .grey = grey, .count = count, .job = CreateJobObjectW(null, null) orelse return error.CreateJob, .env = block, .dwm = if (dwm) |dll| @ptrCast(GetProcAddress(dll, "DwmGetWindowAttribute")) else null };
    defer manager.deinit();
    active = &manager;
    defer active = null;
    const host = CreateWindowExW(0x08000000, class_name, title, 0x80000000, 0, 0, 1, 1, null, null, instance, null) orelse return error.CreateWindow;
    defer _ = DestroyWindow(host);
    input_window = CreateWindowExW(0x80, wide("STATIC"), wide(""), 0x80000000, -32000, -32000, 1, 1, null, null, instance, null) orelse return error.CreateWindow;
    defer {
        _ = DestroyWindow(input_window.?);
        input_window = null;
    }
    _ = ShowWindow(input_window.?, 4);
    manager.host = host;
    defer manager.releasePick();
    tab_held = false;
    const keys = SetWindowsHookExW(13, tabHook, instance, 0);
    if (keys == null) std.debug.print("rio: could not grab Alt+Tab\n", .{});
    defer if (keys) |hook| {
        _ = UnhookWindowsHookEx(hook);
    };
    placeDesktop(host);
    manager.refresh();
    // EnumWindows visits the highest window first. Reserve the two
    // positions above these clients for rio's unmapped windows.
    for (manager.clients.items, 0..) |*c, i| c.stack_order = -2 - @as(i64, @intCast(i));
    if (SetTimer(host, 1, 100, null) == 0) return error.Timer;
    var queued_tabs: std.ArrayList(bool) = .empty;
    defer queued_tabs.deinit(a);
    while (!manager.exit) {
        var msg: Message = undefined;
        if (GetMessageW(&msg, null, 0, 0) <= 0) break;
        if (debug and msg.id != 0x113) std.debug.print("rio: hwnd {?*} message 0x{x}\n", .{ msg.hwnd, msg.id });
        if (msg.hwnd == input_window and msg.id == 0x100) msg.hwnd = host;
        if (msg.hwnd == host and msg.id == shuffle_message) {
            try queued_tabs.append(a, msg.w != 0);
        } else {
            _ = TranslateMessage(&msg);
            _ = DispatchMessageW(&msg);
        }
        manager.finishPick();
        // C's mouse grabs leave key presses queued. Check after dispatch
        // because releasing a menu can synchronously start a selection
        // and releasing that selection can start a sweep.
        if (queued_tabs.items.len != 0 and manager.select == null and manager.drag == null and !ui.menuOpen() and !ui.sweeping()) {
            for (queued_tabs.items) |lower| manager.shuffle(lower);
            queued_tabs.clearRetainingCapacity();
        }
    }
    return 0;
}

test "respect original rio edge offset only until the pointer leaves the border" {
    const b = Box{ .x = 655, .y = 215, .w = 570, .h = 410 };
    var drag = Drag{ .frame = @ptrFromInt(1), .base = b, .anchor = .{ .x = 1223, .y = 434 }, .left = false, .right = true, .top = false, .bottom = false };
    try std.testing.expectEqual(b, drag.rect(drag.anchor));
    try std.testing.expectEqual(503, drag.rect(.{ .x = 1158, .y = 434 }).w);
    try std.testing.expectEqual(568, drag.rect(drag.anchor).w);
}

test "rio tiles Win32 clients in separate work areas" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    // Supply work areas independently from the display driver. The
    // second starts lower and ends above the first, leaving two gaps.
    const areas = [_]Rect{
        .{ .left = 0, .top = 0, .right = 320, .bottom = 360 },
        .{ .left = 320, .top = 40, .right = 720, .bottom = 320 },
    };
    const instance = GetModuleHandleW(null) orelse return error.NoModule;
    const host = CreateWindowExW(0x08000080, wide("STATIC"), wide(""), 0x80000000, 0, 0, 720, 360, null, null, instance, null) orelse return error.CreateWindow;
    defer _ = DestroyWindow(host);
    try std.testing.expect(shapeDesktop(host, &areas, monitors.bounds(&areas)));
    const pid = GetCurrentProcessId();
    const process = OpenProcess(0x100000, 0, pid) orelse return error.OpenTestProcess;
    defer _ = CloseHandle(process);
    var clients: [3]Client = @splat(.{ .pid = pid, .thread = GetCurrentThreadId(), .desktop = 0, .process = process });
    defer for (&clients) |*c| {
        c.destroyFrames();
        if (c.hwnd) |h| _ = DestroyWindow(h);
    };
    for (&clients, [_]i32{ 30, 360, 540 }) |*c, x| {
        c.hwnd = CreateWindowExW(0x08000080, wide("STATIC"), wide(""), 0x80000000, x, 60, 120, 90, null, null, instance, null) orelse return error.CreateWindow;
        for (&c.frames) |*f| f.* = CreateWindowExW(0x08000080, wide("STATIC"), wide(""), 0x80000000, x, 60, 4, 4, null, null, instance, null) orelse return error.CreateWindow;
        c.box = .{ .x = 0, .y = 0, .w = 0, .h = 0 };
        c.show(true);
    }
    Manager.tileClients(host, &clients, &areas);
    const expected = [_]Rect{
        .{ .left = 5, .top = 5, .right = 315, .bottom = 355 },
        .{ .left = 325, .top = 45, .right = 515, .bottom = 315 },
        .{ .left = 525, .top = 45, .right = 715, .bottom = 315 },
    };
    for (clients, expected) |c, want| {
        var rect: Rect = undefined;
        if (GetWindowRect(c.hwnd.?, &rect) == 0) return error.LostClient;
        try std.testing.expectEqual(want, rect);
    }
}

test "Rio frames touch visible edges with asymmetric DWM margins on a secondary monitor" {
    const raw = Rect{ .left = -1808, .top = 40, .right = -192, .bottom = 1049 };
    const visible = Rect{ .left = -1800, .top = 40, .right = -200, .bottom = 1040 };
    const margins = FrameInsets.measure(raw, visible);
    try std.testing.expectEqual(visible, margins.inner(raw));
    const work = Rect{ .left = -1920, .top = -64, .right = 0, .bottom = 976 };
    const placed = margins.outer(work, 4);
    try std.testing.expectEqual(Rect{ .left = -1916, .top = -60, .right = -4, .bottom = 972 }, margins.inner(placed));
    try std.testing.expectEqual(FrameInsets{}, FrameInsets.measure(raw, work));
    try std.testing.expectEqual(FrameInsets{}, FrameInsets.measure(visible, visible));
}
