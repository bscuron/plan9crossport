const std = @import("std");
const mem = @import("memdraw.zig");
const draw = @import("draw.zig");
const Display = @import("drawclient.zig");
const t = std.testing;
test "devdraw process round trips text and a multi-packet screen" {
    // Never forward test snarf data to a desktop clipboard.
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    const exe = if (@import("builtin").os.tag == .windows) "zig-out/bin/9.exe" else "zig-out/bin/9";
    var d = try Display.open(t.io, t.allocator, &.{ exe, "devdraw" }, &env, "800x600", "integration");
    defer d.close();
    try d.label("new title");
    try d.setCursor(.{ .offset = draw.Pt(-2, -1), .clr = @splat(255), .set = @splat(3) }, null);
    try d.setCursor(null, null);
    try d.writeSnarf("α🚀\n");
    try t.expectEqualStrings("α🚀\n", try d.readSnarf());
    try d.writeDraw("JI");
    const info = try d.readDraw(144);
    try t.expectEqual(@as(usize, 144), info.len);
    var image = try mem.Image.init(t.allocator, draw.Rect(0, 0, 800, 600), draw.XRGB32);
    defer image.deinit();
    for (image.data, 0..) |*p, i| p.* = @truncate(i * 31 + i / 1024);
    const saved = try t.allocator.dupe(u8, image.data);
    defer t.allocator.free(saved);
    try d.loadImage(0, image);
    try d.flush();
    @memset(image.data, 0);
    try d.unloadImage(0, image);
    try t.expectEqualSlices(u8, saved, image.data);
    try t.expectError(error.ServerError, d.writeDraw("?"));
    try d.flush();
}
