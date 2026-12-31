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
    w.notify_capture_loss = true;
    try t.expect(PostMessageW(w.hwnd, 0x102, 0xd83d, 0) != 0);
    try t.expect(PostMessageW(w.hwnd, 0x102, 0xde80, 0) != 0);
    try t.expect(PostMessageW(w.hwnd, 0x201, 5, (7 << 16) | 5) != 0);
    try t.expect(PostMessageW(w.hwnd, 0x202, 0, (7 << 16) | 5) != 0);
    try t.expect(PostMessageW(w.hwnd, 0x207, 16, (7 << 16) | 5) != 0);
    try t.expect(PostMessageW(w.hwnd, 0x215, 0, 0) != 0);
    try t.expect(PostMessageW(w.hwnd, 0x10, 0, 0) != 0);
    var key = false;
    var button = false;
    var cancellations: usize = 0;
    for (0..100) |_| {
        if (!try w.waitEvent(100)) continue;
        switch (try w.event()) {
            .key => |k| key = key or k == 0x1f680,
            .mouse => |m| {
                if (m.cancelled) cancellations += 1;
                button = button or (m.x == 5 and m.y == 7 and m.buttons == 1 and m.shift);
            },
            .expose => try w.present(frame),
            .close => break,
            else => {},
        }
    } else return error.NoClose;
    try t.expect(key and button);
    try t.expectEqual(1, cancellations);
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

extern "user32" fn LoadCursorW(?win.HINSTANCE, *const anyopaque) callconv(.winapi) ?win.HANDLE;
extern "user32" fn SetCursor(?win.HANDLE) callconv(.winapi) ?win.HANDLE;
extern "user32" fn GetCursor() callconv(.winapi) ?win.HANDLE;
extern "user32" fn SendMessageW(win.HWND, u32, usize, isize) callconv(.winapi) isize;
test "client area selects and resets a Plan 9 cursor" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    var w: Window = undefined;
    try w.open(t.io, t.allocator, &env, "Cursor", 200, 100);
    defer w.close();
    const arrow = LoadCursorW(null, @ptrFromInt(32512)) orelse return error.NoArrow;
    const wait = LoadCursorW(null, @ptrFromInt(32514)) orelse return error.NoWaitCursor;
    _ = SetCursor(wait);
    try t.expect(GetCursor() == wait);
    try t.expectEqual(1, SendMessageW(w.hwnd, 0x20, @intFromPtr(w.hwnd), 1));
    try t.expect(GetCursor() == arrow);
    try w.setCursor(.{ .offset = draw.Pt(-3, -5), .clr = @splat(255), .set = @splat(85) });
    const custom = w.custom_cursor orelse return error.CursorMissing;
    try t.expectEqual(1, SendMessageW(w.hwnd, 0x20, @intFromPtr(w.hwnd), 1));
    try t.expect(GetCursor() == custom);
    try w.setCursor(null);
    try t.expect(GetCursor() == arrow);
}

extern "user32" fn FindWindowExW(?win.HWND, ?win.HWND, [*:0]const u16, ?[*:0]const u16) callconv(.winapi) ?win.HWND;
extern "user32" fn GetWindowThreadProcessId(win.HWND, *u32) callconv(.winapi) u32;
extern "user32" fn IsWindowVisible(win.HWND) callconv(.winapi) i32;
extern "kernel32" fn GetProcessId(win.HANDLE) callconv(.winapi) u32;
extern "kernel32" fn WaitForSingleObject(win.HANDLE, u32) callconv(.winapi) u32;
extern "kernel32" fn TerminateProcess(win.HANDLE, u32) callconv(.winapi) i32;

// Each Acme file tag starts with a 12-pixel layout box immediately
// below a two-pixel divider. Its height depends on the previous file.
fn acmeFileTags(dc: win.HDC, x: i32) usize {
    var count: usize = 0;
    var y: i32 = 34;
    while (y < 600) : (y += 1) {
        if (GetPixel(dc, x, y) == 0xcc8888 and GetPixel(dc, x, y - 1) == 0 and GetPixel(dc, x, y - 2) == 0)
            count += 1;
    }
    return count;
}

test "installed acme sizes its initial window from the desktop without an explicit display" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const api = struct {
        const Rect = extern struct { left: i32, top: i32, right: i32, bottom: i32 };
        extern "user32" fn GetClientRect(win.HWND, *Rect) callconv(.winapi) i32;
    };
    const io = t.io;
    std.Io.Dir.cwd().access(io, "acme.exe", .{}) catch return error.SkipZigTest;
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    const size = try @import("window.zig").initialSize(io, t.allocator, &env);
    var editor = try std.process.spawn(io, .{ .argv = &.{".\\acme.exe"} });
    defer if (editor.id) |id| {
        _ = TerminateProcess(id, 1);
        _ = editor.wait(io) catch {};
    };
    const h = try editorWindow(editor.id.?, "acme");
    var rect: api.Rect = undefined;
    try t.expect(api.GetClientRect(h, &rect) != 0);
    try t.expectEqual(@as(i32, size.w), rect.right);
    try t.expectEqual(@as(i32, size.h), rect.bottom);
    try t.expect(PostMessageW(h, 0x10, 0, 0) != 0);
    try t.expectEqual(0, WaitForSingleObject(editor.id.?, 10000));
    try t.expect((try editor.wait(io)).success());
}

test "installed acme opens a visible window without a namespace or explicit display" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const io = t.io;
    // The suite runs from the install bin directory. Standalone zig test
    // remains usable when the installation is elsewhere.
    std.Io.Dir.cwd().access(io, "acme.exe", .{}) catch return error.SkipZigTest;
    // This fixture drives the optional Ctrl shortcuts via WM_CHAR.
    var shortcuts = try t.environ.createMap(t.allocator);
    defer shortcuts.deinit();
    try shortcuts.put("PLAN9PORT_EXTENSIONS", "1");
    var editor = try std.process.spawn(io, .{ .environ_map = &shortcuts, .argv = &.{ ".\\acme.exe", "-W", "800x600" } });
    defer if (editor.id) |id| {
        _ = TerminateProcess(id, 1);
        _ = editor.wait(io) catch {};
    };
    const h = try editorWindow(editor.id.?, "acme");
    // Acme starts with an empty left column and a directory on the right.
    for (0..100) |_| {
        if (WaitForSingleObject(editor.id.?, 40) == 0) return error.AcmeClosed;
        const dc = GetDC(h) orelse return error.NoDeviceContext;
        defer _ = ReleaseDC(h, dc);
        if (GetPixel(dc, 479, 120) == 0 and GetPixel(dc, 477, 120) == 0xffffff and GetPixel(dc, 494, 120) == 0xeaffff) break;
    } else return error.AcmeMissingDivider;
    // Place the pointer over the directory before Ctrl-N. Otherwise a
    // desktop pointer in the left column changes the command target.
    try t.expect(PostMessageW(h, 0x200, 0, (120 << 16) | 650) != 0);
    try t.expect(PostMessageW(h, 0x102, 14, 0) != 0);
    for (0..100) |_| {
        if (WaitForSingleObject(editor.id.?, 40) == 0) return error.AcmeClosed;
        const dc = GetDC(h) orelse return error.NoDeviceContext;
        defer _ = ReleaseDC(h, dc);
        if (acmeFileTags(dc, 481) == 2 and GetPixel(dc, 390, 316) == 0xffffff) break;
    } else return error.AcmeMissingFileTag;
    // Move the right column's square 40 pixels across the client.
    try t.expect(PostMessageW(h, 0x201, 1, (21 << 16) | 485) != 0);
    try t.expect(PostMessageW(h, 0x200, 1, (21 << 16) | 525) != 0);
    // A column drag shows only the box cursor until release.
    try t.expectEqual(258, WaitForSingleObject(editor.id.?, 100));
    {
        const dc = GetDC(h) orelse return error.NoDeviceContext;
        defer _ = ReleaseDC(h, dc);
        try t.expectEqual(0, GetPixel(dc, 479, 120));
    }
    try t.expect(PostMessageW(h, 0x202, 0, (21 << 16) | 525) != 0);
    for (0..100) |_| {
        if (WaitForSingleObject(editor.id.?, 40) == 0) return error.AcmeClosed;
        const dc = GetDC(h) orelse return error.NoDeviceContext;
        defer _ = ReleaseDC(h, dc);
        if (GetPixel(dc, 525, 120) == 0 and GetPixel(dc, 479, 120) == 0xffffff) break;
    } else return error.AcmeDividerDidNotMove;
    // Send a harmless built-in rc command through the GUI. Its output
    // should add a third file tag without changing either existing file.
    try t.expect(PostMessageW(h, 0x200, 0, (450 << 16) | 650) != 0);
    for ([_]u16{ 18, 'e', 'c', 'h', 'o', ' ', 'r', 'e', 'a', 'd', 'y', 13 }) |c| try t.expect(PostMessageW(h, 0x102, c, 0) != 0);
    for (0..200) |_| {
        if (WaitForSingleObject(editor.id.?, 40) == 0) return error.AcmeClosed;
        const dc = GetDC(h) orelse return error.NoDeviceContext;
        defer _ = ReleaseDC(h, dc);
        if (acmeFileTags(dc, 528) == 3) break;
    } else return error.AcmeMissingCommandOutput;
    try t.expect(SetWindowPos(h, null, 0, 0, 580, 400, 6) != 0);
    // Allow late namespace errors to surface before closing.
    try t.expectEqual(258, WaitForSingleObject(editor.id.?, 500));
    try t.expect(PostMessageW(h, 0x10, 0, 0) != 0);
    try t.expectEqual(0, WaitForSingleObject(editor.id.?, 5000));
    try t.expect((try editor.wait(io)).success());
}

fn editorWindow(id: win.HANDLE, comptime title: []const u8) !win.HWND {
    const wide = std.unicode.utf8ToUtf16LeStringLiteral;
    const pid = GetProcessId(id);
    for (0..200) |_| {
        if (WaitForSingleObject(id, 50) == 0) return error.EditorExitedBeforeOpening;
        var prev: ?win.HWND = null;
        while (FindWindowExW(null, prev, wide("Plan9ZigFramebuffer"), wide(title))) |h| {
            prev = h;
            var owner: u32 = 0;
            _ = GetWindowThreadProcessId(h, &owner);
            if (owner != pid or IsWindowVisible(h) == 0) continue;
            return h;
        }
    }
    return error.EditorWindowNotFound;
}

fn expectAcmeSave(id: win.HANDLE, dir: std.Io.Dir, file: []const u8, expected: []const u8, stage: []const u8) !void {
    var buf: [128]u8 = undefined;
    for (0..300) |_| {
        if (WaitForSingleObject(id, 50) == 0) {
            std.debug.print("acme exited during {s}\n", .{stage});
            return error.AcmeClosed;
        }
        const actual = dir.readFile(t.io, file, &buf) catch continue;
        if (std.mem.eql(u8, expected, actual)) return;
    }
    const actual = dir.readFile(t.io, file, &buf) catch |err| {
        std.debug.print("acme timeout during {s}, scratch read failed with {s}\n", .{ stage, @errorName(err) });
        return error.AcmeSaveTimeout;
    };
    std.debug.print("acme timeout during {s}, expected {x}, read {x}\n", .{ stage, expected, actual });
    return error.AcmeSaveTimeout;
}

test "installed acme edits and saves a Windows path with spaces and Unicode" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const io = t.io;
    std.Io.Dir.cwd().access(io, "acme.exe", .{}) catch return error.SkipZigTest;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const file = "Acme test λ.txt";
    try tmp.dir.writeFile(io, .{ .sub_path = file, .data = "old" });
    const dir = try tmp.dir.realPathFileAlloc(io, file, t.allocator);
    defer t.allocator.free(dir);
    // This fixture drives the optional Ctrl shortcuts via WM_CHAR.
    var shortcuts = try t.environ.createMap(t.allocator);
    defer shortcuts.deinit();
    try shortcuts.put("PLAN9PORT_EXTENSIONS", "1");
    var editor = try std.process.spawn(io, .{ .environ_map = &shortcuts, .argv = &.{ ".\\acme.exe", "-b", "-c1", dir } });
    defer if (editor.id) |id| {
        _ = TerminateProcess(id, 1);
        _ = editor.wait(io) catch {};
    };
    const h = try editorWindow(editor.id.?, "acme");
    try t.expect(PostMessageW(h, 0x102, 5, 0) != 0); // Ctrl-E
    // Save once, replace the entire buffer, undo, redo and undo again,
    // then append Unicode input and save a second time.
    try t.expect(PostMessageW(h, 0x102, '!', 0) != 0);
    // A close request with unsaved changes must leave the editor open.
    try t.expect(PostMessageW(h, 0x10, 0, 0) != 0);
    // The warning opens and focuses +Errors. Wait until the new pane is
    // mapped, then click the original body before sending Ctrl-S.
    _ = try acmeBodyY(h, editor.id.?, .lower);
    const original = try acmeBodyY(h, editor.id.?, .top) | 120;
    try t.expect(PostMessageW(h, 0x201, 1, original) != 0);
    try t.expect(PostMessageW(h, 0x202, 0, original) != 0);
    try t.expect(PostMessageW(h, 0x102, 19, 0) != 0);
    try expectAcmeSave(editor.id.?, tmp.dir, file, "old!", "first Put after close warning");
    for ([_]u16{ 2, 'x', 26, 25, 26, 5, ' ' }) |c| try t.expect(PostMessageW(h, 0x102, c, 0) != 0);
    // Tap Alt and compose lambda, then send a UTF-16 surrogate pair.
    try t.expect(PostMessageW(h, 0x104, 0x12, 0) != 0);
    try t.expect(PostMessageW(h, 0x105, 0x12, 0) != 0);
    for ([_]u16{ 'X', '0', '3', 'b', 'b', 0xd83d, 0xde80, 19 }) |c| try t.expect(PostMessageW(h, 0x102, c, 0) != 0);
    try expectAcmeSave(editor.id.?, tmp.dir, file, "old! λ🚀", "second Put after undo and redo");
    const new_file = "new α.txt";
    const path = try std.fs.path.join(t.allocator, &.{ std.fs.path.dirname(dir).?, new_file });
    defer t.allocator.free(path);
    const units = try std.unicode.wtf8ToWtf16LeAlloc(t.allocator, path);
    defer t.allocator.free(units);
    for ([_]u16{ 14, 'n', 'e', 'w', 19 }) |c| try t.expect(PostMessageW(h, 0x102, c, 0) != 0);
    for (units) |unit| try t.expect(PostMessageW(h, 0x102, unit, 0) != 0);
    try t.expect(PostMessageW(h, 0x102, 13, 0) != 0);
    try expectAcmeSave(editor.id.?, tmp.dir, new_file, "new", "new file path entry");
    // Open the same C:\... file by a sam line address. Apply a single
    // selection-local substitution and Put the new file a second time.
    try t.expect(PostMessageW(h, 0x102, 15, 0) != 0);
    for (units) |unit| try t.expect(PostMessageW(h, 0x102, unit, 0) != 0);
    for ([_]u16{ ':', '1', 13, 7, 's', '/', 'n', '/', 'N', '/', 13, 19 }) |c| try t.expect(PostMessageW(h, 0x102, c, 0) != 0);
    try expectAcmeSave(editor.id.?, tmp.dir, new_file, "New", "addressed open and sam Edit");
    try t.expect(PostMessageW(h, 0x10, 0, 0) != 0);
    if (WaitForSingleObject(editor.id.?, 10000) != 0) return error.AcmeDidNotCloseAfterAllSaves;
    try t.expect((try editor.wait(io)).success());
    const saved = try tmp.dir.readFileAlloc(io, file, t.allocator, .limited(100));
    defer t.allocator.free(saved);
    try t.expectEqualStrings("old! λ🚀", saved);
    const created = try tmp.dir.readFileAlloc(io, new_file, t.allocator, .limited(100));
    defer t.allocator.free(created);
    try t.expectEqualStrings("New", created);
}

// File names are fully visible in Acme. A long native path can wrap
// across several tag lines before the first body row.
fn acmeBodyY(h: win.HWND, id: win.HANDLE, pane: enum { top, lower }) !isize {
    for (0..100) |_| {
        if (WaitForSingleObject(id, 40) == 0) return error.AcmeClosed;
        const dc = GetDC(h) orelse return error.NoDeviceContext;
        defer _ = ReleaseDC(h, dc);
        // A paint can land midway through this scan. Check the separator
        // and tag *after* sampling the body, or the click could land many
        // blank lines below the first directory entry. The text-free gap
        // at x=14 has stable background colors even with wrapped names.
        var y: i32 = 34;
        var seen: usize = 0;
        while (y < 600) : (y += 1) {
            if (GetPixel(dc, 14, y) == 0xeaffff and GetPixel(dc, 14, y - 1) == 0xcc8888 and GetPixel(dc, 14, y - 2) == 0xffffea) {
                if (pane == .top or seen != 0) return @as(isize, y + 2) << 16;
                seen += 1;
            }
        }
    }
    return if (pane == .top) error.MissingAcmeBody else error.DirectoryEntryDidNotOpen;
}

test "Acme middle-button command selection applies an addressed edit and saves Unicode text" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const io = t.io;
    std.Io.Dir.cwd().access(io, "acme.exe", .{}) catch return error.SkipZigTest;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const file = "edit δ.txt";
    const script = "Edit 2s/a/A/\r\n";
    try tmp.dir.writeFile(io, .{ .sub_path = file, .data = script ++ "λalpha\r\n" });
    const path = try tmp.dir.realPathFileAlloc(io, file, t.allocator);
    defer t.allocator.free(path);
    var editor = try std.process.spawn(io, .{ .argv = &.{ ".\\acme.exe", "-c1", "-f", "/mnt/font/Fixed/15/font", path } });
    defer if (editor.id) |id| {
        _ = TerminateProcess(id, 1);
        _ = editor.wait(io) catch {};
    };
    const h = try editorWindow(editor.id.?, "acme");
    const body_y = try acmeBodyY(h, editor.id.?, .top);
    // Sweep the first line with WM_MBUTTONDOWN, WM_MOUSEMOVE and
    // WM_MBUTTONUP. Releasing B2 applies Edit immediately. Then middle-click Putall.
    try t.expect(PostMessageW(h, 0x207, 16, 17 | body_y) != 0);
    try t.expect(PostMessageW(h, 0x200, 16, 280 | body_y) != 0);
    try t.expect(PostMessageW(h, 0x208, 0, 280 | body_y) != 0);
    const putall = (7 << 16) | (16 + 9 * "Newcol Kill Pu".len);
    try t.expect(PostMessageW(h, 0x207, 16, putall) != 0);
    try t.expect(PostMessageW(h, 0x208, 0, putall) != 0);
    try expectAcmeSave(editor.id.?, tmp.dir, file, script ++ "λAlpha\r\n", "middle-button Edit");
    try t.expect(PostMessageW(h, 0x10, 0, 0) != 0);
    try t.expectEqual(0, WaitForSingleObject(editor.id.?, 10000));
    try t.expect((try editor.wait(io)).success());
}

test "Acme button 3 opens a Unicode directory entry in a private folder" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const io = t.io;
    std.Io.Dir.cwd().access(io, "acme.exe", .{}) catch return error.SkipZigTest;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const file = "sample δ.txt";
    try tmp.dir.writeFile(io, .{ .sub_path = file, .data = "first\r\n  file" });
    const path = try tmp.dir.realPathFileAlloc(io, file, t.allocator);
    defer t.allocator.free(path);
    // This fixture drives the optional Ctrl shortcuts via WM_CHAR.
    var shortcuts = try t.environ.createMap(t.allocator);
    defer shortcuts.deinit();
    try shortcuts.put("PLAN9PORT_EXTENSIONS", "1");
    var editor = try std.process.spawn(io, .{ .environ_map = &shortcuts, .argv = &.{ ".\\acme.exe", "-a", std.fs.path.dirname(path).? } });
    defer if (editor.id) |id| {
        _ = TerminateProcess(id, 1);
        _ = editor.wait(io) catch {};
    };
    const h = try editorWindow(editor.id.?, "acme");
    const point = 20 | try acmeBodyY(h, editor.id.?, .top);
    try t.expect(PostMessageW(h, 0x204, 2, point) != 0);
    try t.expect(PostMessageW(h, 0x205, 0, point) != 0);
    // Opening a directory entry splits the 800x600 client into two
    // panes. Do not send edits while the directory still owns the focus.
    const lower = try acmeBodyY(h, editor.id.?, .lower);
    try t.expect(PostMessageW(h, 0x200, 0, 20 | lower) != 0);
    try t.expect(PostMessageW(h, 0x102, 2, 0) != 0); // Select all
    try t.expect(PostMessageW(h, 0x100, 0x27, 0) != 0); // Right
    for ([_]u16{ '!', 13, 'x', 19 }) |c| try t.expect(PostMessageW(h, 0x102, c, 0) != 0);
    try expectAcmeSave(editor.id.?, tmp.dir, file, "first\r\n  file!\r\n  x", "directory entry Put");
    try t.expect(PostMessageW(h, 0x10, 0, 0) != 0);
    try t.expectEqual(0, WaitForSingleObject(editor.id.?, 10000));
    try t.expect((try editor.wait(io)).success());
    const saved = try tmp.dir.readFileAlloc(io, file, t.allocator, .limited(100));
    defer t.allocator.free(saved);
    try t.expectEqualStrings("first\r\n  file!\r\n  x", saved);
}

extern "user32" fn GetWindowRgn(win.HWND, win.HANDLE) callconv(.winapi) i32;
extern "gdi32" fn CreateRectRgn(i32, i32, i32, i32) callconv(.winapi) ?win.HANDLE;
extern "gdi32" fn DeleteObject(win.HANDLE) callconv(.winapi) i32;
extern "gdi32" fn PtInRegion(win.HANDLE, i32, i32) callconv(.winapi) i32;

test "rio desktop region preserves monitor gaps and taskbars" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const monitors = @import("riomonitors.zig");
    const rio = @import("winrio.zig");
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    var window: Window = undefined;
    try window.open(t.io, t.allocator, &env, "rio region test", 320, 200);
    defer window.close();
    const areas = [_]monitors.Rect{
        .{ .left = -120, .top = 60, .right = 0, .bottom = 150 },
        .{ .left = 0, .top = 0, .right = 200, .bottom = 200 },
    };
    try t.expect(rio.shapeDesktop(window.hwnd, &areas, monitors.bounds(&areas)));
    const region = CreateRectRgn(0, 0, 0, 0) orelse return error.MissingRegion;
    defer _ = DeleteObject(region);
    try t.expect(GetWindowRgn(window.hwnd, region) != 0);
    try t.expect(PtInRegion(region, 90, 59) == 0);
    try t.expect(PtInRegion(region, 90, 60) != 0);
    try t.expect(PtInRegion(region, 119, 149) != 0);
    try t.expect(PtInRegion(region, 119, 150) == 0);
    try t.expect(PtInRegion(region, 120, 150) != 0);
    try t.expect(rio.shapeDesktop(window.hwnd, areas[1..], areas[1]));
    try t.expect(GetWindowRgn(window.hwnd, region) == 0);
}

test "installed sam resizes and saves addressed edits without an explicit display" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const io = t.io;
    std.Io.Dir.cwd().access(io, "sam.exe", .{}) catch return error.SkipZigTest;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const file = "sam test λ.txt";
    try tmp.dir.writeFile(io, .{ .sub_path = file, .data = "before" });
    const path = try tmp.dir.realPathFileAlloc(io, file, t.allocator);
    defer t.allocator.free(path);
    var editor = try std.process.spawn(io, .{ .argv = &.{ ".\\sam.exe", path } });
    defer if (editor.id) |id| {
        _ = TerminateProcess(id, 1);
        _ = editor.wait(io) catch {};
    };
    const hwnd = try editorWindow(editor.id.?, "sam");
    try t.expect(SetWindowPos(hwnd, null, 0, 0, 530, 420, 6) != 0);
    // Run the addressed edit, then use Escape to switch to the body.
    // Undo a replacement and append a non-BMP character after End.
    for ([_]u16{ ',', 'c', '/', 0x03bb, '/', 13, 'w', 13, 27, 1, 'x', 26 }) |c| try t.expect(PostMessageW(hwnd, 0x102, c, 0) != 0);
    try t.expect(PostMessageW(hwnd, 0x100, 0x23, 0) != 0);
    for ([_]u16{ 0xd83d, 0xde80, 19, '!' }) |c| try t.expect(PostMessageW(hwnd, 0x102, c, 0) != 0);
    // Drag from new to write on the right-button file menu.
    try t.expect(PostMessageW(hwnd, 0x204, 2, (160 << 16) | 150) != 0);
    try t.expect(PostMessageW(hwnd, 0x200, 2, (196 << 16) | 150) != 0);
    try t.expect(PostMessageW(hwnd, 0x205, 0, (196 << 16) | 150) != 0);
    for ([_]u16{ 27, 'q', 13 }) |c| try t.expect(PostMessageW(hwnd, 0x102, c, 0) != 0);
    if (WaitForSingleObject(editor.id.?, 15000) != 0) return error.SamWriteQuitTimeout;
    try t.expect((try editor.wait(io)).success());
    var buf: [128]u8 = undefined;
    try t.expectEqualStrings("λ🚀!", try tmp.dir.readFile(io, file, &buf));
}

test {
    _ = @import("winzone.zig");
}

test "Acme inline path editing, modified square and Put on Windows" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const io = t.io;
    std.Io.Dir.cwd().access(io, "acme.exe", .{}) catch return error.SkipZigTest;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "old", .data = "" });
    const old = try tmp.dir.realPathFileAlloc(io, "old", t.allocator);
    defer t.allocator.free(old);
    const file = "inline δ.txt";
    const path = try std.fs.path.join(t.allocator, &.{ std.fs.path.dirname(old).?, file });
    defer t.allocator.free(path);
    const units = try std.unicode.wtf8ToWtf16LeAlloc(t.allocator, path);
    defer t.allocator.free(units);
    // This fixture drives the optional Ctrl shortcuts via WM_CHAR.
    var shortcuts = try t.environ.createMap(t.allocator);
    defer shortcuts.deinit();
    try shortcuts.put("PLAN9PORT_EXTENSIONS", "1");
    var editor = try std.process.spawn(io, .{ .environ_map = &shortcuts, .argv = &.{ ".\\acme.exe", "-c1", "-f", "/mnt/font/Fixed/15/font", old } });
    defer if (editor.id) |id| {
        _ = TerminateProcess(id, 1);
        _ = editor.wait(io) catch {};
    };
    const h = try editorWindow(editor.id.?, "acme");
    _ = try acmeBodyY(h, editor.id.?, .top);
    try t.expect(PostMessageW(h, 0x201, 1, 18 | (37 << 16)) != 0);
    try t.expect(PostMessageW(h, 0x202, 0, 18 | (37 << 16)) != 0);
    try t.expect(PostMessageW(h, 0x102, 2, 0) != 0);
    for (units) |unit| try t.expect(PostMessageW(h, 0x102, unit, 0) != 0);
    try t.expect(PostMessageW(h, 0x200, 0, 36 | (150 << 16)) != 0);
    try t.expect(PostMessageW(h, 0x102, 'Z', 0) != 0);
    for (0..100) |_| {
        if (WaitForSingleObject(editor.id.?, 40) == 0) return error.AcmeClosed;
        const dc = GetDC(h) orelse return error.NoDeviceContext;
        defer _ = ReleaseDC(h, dc);
        if (GetPixel(dc, 5, 37) == 0x990000) break;
    } else return error.MissingModifiedSquare;
    try t.expect(PostMessageW(h, 0x102, 19, 0) != 0);
    try expectAcmeSave(editor.id.?, tmp.dir, file, "Z", "inline filename Put");
    for (0..100) |_| {
        if (WaitForSingleObject(editor.id.?, 40) == 0) return error.AcmeClosed;
        const dc = GetDC(h) orelse return error.NoDeviceContext;
        defer _ = ReleaseDC(h, dc);
        if (GetPixel(dc, 5, 37) == 0xffffea) break;
    } else return error.StaleModifiedSquare;
    try t.expect(PostMessageW(h, 0x10, 0, 0) != 0);
    try t.expectEqual(0, WaitForSingleObject(editor.id.?, 5000));
    try t.expect((try editor.wait(io)).success());
}
