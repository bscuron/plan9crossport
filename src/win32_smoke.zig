// Native, interactive desktop test. Run explicitly on a Windows desktop:
// zig test src/win32_smoke.zig -luser32 -lgdi32
const std = @import("std");
const Window = @import("win32window.zig");
const win = std.os.windows;
const draw = @import("draw.zig");
const t = std.testing;
extern "user32" fn GetDC(win.HWND) callconv(.winapi) ?win.HDC;
extern "user32" fn ReleaseDC(win.HWND, win.HDC) callconv(.winapi) i32;
extern "gdi32" fn GetPixel(win.HDC, i32, i32) callconv(.winapi) u32;
extern "user32" fn PostMessageW(win.HWND, u32, usize, isize) callconv(.winapi) i32;

test "native window presents top-down BGR pixels and dispatches UTF-16 and mouse input" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    var w: Window = undefined;
    try w.open(t.io, t.allocator, &env, "Plan 9 display test", 256, 128);
    defer w.close();
    var frame = try @import("memdraw.zig").Image.init(t.allocator, draw.Rect(0, 0, 256, 128), draw.XRGB32);
    defer frame.deinit();
    frame.put(draw.Pt(4, 3), 0xff0000);
    frame.put(draw.Pt(4, 124), 0x0000ff);
    // Wine's X11 driver maps the window asynchronously. Pump messages
    // until the client area is drawable before checking actual pixels.
    for (0..100) |_| {
        if (try w.waitEvent(25)) _ = try w.event();
        try w.present(frame);
        const dc = GetDC(w.hwnd) orelse return error.NoDeviceContext;
        defer _ = ReleaseDC(w.hwnd, dc);
        if (GetPixel(dc, 4, 3) != 0xffffffff and GetPixel(dc, 4, 124) != 0xffffffff) break;
    } else return error.ClientNotDrawable;
    {
        const dc = GetDC(w.hwnd) orelse return error.NoDeviceContext;
        defer _ = ReleaseDC(w.hwnd, dc);
        // GetPixel returns COLORREF in 0x00bbggrr order.
        try t.expectEqual(0x0000ff, GetPixel(dc, 4, 3));
        try t.expectEqual(0xff0000, GetPixel(dc, 4, 124));
    }
    try t.expect(PostMessageW(w.hwnd, 0x102, 0xd83d, 0) != 0);
    try t.expect(PostMessageW(w.hwnd, 0x102, 0xde80, 0) != 0);
    try t.expect(PostMessageW(w.hwnd, 0x201, 1, (7 << 16) | 5) != 0);
    try t.expect(PostMessageW(w.hwnd, 0x202, 0, (7 << 16) | 5) != 0);
    try t.expect(PostMessageW(w.hwnd, 0x10, 0, 0) != 0);
    var key = false;
    var button = false;
    for (0..100) |_| {
        if (!try w.waitEvent(100)) continue;
        switch (try w.event()) {
            .key => |k| key = key or k == 0x1f680,
            .mouse => |m| button = button or (m.x == 5 and m.y == 7 and m.buttons == 1),
            .expose => try w.present(frame),
            .close => break,
            else => {},
        }
    } else return error.NoClose;
    try t.expect(key and button);
}

extern "user32" fn SetWindowPos(win.HWND, ?win.HWND, i32, i32, i32, i32, u32) callconv(.winapi) i32;
test "native resize updates the client frame" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    var w: Window = undefined;
    try w.openResizable(t.io, t.allocator, &env, "Resize test", 256, 128);
    defer w.close();
    try t.expect(SetWindowPos(w.hwnd, null, 0, 0, 560, 410, 6) != 0);
    const actual = w.takeResize() orelse return error.NoResize;
    try t.expect(actual.w > 256 and actual.h > 128);
    var frame = try @import("memdraw.zig").Image.init(t.allocator, draw.Rect(0, 0, actual.w, actual.h), draw.XRGB32);
    defer frame.deinit();
    try w.present(frame);
}

extern "user32" fn GetCursor() callconv(.winapi) ?win.HANDLE;
extern "user32" fn SendMessageW(win.HWND, u32, usize, isize) callconv(.winapi) isize;
test "client area selects and resets a Plan 9 cursor" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    var w: Window = undefined;
    try w.open(t.io, t.allocator, &env, "Cursor", 200, 100);
    defer w.close();
    try w.setCursor(.{ .offset = draw.Pt(-3, -5), .clr = @splat(255), .set = @splat(85) });
    const custom = w.custom_cursor orelse return error.CursorMissing;
    try t.expectEqual(1, SendMessageW(w.hwnd, 0x20, @intFromPtr(w.hwnd), 1));
    try t.expect(GetCursor() == custom);
    try w.setCursor(null);
    try t.expect(GetCursor() != custom);
}
