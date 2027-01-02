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
    // Adding and releasing B2 during a B1 drag must not cancel B1.
    try t.expect(PostMessageW(w.hwnd, 0x207, 17, (7 << 16) | 5) != 0);
    try t.expect(PostMessageW(w.hwnd, 0x208, 1, (7 << 16) | 5) != 0);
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

fn acmeMouse(h: win.HWND, button: enum { select, execute, look }, start: isize, end: isize) !void {
    const down: u32 = switch (button) {
        .select => 0x201,
        .execute => 0x207,
        .look => 0x204,
    };
    const mask: usize = switch (button) {
        .select => 1,
        .execute => 16,
        .look => 2,
    };
    try t.expect(PostMessageW(h, down, mask, start) != 0);
    if (start != end) try t.expect(PostMessageW(h, 0x200, mask, end) != 0);
    try t.expect(PostMessageW(h, down + 1, 0, end) != 0);
}
fn acmeText(h: win.HWND, text: []const u8) !void {
    const units = try std.unicode.wtf8ToWtf16LeAlloc(t.allocator, text);
    defer t.allocator.free(units);
    for (units) |unit| try t.expect(PostMessageW(h, 0x102, unit, 0) != 0);
}
fn acmePutall(h: win.HWND) !void {
    const putall = (7 << 16) | (16 + 9 * "Newcol Kill Pu".len);
    try acmeMouse(h, .execute, putall, putall);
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
    var editor = try std.process.spawn(io, .{ .argv = &.{ ".\\acme.exe", "-W", "800x600" } });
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
    // Execute New in the right column tag.
    try acmeMouse(h, .execute, (22 << 16) | 505, (22 << 16) | 505);
    for (0..100) |_| {
        if (WaitForSingleObject(editor.id.?, 40) == 0) return error.AcmeClosed;
        const dc = GetDC(h) orelse return error.NoDeviceContext;
        defer _ = ReleaseDC(h, dc);
        if (acmeFileTags(dc, 481) == 2 and GetPixel(dc, 390, 316) == 0xffffff) break;
    } else return error.AcmeMissingFileTag;
    // Post one uninterrupted gesture. Holding synthetic input across a
    // pause for GetPixel lets Windows inject an unpressed WM_MOUSEMOVE
    // at the physical pointer when Acme takes capture. The XTest suite
    // uses an actual held button to check the intermediate geometry.
    try acmeMouse(h, .select, (21 << 16) | 485, (21 << 16) | 525);
    for (0..100) |_| {
        if (WaitForSingleObject(editor.id.?, 40) == 0) return error.AcmeClosed;
        const dc = GetDC(h) orelse return error.NoDeviceContext;
        defer _ = ReleaseDC(h, dc);
        if (GetPixel(dc, 525, 120) == 0 and GetPixel(dc, 479, 120) == 0xffffff) break;
    } else {
        const dc = GetDC(h) orelse return error.NoDeviceContext;
        defer _ = ReleaseDC(h, dc);
        var x: i32 = 0;
        while (x < 800) : (x += 1) {
            if (GetPixel(dc, x, 120) == 0 and GetPixel(dc, x - 1, 120) == 0xffffff) break;
        }
        std.debug.print("Acme divider after release at {d}, expected 525, old={x} target={x}\n", .{ x, GetPixel(dc, 479, 120), GetPixel(dc, 525, 120) });
        return error.AcmeDividerDidNotMove;
    }
    // Send a harmless built-in rc command through the GUI. Its output
    // should add a third file tag without changing either existing file.
    const row = 7 << 16;
    try acmeMouse(h, .select, row | 17, row | 700);
    try acmeText(h, "echo ready");
    try acmeMouse(h, .execute, row | 17, row | 700);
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

fn acmeRead(path: []const u8) ![]u8 {
    const result = try std.process.run(t.allocator, t.io, .{ .argv = &.{ ".\\9p.exe", "read", path } });
    defer t.allocator.free(result.stderr);
    if (!result.term.success()) {
        t.allocator.free(result.stdout);
        std.debug.print("reading {s}: {s}\n", .{ path, result.stderr });
        return error.AcmeReadFailed;
    }
    return result.stdout;
}

test "installed Acme executes win and receives terminal output without NAMESPACE" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const io = t.io;
    std.Io.Dir.cwd().access(io, "acme.exe", .{}) catch return error.SkipZigTest;
    var editor = try std.process.spawn(io, .{ .argv = &.{ ".\\acme.exe", "-W", "800x600" } });
    defer if (editor.id) |id| {
        _ = TerminateProcess(id, 1);
        _ = editor.wait(io) catch {};
    };
    const h = try editorWindow(editor.id.?, "acme");
    for (0..100) |_| {
        if (WaitForSingleObject(editor.id.?, 40) == 0) return error.AcmeClosed;
        const dc = GetDC(h) orelse return error.NoDeviceContext;
        defer _ = ReleaseDC(h, dc);
        if (acmeFileTags(dc, 481) > 0) break;
    } else return error.AcmeMissingFileTag;

    // Execute from the row tag, with Acme's actual environment and cwd.
    const row = 7 << 16;
    try acmeMouse(h, .select, row | 17, row | 700);
    try acmeText(h, "win -n WinProbe cmd.exe /c echo win-ready");
    try acmeMouse(h, .execute, row | 17, row | 700);
    for (0..50) |_| {
        if (WaitForSingleObject(editor.id.?, 100) == 0) return error.AcmeClosed;
        const index = try acmeRead("acme/index");
        defer t.allocator.free(index);
        var lines = std.mem.tokenizeScalar(u8, index, '\n');
        while (lines.next()) |line| {
            if (std.mem.find(u8, line, "/-WinProbe") == null) continue;
            var fields = std.mem.tokenizeScalar(u8, line, ' ');
            var buf: [64]u8 = undefined;
            const path = try std.fmt.bufPrint(&buf, "acme/{s}/body", .{fields.next().?});
            const body = try acmeRead(path);
            defer t.allocator.free(body);
            try t.expect(std.mem.findScalar(u8, body, 27) == null);
            if (std.mem.find(u8, body, "win-ready") != null) return;
        }
    }
    return error.AcmeWinMissingOutput;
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
    const commands = "Undo Redo\n";
    try tmp.dir.writeFile(io, .{ .sub_path = file, .data = commands ++ "old" });
    const dir = try tmp.dir.realPathFileAlloc(io, file, t.allocator);
    defer t.allocator.free(dir);
    var editor = try std.process.spawn(io, .{ .argv = &.{ ".\\acme.exe", "-b", "-c1", "-W", "960x620", "-f", "/mnt/font/Fixed/15/font", dir } });
    defer if (editor.id) |id| {
        _ = TerminateProcess(id, 1);
        _ = editor.wait(io) catch {};
    };
    const h = try editorWindow(editor.id.?, "acme");
    _ = try acmeBodyY(h, editor.id.?, .top);
    // The width of the generated menu changes after every Undo, Redo
    // and Put. Collapse the file tag with Up before recording the line
    // coordinates, otherwise a long install path can shift the body.
    const tag = (37 << 16) | 24;
    try acmeMouse(h, .select, tag, tag);
    try t.expect(PostMessageW(h, 0x100, 0x26, 0) != 0);
    const body = for (0..100) |_| {
        const y = try acmeBodyY(h, editor.id.?, .top);
        if (y == (52 << 16)) break y;
    } else return error.AcmeTagDidNotCollapse;
    const second = body + (15 << 16);
    try acmeMouse(h, .select, second | 120, second | 120);
    try t.expect(PostMessageW(h, 0x102, '!', 0) != 0);
    // A close request with unsaved changes must leave the editor open.
    try t.expect(PostMessageW(h, 0x10, 0, 0) != 0);
    // The warning opens +Errors. Wait for it before executing Putall.
    _ = try acmeBodyY(h, editor.id.?, .lower);
    try acmePutall(h);
    try expectAcmeSave(editor.id.?, tmp.dir, file, commands ++ "old!", "first Put after close warning");
    // Replace the second line, then execute the literal commands on line one.
    try acmeMouse(h, .select, second | 17, second | 120);
    try acmeText(h, "x");
    try acmeMouse(h, .execute, body | 30, body | 30);
    try acmeMouse(h, .execute, body | 75, body | 75);
    try acmeMouse(h, .execute, body | 30, body | 30);
    try acmeMouse(h, .select, second | 120, second | 120);
    try acmeText(h, " ");
    // Tap Alt and compose lambda, then send a UTF-16 surrogate pair.
    try t.expect(PostMessageW(h, 0x104, 0x12, 0) != 0);
    try t.expect(PostMessageW(h, 0x105, 0x12, 0) != 0);
    for ([_]u16{ 'X', '0', '3', 'b', 'b', 0xd83d, 0xde80 }) |c| try t.expect(PostMessageW(h, 0x102, c, 0) != 0);
    try acmePutall(h);
    try expectAcmeSave(editor.id.?, tmp.dir, file, commands ++ "old! λ🚀", "second Put after undo and redo");
    try t.expect(PostMessageW(h, 0x10, 0, 0) != 0);
    if (WaitForSingleObject(editor.id.?, 10000) != 0) return error.AcmeDidNotCloseAfterAllSaves;
    try t.expect((try editor.wait(io)).success());
    const saved = try tmp.dir.readFileAlloc(io, file, t.allocator, .limited(100));
    defer t.allocator.free(saved);
    try t.expectEqualStrings(commands ++ "old! λ🚀", saved);
}

test "Acme New, addressed lookup and Edit for a Windows path with spaces" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const io = t.io;
    std.Io.Dir.cwd().access(io, "acme.exe", .{}) catch return error.SkipZigTest;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", t.allocator);
    defer t.allocator.free(dir);
    const new_file = "new α.txt";
    const path = try std.fs.path.join(t.allocator, &.{ dir, new_file });
    defer t.allocator.free(path);
    const initial = try std.fs.path.join(t.allocator, &.{ dir, "initial" });
    defer t.allocator.free(initial);
    // The full addressed drive path may wrap. A file body can show
    // multiple lines, unlike Acme's single-line column header.
    const reference = try std.mem.concat(t.allocator, u8, &.{ "1\n2\n3\n", path, ":3" });
    defer t.allocator.free(reference);
    try tmp.dir.writeFile(io, .{ .sub_path = "initial", .data = reference });
    var editor = try std.process.spawn(io, .{ .argv = &.{ ".\\acme.exe", "-c1", "-W", "960x620", "-f", "/mnt/font/Fixed/15/font", initial } });
    defer if (editor.id) |id| {
        _ = TerminateProcess(id, 1);
        _ = editor.wait(io) catch {};
    };
    const h = try editorWindow(editor.id.?, "acme");
    _ = try acmeBodyY(h, editor.id.?, .top);
    const column = 22 << 16;
    try acmeMouse(h, .execute, column | 24, column | 24);
    const lower = try acmeBodyY(h, editor.id.?, .lower);
    const tag = lower - (12 << 16);
    try acmeMouse(h, .select, tag | 17, tag | 17);
    try acmeText(h, path);
    const body = lower + (64 << 16);
    try acmeMouse(h, .select, body | 50, body | 50);
    // Putall deliberately skips new paths. Execute Put from the body.
    const script = "Put\nEdit s/n/N/\n";
    try acmeText(h, "Put\rEdit s/n/N/\rnew");
    const put = try acmePutPoint(h, editor.id.?, true);
    try acmeMouse(h, .execute, put, put);
    try expectAcmeSave(editor.id.?, tmp.dir, new_file, script ++ "new", "new file path entry");
    // Sweep from line four through EOF, including any wrapped text.
    const start = (try acmeBodyY(h, editor.id.?, .top)) + (45 << 16);
    try acmeMouse(h, .look, start | 17, (start + (60 << 16)) | 900);
    // Wait for the selected third line. The Put and the lookup can
    // both change which rows the new file's body occupies.
    const edit = for (0..100) |_| {
        const line = try acmeBodyY(h, editor.id.?, .lower);
        const dc = GetDC(h) orelse return error.NoDeviceContext;
        defer _ = ReleaseDC(h, dc);
        if (GetPixel(dc, 18, @as(i32, @intCast(line >> 16)) + 29) == 0x9eeeee) break line + (15 << 16);
    } else return error.AcmeAddressNotSelected;
    try acmeMouse(h, .execute, edit | 17, edit | 240);
    try acmePutall(h);
    try expectAcmeSave(editor.id.?, tmp.dir, new_file, script ++ "New", "addressed open and sam Edit");
    try t.expect(PostMessageW(h, 0x10, 0, 0) != 0);
    if (WaitForSingleObject(editor.id.?, 10000) != 0) return error.AcmeDidNotCloseAfterAllSaves;
    try t.expect((try editor.wait(io)).success());
}

// The tag can still be wrapping while WM_CHAR messages are queued.
// Wait for the fixed font's Put command in the painted body before B2.
fn acmePutPoint(h: win.HWND, id: win.HANDLE, lower: bool) !isize {
    for (0..100) |_| {
        const line = if (lower) try acmeBodyY(h, id, .lower) else try acmeBodyY(h, id, .top);
        const dc = GetDC(h) orelse return error.NoDeviceContext;
        defer _ = ReleaseDC(h, dc);
        const y: i32 = @intCast(line >> 16);
        if (GetPixel(dc, 17, y) == 0 and GetPixel(dc, 26, y + 3) == 0 and GetPixel(dc, 37, y + 1) == 0 and GetPixel(dc, 14, y) == 0xeaffff) return line | 24;
    }
    return error.AcmePutNotPainted;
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

test "Acme B1 drag and B2 cut, chord undo and coalesced motion on Windows" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const io = t.io;
    std.Io.Dir.cwd().access(io, "acme.exe", .{}) catch return error.SkipZigTest;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const file = "cut.txt";
    try tmp.dir.writeFile(io, .{ .sub_path = file, .data = "abcdeλ\nsecond\n" });
    const path = try tmp.dir.realPathFileAlloc(io, file, t.allocator);
    defer t.allocator.free(path);
    var editor = try std.process.spawn(io, .{ .argv = &.{ ".\\acme.exe", "-c1", "-W", "1000x600", "-f", "/mnt/font/Fixed/15/font", path } });
    defer if (editor.id) |id| {
        _ = TerminateProcess(id, 1);
        _ = editor.wait(io) catch {};
    };
    const h = try editorWindow(editor.id.?, "acme");
    const y = try acmeBodyY(h, editor.id.?, .top);
    // Undo the first cut with B3 while B1 is still down, then cut
    // the same five runes when the movement arrives with B2 itself.
    for ([_]bool{ true, false }) |motion| {
        try t.expect(PostMessageW(h, 0x201, 1, y | 17) != 0);
        if (motion) try t.expect(PostMessageW(h, 0x200, 1, y | 62) != 0);
        try t.expect(PostMessageW(h, 0x207, 17, y | 62) != 0);
        try t.expect(PostMessageW(h, 0x208, 1, y | 62) != 0);
        if (motion) {
            try t.expect(PostMessageW(h, 0x204, 3, y | 62) != 0);
            try t.expect(PostMessageW(h, 0x205, 1, y | 62) != 0);
        }
        try t.expect(PostMessageW(h, 0x202, 0, y | 62) != 0);
    }
    try acmePutall(h);
    try expectAcmeSave(editor.id.?, tmp.dir, file, "λ\nsecond\n", "B1+B2 cut");
    try t.expect(PostMessageW(h, 0x10, 0, 0) != 0);
    try t.expectEqual(0, WaitForSingleObject(editor.id.?, 10000));
    try t.expect((try editor.wait(io)).success());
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
    var editor = try std.process.spawn(io, .{ .argv = &.{ ".\\acme.exe", "-a", "-c1", "-W", "800x600", "-f", "/mnt/font/Fixed/15/font", std.fs.path.dirname(path).? } });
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
    const second = lower + (15 << 16);
    try acmeMouse(h, .select, second | 120, second | 120);
    try acmeText(h, "!\rx");
    try acmePutall(h);
    // Acme inserts LF, including in existing files containing CRLF.
    try expectAcmeSave(editor.id.?, tmp.dir, file, "first\r\n  file!\n  x", "directory entry Put");
    try t.expect(PostMessageW(h, 0x10, 0, 0) != 0);
    try t.expectEqual(0, WaitForSingleObject(editor.id.?, 10000));
    try t.expect((try editor.wait(io)).success());
    const saved = try tmp.dir.readFileAlloc(io, file, t.allocator, .limited(100));
    defer t.allocator.free(saved);
    try t.expectEqualStrings("first\r\n  file!\n  x", saved);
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
    for ([_]u16{ 0xd83d, 0xde80, '!' }) |c| try t.expect(PostMessageW(hwnd, 0x102, c, 0) != 0);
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
    var editor = try std.process.spawn(io, .{ .argv = &.{ ".\\acme.exe", "-c1", "-f", "/mnt/font/Fixed/15/font", old } });
    defer if (editor.id) |id| {
        _ = TerminateProcess(id, 1);
        _ = editor.wait(io) catch {};
    };
    const h = try editorWindow(editor.id.?, "acme");
    _ = try acmeBodyY(h, editor.id.?, .top);
    try acmeMouse(h, .select, 17 | (37 << 16), 17 | (37 << 16));
    // Ctrl-E and Ctrl-U operate on the full logical tag, even if it wraps.
    try acmeText(h, "\x05\x15");
    try acmeText(h, path);
    try t.expect(PostMessageW(h, 0x200, 0, 36 | (150 << 16)) != 0);
    try acmeText(h, "Put Z");
    for (0..100) |_| {
        if (WaitForSingleObject(editor.id.?, 40) == 0) return error.AcmeClosed;
        const dc = GetDC(h) orelse return error.NoDeviceContext;
        defer _ = ReleaseDC(h, dc);
        if (GetPixel(dc, 5, 37) == 0x990000) break;
    } else return error.MissingModifiedSquare;
    const put = try acmePutPoint(h, editor.id.?, false);
    try acmeMouse(h, .execute, put, put);
    try expectAcmeSave(editor.id.?, tmp.dir, file, "Put Z", "inline filename Put");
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

test "installed Paint draws Cmd and exports the canvas through topng" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const io = t.io;
    const cwd = std.Io.Dir.cwd();
    cwd.access(io, "paint.exe", .{}) catch return error.SkipZigTest;
    const exe = try cwd.realPathFileAlloc(io, "paint.exe", t.allocator);
    defer t.allocator.free(exe);
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", t.allocator);
    defer t.allocator.free(dir);
    var env = try t.environ.createMap(t.allocator);
    defer env.deinit();
    _ = env.swapRemove("font");
    var child = try std.process.spawn(io, .{ .argv = &.{exe}, .cwd = .{ .path = dir }, .environ_map = &env });
    defer if (child.id) |id| {
        _ = TerminateProcess(id, 1);
        _ = child.wait(io) catch {};
    };
    const id = child.id.?;
    const h = try editorWindow(id, "paint");
    const dc = GetDC(h) orelse return error.NoDC;
    defer _ = ReleaseDC(h, dc);
    for (0..150) |_| {
        if (WaitForSingleObject(id, 40) == 0) return error.PaintExited;
        if (GetPixel(dc, 180, 160) == 0xffffff) break;
    } else return error.PaintNotReady;
    const point = (160 << 16) | 180;
    try acmeMouse(h, .select, point, point);
    try acmeText(h, "> topng > paint_drawing.png");
    // 31 cells including "Cmd ", plus six pixels on either side.
    for (0..250) |_| {
        if (WaitForSingleObject(id, 40) == 0) return error.PaintExited;
        if (GetPixel(dc, 174, 139) == 0xcc8888 and GetPixel(dc, 177, 142) == 0xf2e2e2 and
            GetPixel(dc, 464, 139) == 0xcc8888 and GetPixel(dc, 459, 150) == 0) break;
    } else return error.MissingPaintCommand;
    try acmeText(h, "\r");
    var buf: [4096]u8 = undefined;
    for (0..250) |_| {
        if (WaitForSingleObject(id, 40) == 0) return error.PaintExited;
        const data = tmp.dir.readFile(io, "paint_drawing.png", &buf) catch continue;
        if (!std.mem.endsWith(u8, data, "IEND\xaeB\x60\x82") or GetPixel(dc, 180, 160) != 0) continue;
        try t.expect(std.mem.startsWith(u8, data, "\x89PNG\r\n\x1a\n"));
        try t.expectEqualSlices(u8, "\x00\x00\x00\x03\x00\x00\x00\x03", data[16..24]);
        break;
    } else return error.PaintExportTimeout;
    try acmeText(h, "q\r");
    try t.expectEqual(0, WaitForSingleObject(id, 5000));
    try t.expect((try child.wait(io)).success());
}

test "Acme B2 combines file writes, rc filters, reads and substitutions on Windows" {
    try mixedAcmeEdit("Edit ,{\n1w saved\n1|tr a-z A-Z\n2r saved\n3s/e/E/g\n}\n");
}

test "Acme B2 applies out-of-order file reads and shell edits on Windows" {
    try mixedAcmeEdit("Edit ,{\n1w saved\n2r saved\n1|tr a-z A-Z\n3s/e/E/g\n}\n");
}

fn mixedAcmeEdit(comptime script: []const u8) !void {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const io = t.io;
    std.Io.Dir.cwd().access(io, "acme.exe", .{}) catch return error.SkipZigTest;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const file = "group λ.txt";
    try tmp.dir.writeFile(io, .{ .sub_path = file, .data = "one\ntwo\nthree\n" ++ script });
    const path = try tmp.dir.realPathFileAlloc(io, file, t.allocator);
    defer t.allocator.free(path);
    var editor = try std.process.spawn(io, .{ .argv = &.{ ".\\acme.exe", "-c1", "-f", "/mnt/font/Fixed/15/font", path } });
    defer if (editor.id) |id| {
        _ = TerminateProcess(id, 1);
        _ = editor.wait(io) catch {};
    };
    const h = try editorWindow(editor.id.?, "acme");
    const y = try acmeBodyY(h, editor.id.?, .top);
    try acmeMouse(h, .execute, (y + (45 << 16)) | 17, (y + (120 << 16)) | 280);
    // The filter finishes asynchronously. Wait for the dirty square
    // before Putall so the write cannot race the edit transaction.
    for (0..200) |_| {
        if (WaitForSingleObject(editor.id.?, 50) == 0) return error.AcmeClosed;
        const dc = GetDC(h) orelse return error.NoDeviceContext;
        defer _ = ReleaseDC(h, dc);
        if (GetPixel(dc, 5, 37) == 0x990000) break;
    } else return error.MissingGroupEdit;
    try acmePutall(h);
    try expectAcmeSave(editor.id.?, tmp.dir, file, "ONE\none\nthrEE\n" ++ script, "mixed Edit");
    var data: [16]u8 = undefined;
    try t.expectEqualStrings("one\n", try tmp.dir.readFile(io, "saved", &data));
    try t.expect(PostMessageW(h, 0x10, 0, 0) != 0);
    try t.expectEqual(0, WaitForSingleObject(editor.id.?, 10000));
    try t.expect((try editor.wait(io)).success());
}

fn verifyClientArea(h: win.HWND, expected: draw.Rectangle) !void {
    const api = struct {
        const Rect = extern struct { left: i32, top: i32, right: i32, bottom: i32 };
        const Point = extern struct { x: i32, y: i32 };
        extern "user32" fn GetClientRect(win.HWND, *Rect) callconv(.winapi) i32;
        extern "user32" fn ClientToScreen(win.HWND, *Point) callconv(.winapi) i32;
    };
    var rect: api.Rect = undefined;
    try t.expect(api.GetClientRect(h, &rect) != 0);
    try t.expectEqual(draw.Dx(expected), rect.right);
    try t.expectEqual(draw.Dy(expected), rect.bottom);
    var origin = api.Point{ .x = 0, .y = 0 };
    try t.expect(api.ClientToScreen(h, &origin) != 0);
    try t.expectEqual(expected.min.x, origin.x);
    try t.expectEqual(expected.min.y, origin.y);
}

test "installed stats uses the requested client origin and size" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const io = t.io;
    std.Io.Dir.cwd().access(io, "stats.exe", .{}) catch return error.SkipZigTest;
    for ([_][]const u8{ "320x240@101,119", "101 119 421 359" }) |spec| {
        var stats = try std.process.spawn(io, .{ .argv = &.{ ".\\stats.exe", "-W", spec } });
        defer stats.kill(io);
        const h = try editorWindow(stats.id.?, "stats");
        try verifyClientArea(h, draw.Rect(101, 119, 421, 359));
        try t.expect(PostMessageW(h, 0x10, 0, 0) != 0);
        try t.expectEqual(0, WaitForSingleObject(stats.id.?, 10000));
        try t.expect((try stats.wait(io)).success());
    }
}

test "installed statusbar defaults to a positioned client and accepts -W" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const io = t.io;
    std.Io.Dir.cwd().access(io, "statusbar.exe", .{}) catch return error.SkipZigTest;
    for ([_]bool{ false, true }) |explicit| {
        const argv: []const []const u8 = if (explicit) &.{ ".\\statusbar.exe", "-W320x80@80,90", "copy" } else &.{ ".\\statusbar.exe", "copy" };
        var bar = try std.process.spawn(io, .{ .argv = argv, .stdin = .pipe });
        defer if (bar.id) |id| {
            _ = TerminateProcess(id, 1);
            _ = bar.wait(io) catch {};
        };
        const h = try editorWindow(bar.id.?, "bar");
        try verifyClientArea(h, if (explicit) draw.Rect(80, 90, 400, 170) else draw.Rect(100, 100, 400, 140));
        try t.expect(PostMessageW(h, 0x10, 0, 0) != 0);
        try t.expectEqual(0, WaitForSingleObject(bar.id.?, 10000));
        try t.expectEqual(1, (try bar.wait(io)).exited);
    }
}
