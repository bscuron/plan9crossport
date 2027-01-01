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
    try d.top();
    try d.moveTo(draw.Pt(-9, 245));
    try t.expectError(error.ServerError, d.request(4, "short"));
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

test "devdraw preserves negative row padding and consumes one compressed transfer" {
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    const exe = if (@import("builtin").os.tag == .windows) "zig-out/bin/9.exe" else "zig-out/bin/9";
    var d = try Display.open(t.io, t.allocator, &.{ exe, "devdraw" }, &env, "16x16", "packed");
    defer d.close();

    var buf: [128]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    const area = draw.Rect(-5, -1, -1, 1);
    const coords = [_]i32{ area.min.x, area.min.y, area.max.x, area.max.y };
    try w.writeAll("b\x01\x00\x00\x00\x00\x00\x00\x00\x00");
    try w.writeInt(u32, draw.GREY8, .little);
    try w.writeByte(0);
    for (coords ++ coords) |v| try w.writeInt(i32, v, .little);
    try w.writeInt(u32, 0, .little);
    try d.writeDraw(w.buffered());

    var image = try mem.Image.init(t.allocator, area, draw.GREY8);
    defer image.deinit();
    _ = try mem.loadmemimage(image, area, "ABCDxEFGHy");
    try d.loadImage(1, image);
    image.fill(0);
    try d.unloadImage(1, image);
    try t.expectEqualStrings("ABCDEFGH", image.data);
    try t.expectEqualStrings("xy", image.padding);

    w.end = 0;
    for ("Yr") |cmd| {
        try w.writeByte(cmd);
        try w.writeInt(u32, 1, .little);
        for (coords) |v| try w.writeInt(i32, v, .little);
        if (cmd == 'Y') try w.writeAll("\x84first\x84again");
    }
    try d.writeDraw(w.buffered());
    try t.expectEqualStrings("firstagain", try d.readDraw(10));

    // The named attachment still owns the packed scanlines after the
    // original wire ID goes away, including the extra byte on each row.
    try d.writeDraw("N\x01\x00\x00\x00\x01\x04tile" ++
        "n\x02\x00\x00\x00\x04tile" ++
        "f\x01\x00\x00\x00");
    try d.unloadImage(2, image);
    try t.expectEqualStrings("firsagai", image.data);
    try t.expectEqualStrings("tn", image.padding);
}

test "devdraw resize notification precedes the new screen attachment" {
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    const exe = if (@import("builtin").os.tag == .windows) "zig-out/bin/9.exe" else "zig-out/bin/9";
    var d = try Display.open(t.io, t.allocator, &.{ exe, "devdraw" }, &env, "32x24", "resize");
    defer d.close();
    try d.writeDraw("J");
    try d.resize(draw.Rect(5, 7, 69, 55));
    const event = try d.mouse();
    try t.expect(event.resized);
    try t.expectEqual(0x10000, event.time);
    try d.writeDraw("f\x00\x00\x00\x00JI");
    const info = try d.readDraw(144);
    try t.expectEqualStrings("         64          48 ", info[72..96]);
}
