// Run on a logged-in macOS desktop with zig test src/cocoa_smoke.zig.
const std = @import("std");
const Cocoa = @import("cocoa.zig");
const draw = @import("draw.zig");
const mem = @import("memdraw.zig");
test "AppKit bitmap presentation, title and close event" {
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;
    const t = std.testing;
    var window: Cocoa = undefined;
    try window.create("Plan 9 display test", 251, 129, true);
    defer window.close();
    var im = try mem.Image.init(t.allocator, draw.Rect(0, 0, 251, 129), draw.XRGB32);
    defer im.deinit();
    im.put(draw.Pt(7, 4), 0xff0000);
    im.put(draw.Pt(8, 124), 0x0000ff);
    try window.present(im);
    try window.verifyPixels(7, 4, &.{ 255, 0, 0 });
    try window.verifyPixels(8, 124, &.{ 0, 0, 255 });
    try window.label("Plan 9 λ");
    try t.expect((try window.event()) == .expose);
    _ = try window.waitEvent(10);
    try window.verifyResize(380, 230);
    var large = try mem.Image.init(t.allocator, draw.Rect(0, 0, 380, 230), draw.XRGB32);
    defer large.deinit();
    large.put(draw.Pt(367, 213), 0x00ff00);
    try window.present(large);
    try window.verifyPixels(367, 213, &.{ 0, 255, 0 });
    window.requestClose();
    for (0..20) |_| {
        if (try window.waitEvent(50) and (try window.event()) == .close) return;
    }
    return error.NoClose;
}
test "round trip a private macOS pasteboard" {
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;
    const t = std.testing;
    const board = try Cocoa.Pasteboard.init(true);
    defer board.deinit();
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(t.allocator);
    for ([_][]const u8{ "hello 🌕\n", "λ", "" }) |text| {
        try board.write(text);
        try board.read(t.allocator, &bytes);
        try t.expectEqualStrings(text, bytes.items);
    }
}

test "positioned stats window uses the requested outer frame and presents the content area" {
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;
    const t = std.testing;
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    var window: @import("macwindow.zig").Window = undefined;
    const size = try window.openCocoaFrame(&env, "stats", 320, 240, draw.Pt(101, 119));
    defer window.close();
    try window.cocoa.verifyFrame(draw.Rect(101, 119, 421, 359));
    try t.expect(size.h < 240);
    var im = try mem.Image.init(t.allocator, draw.Rect(0, 0, size.w, size.h), draw.XRGB32);
    defer im.deinit();
    im.fill(0xffffffff);
    try window.present(im);
}
