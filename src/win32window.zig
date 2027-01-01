// The renderer already stores x8r8g8b8 pixels in B,G,R,X order. A top-down
// BI_RGB DIB uses the same bytes and needs no conversion or vertical flip.
const std = @import("std");
const Io = std.Io;
const keyboard = @import("keyboard.zig");
const Alloc = std.mem.Allocator;
const W = @This();
const win = std.os.windows;
const HWND = win.HWND;
const HDC = win.HDC;
const Handle = win.HANDLE;
const Image = @import("memdraw.zig").Image;
const Wide = [*:0]const u16;
const Point = extern struct { x: i32, y: i32 };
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
    background: ?Handle = null,
    menu: ?Wide = null,
    name: Wide = class_name,
};
const Bitmap = extern struct {
    size: u32 = 40,
    width: i32,
    height: i32,
    planes: u16 = 1,
    bits: u16 = 32,
    compression: u32 = 0,
    length: u32 = 0,
    xppm: i32 = 0,
    yppm: i32 = 0,
    used: u32 = 0,
    important: u32 = 0,
};
const class_name = std.unicode.utf8ToUtf16LeStringLiteral("Plan9ZigFramebuffer");
const api = struct {
    extern "kernel32" fn GetStartupInfoW(*win.STARTUPINFOW) callconv(.winapi) void;
    extern "kernel32" fn GetModuleHandleW(?Wide) callconv(.winapi) ?win.HINSTANCE;
    extern "kernel32" fn GetFileType(Handle) callconv(.winapi) u32;
    extern "kernel32" fn PeekNamedPipe(Handle, ?*anyopaque, u32, ?*u32, *u32, ?*u32) callconv(.winapi) i32;
    extern "user32" fn RegisterClassW(*const Class) callconv(.winapi) u16;
    extern "user32" fn CreateCursor(?win.HINSTANCE, i32, i32, i32, i32, *const anyopaque, *const anyopaque) callconv(.winapi) ?Handle;
    extern "user32" fn DestroyCursor(Handle) callconv(.winapi) i32;
    extern "user32" fn SetCursor(?Handle) callconv(.winapi) ?Handle;
    extern "user32" fn GetCursor() callconv(.winapi) ?Handle;
    extern "user32" fn LoadCursorW(?win.HINSTANCE, Wide) callconv(.winapi) ?Handle;
    extern "user32" fn CreateWindowExW(u32, Wide, Wide, u32, i32, i32, i32, i32, ?HWND, ?Handle, win.HINSTANCE, ?*anyopaque) callconv(.winapi) ?HWND;
    extern "user32" fn SetWindowPos(HWND, ?HWND, i32, i32, i32, i32, u32) callconv(.winapi) i32;
    extern "user32" fn AdjustWindowRect(*Rect, u32, i32) callconv(.winapi) i32;
    extern "user32" fn DestroyWindow(HWND) callconv(.winapi) i32;
    extern "user32" fn DefWindowProcW(HWND, u32, usize, isize) callconv(.winapi) isize;
    extern "user32" fn SetWindowTextW(HWND, Wide) callconv(.winapi) i32;
    extern "user32" fn ValidateRect(HWND, ?*const Rect) callconv(.winapi) i32;
    extern "user32" fn GetDC(HWND) callconv(.winapi) ?HDC;
    extern "user32" fn ReleaseDC(HWND, HDC) callconv(.winapi) i32;
    extern "user32" fn FindWindowW(Wide, Wide) callconv(.winapi) ?HWND;
    extern "user32" fn IsIconic(HWND) callconv(.winapi) i32;
    extern "user32" fn ShowWindow(HWND, i32) callconv(.winapi) i32;
    extern "user32" fn SetForegroundWindow(HWND) callconv(.winapi) i32;
    extern "user32" fn GetCapture() callconv(.winapi) ?HWND;
    extern "user32" fn GetCursorPos(*Point) callconv(.winapi) i32;
    extern "user32" fn GetAsyncKeyState(i32) callconv(.winapi) i16;
    extern "user32" fn SetCapture(HWND) callconv(.winapi) ?HWND;
    extern "user32" fn ReleaseCapture() callconv(.winapi) i32;
    extern "user32" fn ClientToScreen(HWND, *Point) callconv(.winapi) i32;
    extern "user32" fn SetCursorPos(i32, i32) callconv(.winapi) i32;
    extern "user32" fn ScreenToClient(HWND, *Point) callconv(.winapi) i32;
    extern "user32" fn GetKeyState(i32) callconv(.winapi) i16;
    extern "user32" fn GetMessageTime() callconv(.winapi) i32;
    extern "user32" fn PeekMessageW(*Message, ?HWND, u32, u32, u32) callconv(.winapi) i32;
    extern "user32" fn TranslateMessage(*const Message) callconv(.winapi) i32;
    extern "user32" fn DispatchMessageW(*const Message) callconv(.winapi) isize;
    extern "user32" fn MsgWaitForMultipleObjectsEx(u32, ?[*]const Handle, u32, u32, u32) callconv(.winapi) u32;
    extern "gdi32" fn SetDIBitsToDevice(HDC, i32, i32, u32, u32, i32, i32, u32, u32, [*]const u8, *const Bitmap, u32) callconv(.winapi) i32;
};
pub const Mouse = struct { x: i32, y: i32, buttons: u32, time: u32, primary: u32 = 1, shift: bool = false, cancelled: bool = false };
pub const Event = union(enum) { key: u32, mouse: Mouse, expose, close, ignored };
a: Alloc,
hwnd: HWND = undefined,
custom_cursor: ?Handle = null,
width: u16,
height: u16,
pending: [128]Event = undefined,
first: usize = 0,
count: usize = 0,
high: ?u16 = null,
closing: bool = false,
capturing: bool = false,
notify_capture_loss: bool = false,
editor_keys: bool = false,
capture_origin: ?Point = null,
editor_buttons: @import("editorbuttons.zig").Buttons(Mouse) = .{},
alt_down: bool = false,
focus_lost: bool = false,
rio_pointers: bool = false,
resizable: bool = false,
window_style: u32 = 0,
pending_size: ?Size = null,
const Size = struct { w: u16, h: u16 };
pub fn requestResize(self: *W, width: u16, height: u16) !void {
    var r = Rect{ .left = 0, .top = 0, .right = width, .bottom = height };
    if (api.AdjustWindowRect(&r, self.window_style, 0) == 0) return error.InvalidRectangle;
    // Keep the window position, stacking order and activation unchanged.
    if (api.SetWindowPos(self.hwnd, null, 0, 0, r.right - r.left, r.bottom - r.top, 0x16) == 0) return error.ResizeFailed;
}
pub fn takeResize(self: *W) ?Size {
    const size = self.pending_size orelse return null;
    self.pending_size = null;
    self.width = size.w;
    self.height = size.h;
    return size;
}
fn onSize(self: *W, width: u16, height: u16) void {
    if (!self.resizable or width == 0 or height == 0 or width > 8192 or height > 8192) return;
    const notify = self.pending_size == null;
    self.pending_size = if (width == self.width and height == self.height) null else .{ .w = width, .h = height };
    if (notify and self.pending_size != null) self.push(.ignored);
}
// The applications run one message loop and own one top-level window on
// each GUI thread. Keep the Window at a stable address until close.
threadlocal var active: ?*W = null;

pub fn open(self: *W, _: Io, a: Alloc, _: *const std.process.Environ.Map, title: []const u8, width: u16, height: u16) !void {
    return self.create(a, title, width, height, false, false, null);
}
pub fn openResizable(self: *W, _: Io, a: Alloc, env: *const std.process.Environ.Map, title: []const u8, width: u16, height: u16) !void {
    return self.create(a, title, width, height, true, std.mem.eql(u8, title, "9term") and std.mem.eql(u8, env.get("PLAN9_RIO") orelse "", "1"), null);
}
pub fn openResizableAt(self: *W, a: Alloc, title: []const u8, width: u16, height: u16, origin: @import("draw.zig").Point) !void {
    return self.create(a, title, width, height, true, false, origin);
}
fn create(self: *W, a: Alloc, title: []const u8, width: u16, height: u16, resizable: bool, rio: bool, origin: ?@import("draw.zig").Point) !void {
    if (active != null) return error.WindowAlreadyOpen;
    const name = try std.unicode.wtf8ToWtf16LeAllocZ(a, title);
    defer a.free(name);
    const instance = api.GetModuleHandleW(null) orelse return error.NoModule;
    const class = Class{ .instance = instance, .cursor = api.LoadCursorW(null, @ptrFromInt(32512)) };
    if (api.RegisterClassW(&class) == 0 and @backingInt(win.GetLastError()) != 1410) return error.RegisterClassFailed;
    // Add a sizing border and maximize button only for clients that reflow.
    var style: u32 = if (resizable) 0x10cf0000 else 0x10ca0000;
    var r = Rect{ .left = 0, .top = 0, .right = width, .bottom = height };
    if (api.AdjustWindowRect(&r, style, 0) == 0) return error.InvalidRectangle;
    var x: i32 = std.math.minInt(i32);
    var y: i32 = std.math.minInt(i32);
    // Devdraw coordinates describe the client area. CreateWindowExW
    // takes the top-left corner of the surrounding frame instead.
    if (origin) |p| {
        x = p.x +| r.left;
        y = p.y +| r.top;
    }
    if (rio) {
        var startup: win.STARTUPINFOW = undefined;
        api.GetStartupInfoW(&startup);
        const geometry = win.STARTF_USEPOSITION | win.STARTF_USESIZE;
        if (startup.dwFlags & geometry == geometry and startup.dwXSize > 0 and startup.dwYSize > 0 and startup.dwXSize <= 65535 and startup.dwYSize <= 65535) {
            style = 0x90000000; // WS_POPUP | WS_VISIBLE, rio supplies all four borders.
            x = @bitCast(startup.dwX);
            y = @bitCast(startup.dwY);
            r = .{ .left = 0, .top = 0, .right = @intCast(startup.dwXSize), .bottom = @intCast(startup.dwYSize) };
        }
    }
    self.* = .{ .a = a, .width = width, .height = height, .resizable = resizable, .window_style = style };
    active = self;
    errdefer active = null;
    self.hwnd = api.CreateWindowExW(0, class_name, name, style, x, y, r.right - r.left, r.bottom - r.top, null, null, instance, null) orelse return error.CreateWindowFailed;
}
fn replaceCursor(self: *W, next: ?Handle) void {
    if (self.custom_cursor) |old| {
        if (api.GetCursor() == old) _ = api.SetCursor(next orelse api.LoadCursorW(null, @ptrFromInt(32512)));
        _ = api.DestroyCursor(old);
    }
    self.custom_cursor = next;
}
pub fn warp(self: *W, p: @import("draw.zig").Point) void {
    if (p.x < 0 or p.y < 0 or p.x >= self.width or p.y >= self.height) return;
    self.warpPointer(p) catch {};
}
pub fn warpPointer(self: *W, p: @import("draw.zig").Point) !void {
    var pt = Point{ .x = p.x, .y = p.y };
    if (api.ClientToScreen(self.hwnd, &pt) == 0) return;
    // Wine skips the X11 warp if the requested client point matches
    // the last delivered move, even after the cursor left the window.
    if (self.capture_origin) |from| {
        self.capture_origin = null;
        if (self.capturing and from.x == p.x and from.y == p.y and p.x > 0)
            _ = api.SetCursorPos(pt.x - 1, pt.y);
    }
    _ = api.SetCursorPos(pt.x, pt.y);
}
pub fn setCursor(self: *W, shape: ?@import("cursor.zig").Cursor2) !void {
    const c = shape orelse return self.replaceCursor(null);
    // Set bits draw black, clear-only bits draw white, others preserve the pixel.
    var mask: [128]u8 = undefined;
    var invert: [128]u8 = undefined;
    for (c.clr, c.set, 0..) |clear, set, i| {
        mask[i] = ~(clear | set);
        invert[i] = clear & ~set;
    }
    const handle = api.CreateCursor(null, std.math.clamp(0 -| c.offset.x, 0, 31), std.math.clamp(0 -| c.offset.y, 0, 31), 32, 32, &mask, &invert) orelse return error.CursorCreationFailed;
    self.replaceCursor(handle);
}
pub fn close(self: *W) void {
    self.replaceCursor(null);
    if (self.rio_pointers) @import("rioui.zig").releasePointers();
    _ = api.DestroyWindow(self.hwnd);
    active = null;
}
pub fn foreground(self: *W) !void {
    if (api.IsIconic(self.hwnd) != 0) _ = api.ShowWindow(self.hwnd, 9); // SW_RESTORE
    _ = api.SetForegroundWindow(self.hwnd);
}
extern "user32" fn SetPropW(HWND, Wide, Handle) callconv(.winapi) i32;
extern "user32" fn RemovePropW(HWND, Wide) callconv(.winapi) ?Handle;
const hold_property = std.unicode.utf8ToUtf16LeStringLiteral("_9WM_HOLD_MODE");
pub fn setHold(self: *W, enabled: bool) !void {
    if (enabled) {
        if (SetPropW(self.hwnd, hold_property, @ptrFromInt(1)) == 0) return error.SetHold;
    } else _ = RemovePropW(self.hwnd, hold_property);
}
pub fn label(self: *W, text: []const u8) !void {
    const title = try std.unicode.wtf8ToWtf16LeAllocZ(self.a, text);
    defer self.a.free(title);
    if (api.SetWindowTextW(self.hwnd, title) == 0) return error.InvalidLabel;
}
pub fn present(self: *W, im: Image) !void {
    return self.presentRows(im, 0, self.height);
}

// Describe the changed rows as a complete top-down DIB. Keeping the full
// stride avoids a second buffer for narrow rectangles.
pub fn presentRows(self: *W, im: Image, first_row: u16, rows: u16) !void {
    if (first_row >= self.height or rows == 0 or rows > self.height - first_row) return error.WrongFrame;
    if (im.chan != @import("draw.zig").XRGB32 or im.stride != @as(usize, self.width) * 4 or im.data.len != im.stride * self.height) return error.WrongFrame;
    const dc = api.GetDC(self.hwnd) orelse return error.NoDeviceContext;
    defer _ = api.ReleaseDC(self.hwnd, dc);
    const bitmap = Bitmap{ .width = self.width, .height = -@as(i32, rows) };
    const pixels = im.data[@as(usize, first_row) * im.stride ..];
    if (api.SetDIBitsToDevice(dc, 0, first_row, self.width, rows, 0, 0, 0, rows, pixels.ptr, &bitmap, 0) == 0) return error.PresentFailed;
}
fn push(self: *W, e: Event) void {
    if (self.count == self.pending.len) return;
    self.pending[(self.first + self.count) % self.pending.len] = e;
    self.count += 1;
}
fn character(self: *W, c: u16) void {
    const high = self.high;
    self.high = null;
    if (c >= 0xd800 and c <= 0xdbff) {
        self.high = c;
        return;
    }
    const value: u32 = if (c >= 0xdc00 and c <= 0xdfff) blk: {
        const h = high orelse return;
        break :blk 0x10000 + (@as(u32, h - 0xd800) << 10) + (c - 0xdc00);
    } else if (c == 13) 10 else c;
    self.push(.{ .key = value });
}
fn special(k: usize) ?u32 {
    return switch (k) {
        0x21 => keyboard.Kpgup,
        0x22 => keyboard.Kpgdown,
        0x23 => keyboard.Kend,
        0x24 => keyboard.Khome,
        0x25 => keyboard.Kleft,
        0x26 => keyboard.Kup,
        0x27 => keyboard.Kright,
        0x28 => keyboard.Kdown,
        0x2d => keyboard.Kins,
        0x2e => keyboard.Kdel,
        0x70...0x7b => @intCast(k - 0x70 + keyboard.KF + 1),
        else => null,
    };
}
fn signed(value: usize) i32 {
    return @as(i16, @bitCast(@as(u16, @truncate(value))));
}
fn buttons(flags: usize) u32 {
    return @intCast((flags & 1) | ((flags & 16) >> 3) | ((flags & 2) << 1));
}
pub const enableDevdrawKeys = enableEditorKeys;
pub fn enableEditorKeys(self: *W) !void {
    self.editor_keys = true;
}
fn editorModifier(self: *W, code: usize, down: bool) void {
    const alt = code == 0x12;
    const tap = alt and !down and self.alt_down;
    if (down or alt) self.alt_down = alt and down and !self.editor_buttons.held();
    if (self.editor_buttons.modifier(if (alt) 4 else 2, down)) |m| {
        self.push(.{ .mouse = m });
    } else if (tap) self.push(.{ .key = keyboard.Kalt });
}
fn procedure(hwnd: HWND, id: u32, w: usize, l: isize) callconv(.winapi) isize {
    const self = active orelse return api.DefWindowProcW(hwnd, id, w, l);
    if (self.editor_keys) switch (id) {
        0x100, 0x104, 0x101, 0x105 => { // WM_[SYS]KEYDOWN and WM_[SYS]KEYUP
            const down = id == 0x100 or id == 0x104;
            if (w == 0x11 or w == 0x12) {
                self.editorModifier(w, down);
                return 0;
            }
            if (down) self.alt_down = false;
        },
        8 => { // WM_KILLFOCUS may leave us without the key release.
            self.alt_down = false;
            self.editor_buttons = .{};
            self.focus_lost = true;
            self.push(.ignored);
        },
        0x201, 0x204, 0x207 => self.alt_down = false,
        else => {},
    };
    switch (id) {
        0x21, 0x20 => { // WM_MOUSEACTIVATE, WM_SETCURSOR
            // A framebuffer adopted after startup may not know about rio
            // yet. grabPointer sends WM_SETCURSOR with HTCLIENT and no
            // mouse message when the grab changes over a stationary client.
            if (self.rio_pointers or (id == 0x20 and l == 1)) {
                const wide = std.unicode.utf8ToUtf16LeStringLiteral;
                if (api.FindWindowW(wide("Plan9Rio"), wide("rio"))) |manager| {
                    if (@import("rioui.zig").clientPointer(manager)) {
                        self.rio_pointers = true;
                        return if (id == 0x21) 3 else 1;
                    }
                }
            }
            if (id == 0x21 or (l & 0xffff) != 1) return api.DefWindowProcW(hwnd, id, w, l);
            // Never leave the previous application's busy cursor in place.
            _ = api.SetCursor(self.custom_cursor orelse api.LoadCursorW(null, @ptrFromInt(32512)));
            return 1;
        },
        5 => { // WM_SIZE, excluding minimized zero-sized windows
            const coords: usize = @bitCast(l);
            if (w != 1) self.onSize(@truncate(coords), @truncate(coords >> 16));
        },
        0x10 => self.closing = true,
        0x0f => {
            _ = api.ValidateRect(hwnd, null);
            self.push(.expose);
        },
        0x100 => if (special(w)) |k| {
            self.push(.{ .key = k });
        } else return api.DefWindowProcW(hwnd, id, w, l),
        0x102 => self.character(@truncate(w)),
        0x215 => { // WM_CAPTURECHANGED can arrive without button-up.
            if (self.capturing and @as(usize, @bitCast(l)) != @intFromPtr(hwnd)) {
                self.capturing = false;
                self.editor_buttons = .{};
                if (self.notify_capture_loss) self.push(.{ .mouse = .{ .x = 0, .y = 0, .buttons = 0, .cancelled = true, .time = @bitCast(api.GetMessageTime()) } });
            }
        },
        0x200, 0x201, 0x202, 0x204, 0x205, 0x207, 0x208, 0x20a => {
            const coords: usize = @bitCast(l);
            var pt = Point{ .x = signed(coords), .y = signed(coords >> 16) };
            var b = buttons(w);
            if (id == 0x20a) {
                _ = api.ScreenToClient(hwnd, &pt);
                b |= if (signed(w >> 16) > 0) @as(u32, 8) else 16;
            } else if (id != 0x200) {
                // Wine can route a grab transition to the terminal under
                // the pointer. Do not take capture away from rio or type
                // the selection click into the terminal.
                if (self.rio_pointers and !self.capturing) {
                    const wide = std.unicode.utf8ToUtf16LeStringLiteral;
                    if (api.FindWindowW(wide("Plan9Rio"), wide("rio"))) |manager| {
                        var at = pt;
                        if (api.ClientToScreen(hwnd, &at) != 0 and api.ScreenToClient(manager, &at) != 0 and
                            @import("rioui.zig").forwardButton(manager, id, w, at.x, at.y)) return 0;
                    }
                }
                // A chord is one grab. Reacquiring on B2 can synchronously
                // send WM_CAPTURECHANGED before Acme receives the cut.
                if (self.capturing != (b != 0)) {
                    self.capturing = b != 0;
                    if (self.capturing) _ = api.SetCapture(hwnd) else _ = api.ReleaseCapture();
                }
            }
            var m = Mouse{ .x = pt.x, .y = pt.y, .buttons = b, .time = @bitCast(api.GetMessageTime()), .shift = w & 4 != 0, .primary = if (w & 8 != 0) 2 else if (api.GetKeyState(0x12) < 0) 4 else 1 };
            self.capture_origin = null;
            if (self.editor_keys) m = self.editor_buttons.track(m);
            self.push(.{ .mouse = m });
            if (id == 0x20a) {
                m.buttons &= 7;
                self.push(.{ .mouse = m });
            }
        },
        else => return api.DefWindowProcW(hwnd, id, w, l),
    }
    return 0;
}
fn pump(self: *W) bool {
    var msg: Message = undefined;
    while (self.count == 0 and !self.closing and api.PeekMessageW(&msg, null, 0, 0, 1) != 0) {
        if (msg.id == 0x12) {
            self.closing = true;
            break;
        }
        _ = api.TranslateMessage(&msg);
        _ = api.DispatchMessageW(&msg);
    }
    return self.closing or self.count != 0;
}
// Wine can keep capture but omit WM_MOUSEMOVE outside the client.
// Recover motion only while Acme owns a drag and no message is queued.
fn capturedMotion(self: *W) bool {
    if (!self.editor_keys or !self.capturing or api.GetCapture() != self.hwnd) return false;
    var pt: Point = undefined;
    if (api.GetCursorPos(&pt) == 0 or api.ScreenToClient(self.hwnd, &pt) == 0) return false;
    var m = self.editor_buttons.last;
    if (m.x == pt.x and m.y == pt.y) return false;
    if (pt.x >= 0 and pt.x < self.width and pt.y >= 0 and pt.y < self.height) return false;
    if (m.buttons == 0) return false;
    for ([_]i32{ 1, 4, 2 }, [_]u32{ 1, 2, 4 }) |key, bit| {
        if (m.buttons & bit != 0 and api.GetAsyncKeyState(key) >= 0) return false;
    }
    self.capture_origin = .{ .x = m.x, .y = m.y };
    m.x = pt.x;
    m.y = pt.y;
    self.push(.{ .mouse = self.editor_buttons.track(m) });
    return true;
}
pub fn waitEvent(self: *W, ms: i32) !bool {
    if (self.pump()) return true;
    const result = api.MsgWaitForMultipleObjectsEx(0, null, @bitCast(ms), 0x04ff, 4);
    if (result == 0xffffffff) return error.WaitFailed;
    return self.pump() or (ms > 0 and self.capturedMotion());
}
pub fn ready(self: *W, stdin_ready: bool) !bool {
    const h = Io.File.stdin().handle;
    while (true) {
        if (self.pump()) return true;
        if (stdin_ready or api.GetFileType(h) != 3) return false;
        var n: u32 = 0;
        if (api.PeekNamedPipe(h, null, 0, null, &n, null) == 0 or n != 0) return false;
        if (try self.waitEvent(10)) return true;
    }
}
pub fn lostFocus(self: *W) bool {
    const lost = self.focus_lost;
    self.focus_lost = false;
    return lost;
}
pub fn event(self: *W) !Event {
    while (!try self.waitEvent(-1)) {}
    if (self.closing) return .close;
    const e = self.pending[self.first];
    self.first = (self.first + 1) % self.pending.len;
    self.count -= 1;
    return e;
}
test "Windows input maps mouse buttons, negative coordinates, private keys and surrogate pairs" {
    const t = std.testing;
    try t.expectEqual(2, buttons(16));
    try t.expectEqual(4, buttons(2));
    try t.expectEqual(-3, signed(0xfffd));
    try t.expectEqual(@as(?u32, 0xf011), special(0x25));
    var w = W{ .a = t.allocator, .width = 1, .height = 1 };
    w.character(0xd83d);
    w.character(0xde80);
    w.character(13);
    try t.expectEqual(0x1f680, w.pending[0].key);
    try t.expectEqual(10, w.pending[1].key);
    try t.expectEqual(40, @sizeOf(Bitmap));
}

test "only resizable Win32 clients consume coalesced sizes" {
    const t = std.testing;
    var w = W{ .a = t.allocator, .width = 200, .height = 150 };
    w.onSize(300, 200);
    try t.expect(w.takeResize() == null);
    w.resizable = true;
    w.onSize(310, 220);
    w.onSize(400, 250);
    w.onSize(0, 0);
    try t.expectEqual(1, w.count);
    try t.expectEqual(Size{ .w = 400, .h = 250 }, w.takeResize().?);
    try t.expectEqual(400, w.width);
    try t.expect(w.takeResize() == null);
}

test "Acme Win32 modifier key-up keeps real buttons and only an idle Alt tap composes" {
    const t = std.testing;
    var w = W{ .a = t.allocator, .width = 200, .height = 150 };
    _ = w.editor_buttons.track(.{ .x = 70, .y = 42, .buttons = 5, .time = 15 });
    w.editorModifier(0x11, true);
    w.editorModifier(0x11, false);
    try t.expectEqual(7, w.pending[0].mouse.buttons);
    try t.expectEqual(5, w.pending[1].mouse.buttons);
    _ = w.editor_buttons.track(.{ .x = 60, .y = 12, .buttons = 3, .time = 16 });
    w.editorModifier(0x12, true);
    w.editorModifier(0x12, false);
    try t.expectEqual(7, w.pending[2].mouse.buttons);
    try t.expectEqual(3, w.pending[3].mouse.buttons);
    try t.expectEqual(60, w.pending[3].mouse.x);
    _ = w.editor_buttons.track(.{ .x = 60, .y = 12, .buttons = 0, .time = 17 });
    w.editorModifier(0x12, true);
    w.editorModifier(0x12, false);
    try t.expectEqual(keyboard.Kalt, w.pending[4].key);
    try t.expectEqual(5, w.count);

    w.editorModifier(0x11, true);
    const right = w.editor_buttons.track(.{ .x = 60, .y = 12, .buttons = 4, .time = 18 });
    try t.expectEqual(4, right.buttons);
    w.editorModifier(0x12, true);
    w.editorModifier(0x12, false);
    w.editorModifier(0x11, false);
    try t.expectEqual(6, w.pending[5].mouse.buttons);
    try t.expectEqual(6, w.pending[6].mouse.buttons);
    try t.expectEqual(4, w.pending[7].mouse.buttons);
}
