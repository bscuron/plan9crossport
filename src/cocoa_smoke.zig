// Run on a logged-in macOS desktop with zig test src/cocoa_smoke.zig.
const std = @import("std");
const Cocoa = @import("cocoa.zig");
const draw = @import("draw.zig");
const mem = @import("memdraw.zig");
test "AppKit bitmap presentation, title and close event" {
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;
    const t = std.testing;
    var window: Cocoa = undefined;
    try window.open("Plan 9 display test", 251, 129);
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
    window.requestClose();
    for (0..20) |_| {
        if (try window.waitEvent(50) and (try window.event()) == .close) return;
    }
    return error.NoClose;
}
