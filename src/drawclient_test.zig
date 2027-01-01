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
    try d.bounceMouse(.{ .xy = draw.Pt(-5, 12), .buttons = 4, .time = 123, .resized = false });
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

test "libdraw initdraw selects explicit, environment and built-in fonts" {
    var env = try t.environ.createMap(t.allocator);
    defer env.deinit();
    const server = env.get("P9_TEST_DEVDRAW") orelse return error.SkipZigTest;
    const unicode = "src/font/lucm/unicode.9.font";
    const missing = "src/font/no-such-font";
    {
        try env.put("font", missing);
        var d: Display = undefined;
        const base = try d.initDisplay(t.io, t.allocator, &.{server}, &env, .{ .size = "180x150", .title = "display-only" });
        defer d.close();
        try t.expect(d.default_font == null and d.fonts.first == null and d.window == null);
        try t.expect(d.dpi > 0);
        try t.expectEqual(0, base.id);
        try t.expectEqual(draw.Rect(0, 0, 180, 150), base.r);
        try t.expectEqual(2, d.image_id);
        for ([_]bool{ true, false }, 1..) |white, id| {
            const im = try d.constant(white);
            try t.expectEqual(id, im.id);
            try t.expectEqual(draw.GREY1, im.chan);
            try t.expect(im.repl);
        }
        const window = try d.getWindow(.backup);
        try t.expectEqual(3, window.id);
        try t.expect(base == &d.base_image.?);
        try t.expectEqual(base.r, window.r);
    }
    const Case = struct { setting: ?[]const u8 = null, name: ?[]const u8 = null, height: i32 };
    for ([_]Case{
        .{ .height = 15 },
        .{ .setting = unicode, .height = 17 },
        .{ .setting = missing, .name = "*default*", .height = 15 },
        .{ .setting = missing, .height = 0 },
        .{ .setting = unicode, .name = "", .height = 0 },
    }) |case| {
        if (case.setting) |setting| try env.put("font", setting) else {
            _ = env.swapRemove("font");
        }
        var d: Display = undefined;
        const setup = Display.Setup{ .size = "180x150", .title = "initdraw-check", .font = case.name };
        if (case.height == 0) {
            try t.expectError(error.FileNotFound, d.initDraw(t.io, t.allocator, &.{server}, &env, setup));
            continue;
        }
        const screen = try d.initDraw(t.io, t.allocator, &.{server}, &env, setup);
        defer d.close();
        try t.expectEqual(3, screen.id);
        const f = d.default_font.?;
        try t.expectEqual(draw.Pt(18, case.height), try f.measure(.{ .utf8 = "AA" }, 2));
        const first: @TypeOf(f.pair.?) = @fieldParentPtr("node", d.fonts.first.?);
        try t.expect(first != f.pair.?);
        try t.expect(first.node.next == &f.pair.?.node);
        try t.expect(f.pair.?.node.prev == &first.node);
        try t.expect(d.fonts.last == &f.pair.?.node);
        try t.expectEqualStrings("*default*", first.spec);
        try t.expect(first.active.cache == null);
        try t.expectEqual(15, first.active.font.height);
        first.active.loadHiDpi();
        try t.expectEqual(30, first.active.font.height);
        try t.expectEqual(case.height, f.font.height);
        try t.expect(screen == try d.getWindow(.backup));
        try t.expect(f == d.default_font.?);
        try t.expect(d.fonts.first == &first.node);
        try t.expectEqual(15, first.active.font.height);
        f.deinit();
        try t.expect(d.default_font == null);
        try t.expect(d.fonts.last == &first.node);
    }
}

test "libdraw named attachment, public screen, stacking and window origins" {
    // Opt in to X11 only for private fixtures. Keep clipboard tests headless.
    var env = try t.environ.createMap(t.allocator);
    defer env.deinit();
    var empty = std.process.Environ.Map.init(t.allocator);
    defer empty.deinit();
    const exe = if (@import("builtin").os.tag == .windows) "zig-out/bin/9.exe" else "zig-out/bin/9";
    var d = if (env.get("P9_TEST_DEVDRAW")) |server|
        try Display.open(t.io, t.allocator, &.{server}, &env, "180x150", "layers")
    else
        try Display.open(t.io, t.allocator, &.{ exe, "devdraw" }, &empty, "180x150", "layers");
    defer d.close();
    const screen = try d.screenImage();
    try t.expectEqual(draw.Rect(0, 0, 180, 150), screen.r);
    const tile = try d.allocImage(draw.Rect(-3, 2, -2, 3), screen.chan, true, 0xffffffff);
    try t.expectError(error.NameTooLong, tile.nameImage(&@as([256]u8, @splat(97)), true));
    const name = "tile λ";
    try tile.nameImage(name, true);
    const shared = try d.namedImage(name);
    try t.expect(shared.repl);
    try t.expectEqual(tile.r, shared.r);
    try t.expectEqual(tile.clipr, shared.clipr);
    try t.expectEqual(tile.chan, shared.chan);
    try tile.free();
    const stack = try d.allocScreen(screen, shared, true);
    const second = try d.publicScreen(stack.id, screen.chan);
    try stack.free();
    const black = try second.allocWindow(draw.Rect(0, 0, 90, 90), .backup, 0x000000ff);
    var white = try second.allocWindow(draw.Rect(10, 10, 80, 80), .backup, 0xffffffff);
    var pixels = try mem.Image.init(t.allocator, draw.Rect(20, 20, 21, 21), screen.chan);
    defer pixels.deinit();
    try d.unloadImage(0, pixels);
    const light = pixels.pixel(draw.Pt(20, 20));
    try d.stackWindows(&.{white}, false);
    try d.unloadImage(0, pixels);
    const dark = pixels.pixel(draw.Pt(20, 20));
    try t.expect(light != dark);
    try d.stackWindows(&.{white}, true);
    try d.unloadImage(0, pixels);
    try t.expectEqual(light, pixels.pixel(draw.Pt(20, 20)));
    try white.origin(draw.Pt(-10, 5), draw.Pt(60, 60));
    try t.expectEqual(draw.Rect(-10, 5, 60, 75), white.r);
    try t.expectEqual(white.r, white.clipr);
    try d.unloadImage(0, pixels);
    try t.expectEqual(dark, pixels.pixel(draw.Pt(20, 20)));
    // A window image cannot serve as a font cache.
    var bad_font = [_]u8{ 'i', 0, 0, 0, 0, 1, 0, 0, 0, 1 };
    std.mem.writeInt(u32, bad_font[1..5], white.id, .little);
    try t.expectError(error.ServerError, d.writeDraw(&bad_font));
    try white.free();
    try black.free();
    try second.free();
    try shared.free();
    const owner = try d.allocImage(screen.r, draw.GREY8, false, 0);
    try owner.nameImage("other", true);
    try owner.nameImage("other", false);
    try t.expectError(error.ServerError, d.namedImage("other"));
    try owner.free();
    const target = try d.allocImage(draw.Rect(0, 0, 8, 4), draw.GREY8, false, 0x000000ff);
    const sub = draw.Rect(2, 1, 6, 3);
    const blocks = "          2           5 \x83abcd" ++ "          3           5 \x83efgh";
    try t.expectError(error.BadRectangle, target.cloadImage(screen.r, blocks));
    try t.expectError(error.InvalidBlock, target.cloadImage(sub, "          1           5 abcde"));
    try t.expectError(error.InvalidBlock, target.cloadImage(sub, blocks[0 .. blocks.len - 1]));
    try t.expectEqual(blocks.len, try target.cloadImage(sub, blocks ++ "next"));
    var rows = try mem.Image.init(t.allocator, target.r, target.chan);
    defer rows.deinit();
    try d.unloadImage(target.id, rows);
    var want: [32]u8 = @splat(0);
    @memcpy(want[10..14], "abcd");
    @memcpy(want[18..22], "efgh");
    try t.expectEqualSlices(u8, &want, rows.data);
    try target.free();
    try checkOutline(&d);
    try checkPrimitives(&d);
    try screen.free();
    try checkCurves(&d, env.get("P9_TEST_CURVES"), env.get("P9_TEST_FONT"));
    try checkText(&d);
    try checkImageFiles(&d);
    for ([_]u32{ draw.XRGB32, draw.GREY8, draw.RGB24 }) |chan| {
        const mix = try d.allocImageMix(chan, 0x000000ff, 0xffffffff);
        try t.expect(mix.repl);
        var sample = try mem.Image.init(t.allocator, mix.r, chan);
        defer sample.deinit();
        try d.unloadImage(mix.id, sample);
        if (chan == draw.GREY8) {
            try t.expectEqual(draw.Rect(0, 0, 2, 2), mix.r);
            try t.expectEqualSlices(u8, &.{ 0, 255, 255, 255 }, sample.data);
        } else {
            try t.expectEqual(draw.Rect(0, 0, 1, 1), mix.r);
            try t.expectEqual(@as(u32, 0xc0c0c0ff), sample.rgba(draw.ZP));
        }
        try mix.free();
    }
    try checkFontDpi(&d);
    if (env.get("P9_TEST_VIRTUAL_FONT")) |path| {
        const mixed = try d.openFontAt("src", path);
        defer mixed.deinit();
        try t.expectEqual(draw.Pt(23, 24), try mixed.measure(.{ .utf8 = "AB" }, 2));
        try t.expectEqual(draw.GREY8, mixed.cache.?.image.chan);
        const cache_id = mixed.cache.?.image.id;
        const fallback = try d.openFont("*default*");
        defer fallback.deinit();
        d.default_font = fallback;
        try t.expectEqual(draw.Pt(32, 24), try mixed.measure(.{ .utf8 = "ACA" }, 3));
        try t.expectEqual(draw.Pt(9, 24), try mixed.measure(.{ .utf8 = "C" }, 1));
        try t.expectEqual(draw.Pt(9, 24), try mixed.measure(.{ .utf8 = "D" }, 1));
        try t.expectEqual(draw.Pt(14, 24), try mixed.measure(.{ .utf8 = "A" }, 1));
        try t.expectEqual(cache_id, mixed.cache.?.image.id);
    }
    if (env.get("P9_TEST_FONT")) |spec| {
        try checkRawReads(&d);
        if (env.get("P9_TEST_CURVES")) |reference| try checkPackedFiles(&d, reference);
        try checkPackedTransfer(&d);
        try checkScaledMetrics(&d, spec);
        try checkSharedAscent(&d);
        try checkEditedSubfont(&d);
        try checkLoadChar(&d);
        try checkManualCache(&d);
        try checkDirectSubfonts(&d);
        try checkSubfontPaths(&d, spec);
        try checkNamedSubfonts(&d, env.get("P9_TEST_CURVES"));
        try checkDefaultSubfonts(&d);
        try checkDisplayFormats(&d, spec);
    }
}

fn checkRawReads(d: *Display) !void {
    const Case = struct { width: usize, height: usize, bytes: usize, consumed: usize, err: ?anyerror };
    for ([_]Case{
        .{ .width = 65469, .height = 2, .bytes = 130938, .consumed = 0, .err = error.InvalidStride },
        .{ .width = 65437, .height = 2, .bytes = 130874, .consumed = 65437, .err = error.InvalidStride },
        .{ .width = 65436, .height = 2, .bytes = 130873, .consumed = 130872, .err = null },
        .{ .width = 1000, .height = 66, .bytes = 65999, .consumed = 65999, .err = error.EndOfStream },
    }) |case| {
        const data = try d.a.alloc(u8, 60 + case.bytes);
        defer d.a.free(data);
        _ = try std.fmt.bufPrint(data, "         k8           0           0 {d:>11} {d:>11} ", .{ case.width, case.height });
        @memset(data[60..], 0);
        var input = std.Io.Reader.fixed(data);
        const id = d.image_id;
        if (case.err) |err| try t.expectError(err, d.readImage(&input)) else {
            const im = try d.readImage(&input);
            try im.free();
        }
        try t.expectEqual(60 + case.consumed, input.seek);
        try t.expectEqual(id + 1, d.image_id);
    }
    var packed_input = std.Io.Reader.fixed("         k1          -3           0           6           1 \x00\x00");
    const im = try d.readImage(&packed_input);
    defer im.free() catch {};
    var row: [2]u8 = undefined;
    try t.expectEqual(2, try im.unloadImage(im.r, &row));
    try t.expectEqualSlices(u8, &.{ 248, 3 }, &row);
}

fn checkPackedFiles(d: *Display, reference: []const u8) !void {
    const file = try std.fmt.allocPrint(d.a, "{s}.packed", .{reference});
    defer d.a.free(file);
    const expected = try std.Io.Dir.cwd().readFileAlloc(d.io, file, d.a, .limited(1 << 20));
    defer d.a.free(expected);
    var dump = std.Io.Writer.Allocating.init(d.a);
    defer dump.deinit();
    for ([_]u32{ draw.GREY1, draw.GREY2, draw.GREY4 }) |chan| {
        for ([_]draw.Rectangle{ draw.Rect(-3, -1, 5, 3), draw.Rect(-15, 1, -11, 5) }) |r| {
            const im = try d.allocImage(r, chan, false, 0xffffffff);
            defer im.free() catch {};
            try im.writeImage(&dump.writer);
        }
    }
    try t.expectEqualSlices(u8, expected, dump.written());
}

fn checkPackedTransfer(d: *Display) !void {
    const im = try d.allocImage(draw.Rect(-8, -1, 8, 1), draw.GREY1, false, 0xffffffff);
    defer im.free() catch {};
    const r = draw.Rect(-3, -1, 6, 1);
    const src = [_]u8{ 0, 0, 1, 128, 33 };
    var dst = [_]u8{ 1, 2, 3, 4, 5 };
    try t.expectError(error.EndOfStream, im.loadImage(r, src[0..3]));
    try t.expectError(error.EndOfStream, im.unloadImage(r, dst[0..3]));
    try t.expectError(error.BadRectangle, im.loadImage(draw.Rect(-9, 0, 0, 1), &src));
    try t.expectError(error.BadRectangle, im.unloadImage(draw.Rect(0, 0, 9, 1), &dst));
    try t.expectEqual(0, try im.loadImage(draw.Rect(0, 0, 8, 0), &src));
    try t.expectEqual(0, try im.unloadImage(draw.Rect(0, 0, 8, 0), &dst));
    try t.expectEqual(4, try im.loadImage(r, &src));
    try t.expectEqual(4, try im.unloadImage(r, &dst));
    try t.expectEqualSlices(u8, &.{ 248, 3, 249, 131, 5 }, &dst);

    const n = 997 * 75;
    const large = try d.allocImage(draw.Rect(2, 3, 999, 78), draw.GREY8, false, 0x000000ff);
    defer large.free() catch {};
    const input = try d.a.alloc(u8, n + 1);
    defer d.a.free(input);
    const output = try d.a.alloc(u8, n + 1);
    defer d.a.free(output);
    for (input, 0..) |*p, i| p.* = @truncate(i * 17 + i / 997);
    output[n] = 99;
    try t.expectEqual(n, try large.loadImage(large.r, input));
    try t.expectEqual(n, try large.unloadImage(large.r, output));
    try t.expectEqual(99, output[n]);
    try t.expectEqualSlices(u8, input[0..n], output[0..n]);
}

fn checkScaledMetrics(d: *Display, spec: []const u8) !void {
    const descriptor = "8 6\n65 67 wrap\n";
    const scaled = try std.fmt.allocPrint(d.a, "2*{s}", .{spec});
    defer d.a.free(scaled);
    var f = try d.buildFont(descriptor, scaled);
    defer f.deinit();
    const dst = try d.allocImage(draw.Rect(0, 0, 16, 6), draw.GREY8, false, 0xffffffff);
    defer dst.free() catch {};
    try t.expectEqual(262, (try f.string(dst, draw.Pt(4, 0), dst.r, "ABC", .{ .image = try d.constant(false) }, null, .SoverD)).x);
    var row = try mem.Image.init(d.a, draw.Rect(0, 0, 16, 1), draw.GREY8);
    defer row.deinit();
    try d.unloadImage(dst.id, row);
    for (row.data, 0..) |value, i| try t.expectEqual(@as(u8, if (i == 2 or i == 3 or i == 10 or i == 11) 0 else 255), value);
    const key = (try Display.subfontName(d.io, d.a, "wrap", scaled, 8)).?;
    defer d.a.free(key);
    var sf = (try d.lookupSubfont(key)).?;
    defer sf.deinit();
    try t.expectEqual(4, sf.table[5]);
    try t.expectEqual(0, sf.table[11]);
    try t.expectEqual(254, sf.table[17]);
    try t.expectEqual(-2, @as(i8, @bitCast(sf.table[4])));
    try t.expectEqual(2, sf.table[16]);
}

fn checkSharedAscent(d: *Display) !void {
    const descriptor = "12 5\n65 66 65 4x6.0000\n";
    const key = "2*src/font/fixed/4x6.0000";
    var sf = try d.getSubfont(key);
    defer sf.deinit();
    var f = try d.buildFont(descriptor, "2*src/font/fixed/probe.font");
    defer f.deinit();
    try t.expectEqual(8, sf.ascent);
    const before = sf.table['A' * 6 ..][0..6].*;
    const end = sf.table[sf.count() * 6 + 3];
    try sf.bits.genDraw(sf.bits.r, try d.constant(true), draw.ZP, null, draw.ZP, .SoverD);
    try sf.bits.genDraw(draw.Rect(0, 0, 8, 3), try d.constant(false), draw.ZP, null, draw.ZP, .SoverD);
    try t.expectEqual(8, (try f.measure(.{ .utf8 = "A" }, 1)).x);
    var ref = (try d.lookupSubfont(key)).?;
    defer ref.deinit();
    try t.expectEqual(sf.bits.id, ref.bits.id);
    try t.expectEqual(5, ref.ascent);
    try t.expectEqual(5, sf.currentAscent());
    try t.expectEqual(before[2] -| 3, ref.table['A' * 6 + 2]);
    try t.expectEqual(before[3] - 3, ref.table['A' * 6 + 3]);
    try t.expectEqual(end, ref.table[ref.count() * 6 + 3]);
    var pixels = try mem.Image.init(d.a, draw.Rect(0, 0, 8, 12), draw.GREY1);
    defer pixels.deinit();
    try d.unloadImage(ref.bits.id, pixels);
    for (0..12) |i| try t.expectEqual(@as(u32, if (i < 9) 1 else 0), pixels.pixel(draw.Pt(0, @intCast(i))));
}

fn checkEditedSubfont(d: *Display) !void {
    const descriptor = "12 10\n65 67 65 4x6.0000\n";
    var f = try d.buildFont(descriptor, "2*src/font/fixed/probe.font");
    defer f.deinit();
    try t.expectEqual(8, (try f.measure(.{ .utf8 = "A" }, 1)).x);
    var sf = (try d.lookupSubfont("2*src/font/fixed/4x6.0000")).?;
    const black = try d.constant(false);
    try sf.bits.genDraw(sf.bits.r, black, draw.ZP, null, draw.ZP, .SoverD);
    sf.table['A' * 6 + 5] = 3;
    sf.table['B' * 6 + 5] = 5;
    sf.table['C' * 6 + 5] = 0;
    sf.deinit();
    const dst = try d.allocImage(draw.Rect(0, 0, 16, 12), draw.GREY8, false, 0xffffffff);
    defer dst.free() catch {};
    try t.expectEqual(13, (try f.string(dst, draw.ZP, dst.r, "ABC", .{ .image = black }, null, .SoverD)).x);
    var pixels = try mem.Image.init(d.a, dst.r, dst.chan);
    defer pixels.deinit();
    try d.unloadImage(dst.id, pixels);
    var ink: usize = 0;
    for (pixels.data, 0..) |p, i| {
        if (i % 16 < 8) {
            ink += @intFromBool(p != 255);
        } else try t.expectEqual(255, p);
    }
    try t.expect(ink != 0);
}

fn checkLoadChar(d: *Display) !void {
    const descriptor = "15 13\n65 65 65 4x6.0000\n66 66 66 8x13.0000\n";
    var f = try d.buildFont(descriptor, "src/font/fixed/probe.font");
    defer f.deinit();
    try t.expectError(error.BadCharacter, f.loadChar('A', 65535, false));
    try t.expect(try f.loadChar('Z', 13, false) == .missing);
    const name = (try f.loadChar('A', 13, false)).retry.?;
    try t.expectEqualStrings("src/font/fixed/4x6.0000", name);
    var sf = try d.getSubfont(name);
    try t.expect((try f.loadChar('A', 13, true)).retry == null);
    try t.expect(f.cache == null);
    sf.deinit();
    try t.expect(try f.loadChar('A', 13, false) == .loaded);
    try t.expectEqual('A', f.entries[13].rune);
    try t.expectEqual(4, f.cache.?.widths[13]);
    try t.expectEqual(0, f.entries[13].age);
    const saved = f.cache.?.image.id;
    sf = try d.getSubfont("src/font/fixed/8x13.0000");
    try t.expect((try f.loadChar('B', 2, true)).retry == null);
    try t.expectEqual(saved, f.cache.?.image.id);
    try t.expectEqual(4, f.cache.?.widths[13]);
    sf.deinit();
    try t.expect(try f.loadChar('B', 2, false) == .loaded);
    try t.expectEqual('B', f.entries[2].rune);
    try t.expectEqual(8, f.cache.?.widths[2]);
    try t.expectEqual(0, f.cache.?.widths[13]);
    try t.expect(try f.loadChar('A', 13, true) == .loaded);
    try t.expectEqual(4, f.cache.?.widths[13]);
    try t.expectEqual(8, f.cache.?.widths[2]);
}

fn checkManualCache(d: *Display) !void {
    const descriptor = "30 26\n65 65 65 4x6.0000\n233 233 66 8x13.0000\n";
    var f = try d.buildFont(descriptor, "002*src/font/fixed/test.font");
    defer f.deinit();
    var text = Display.TextFont.Text{ .utf8 = "AAé" };
    var slots: [3]u16 = undefined;
    var batch = try f.cacheChars(&text, &slots);
    try t.expectEqual(0, batch.count);
    try t.expectEqual(0, batch.width);
    try t.expectEqualStrings("AAé", text.utf8);
    try t.expectEqualStrings("2*src/font/fixed/4x6.0000", batch.subfont.?);
    try t.expect(try d.lookupSubfont(batch.subfont.?) == null);
    var sf = try d.getSubfont(batch.subfont.?);
    batch = try f.cacheChars(&text, &slots);
    sf.deinit();
    try t.expectEqual(2, batch.count);
    try t.expectEqual(16, batch.width);
    try t.expectEqual(slots[0], slots[1]);
    try t.expectEqualStrings("é", text.utf8);
    try t.expectEqualStrings("2*src/font/fixed/8x13.0000", batch.subfont.?);
    f.ageFont();
    sf = try d.getSubfont(batch.subfont.?);
    batch = try f.cacheChars(&text, &slots);
    sf.deinit();
    try t.expectEqual(1, batch.count);
    try t.expectEqual(16, batch.width);
    try t.expect(batch.subfont == null and text.utf8.len == 0);
    f.ageFont();
    text = .{ .runes = &.{ 233, 65, 0 } };
    batch = try f.cacheChars(&text, slots[0..1]);
    try t.expectEqual(1, batch.count);
    try t.expectEqual(16, batch.width);
    try t.expect(batch.subfont == null);
    try t.expectEqualSlices(u21, &.{ 65, 0 }, text.runes);
    f.age = 65535;
    f.ageFont();
    try t.expectEqual(16385, f.age);
    try t.expectEqual(1, f.entries[slots[0]].age);
}

fn checkDirectSubfonts(d: *Display) !void {
    const key = "002*src/font/fixed/4x6.0000";
    var first = try d.getSubfont(key);
    var second = try d.getSubfont(key);
    var ref = (try d.lookupSubfont(key)).?;
    try t.expectEqual(first.bits.id, ref.bits.id);
    try t.expect(first.bits.id != second.bits.id);
    try t.expectEqualStrings(key, first.name.?);
    try t.expectEqual(12, first.height);
    try t.expectEqual(8, first.stringSize("A").x);
    try t.expect(try d.lookupSubfont("2*src/font/fixed/4x6.0000") == null);
    first.deinit();
    ref.deinit();
    try t.expect(try d.lookupSubfont(key) == null);
    try t.expectEqual(8, second.stringSize("B").x);
    second.deinit();
    first = try d.getSubfont("*default*");
    second = try d.getSubfont("*default*");
    try t.expect(first.bits.id != second.bits.id);
    second.deinit();
    ref = (try d.lookupSubfont("*default*")).?;
    try t.expectEqual(first.bits.id, ref.bits.id);
    try t.expectEqual(15, ref.height);
    try t.expectEqual(9, ref.stringSize("A").x);
    ref.deinit();
    first.deinit();
}

fn checkSubfontPaths(d: *Display, spec: []const u8) !void {
    const scaled = try std.fmt.allocPrint(d.a, "002*{s}", .{spec});
    defer d.a.free(scaled);
    const dir = std.fs.path.dirname(spec).?;
    for ([_]i32{ -1, 0, 1, 3, 4, 7, 16 }, [_][]const u8{ "", "", ".0", ".1", ".2", ".2", ".3" }) |depth, suffix| {
        const name = (try Display.subfontName(d.io, d.a, "choices", scaled, depth)).?;
        defer d.a.free(name);
        const want = try std.fmt.allocPrint(d.a, "2*{s}/choices{s}", .{ dir, suffix });
        defer d.a.free(want);
        try t.expectEqualStrings(want, name);
    }
    const builtin = (try Display.subfontName(d.io, d.a, "*default*", scaled, 1)).?;
    defer d.a.free(builtin);
    try t.expectEqualStrings("2**default*", builtin);
    const service = (try Display.subfontName(d.io, d.a, "/mnt/font/fixture/12/x0000", scaled, 8)).?;
    defer d.a.free(service);
    try t.expectEqualStrings("2*/mnt/font/fixture/12/x0000", service);
    const relative = (try Display.subfontName(d.io, d.a, "src/font/lucm/latin1.9", "1*face", 8)).?;
    defer d.a.free(relative);
    try t.expectEqualStrings("./src/font/lucm/latin1.9", relative);
    try t.expect(try Display.subfontName(d.io, d.a, "no-such-file", scaled, 8) == null);
}

fn checkNamedSubfonts(d: *Display, reference: ?[]const u8) !void {
    const key = "src/font/lucm/latin1.9";
    var input = std.Io.Reader.fixed(@embedFile("font/fixed/4x6.0000"));
    var first = try d.readNamedSubfont(key, &input, null);
    var duplicate = std.Io.Reader.fixed(@embedFile("font/fixed/8x13.0000"));
    var second = try d.readNamedSubfont(key, &duplicate, null);
    var ref = (try d.lookupSubfont(key)).?;
    try t.expectEqual(first.bits.id, ref.bits.id);
    try t.expect(first.bits.id != second.bits.id);
    first.deinit();
    var built = try d.buildFont("15 13\n65 66 65 latin1.9\n", "src/font/lucm/test.font");
    try t.expectEqual(4, (try built.measure(.{ .utf8 = "A" }, 1)).x);
    try d.installSubfont("alias", &second);
    d.uninstallSubfont(ref);
    ref.deinit();
    ref = (try d.lookupSubfont("alias")).?;
    try t.expectEqual(second.bits.id, ref.bits.id);
    try t.expect(try d.lookupSubfont(key) == null);
    try t.expectEqual(4, (try built.measure(.{ .utf8 = "B" }, 1)).x);
    built.deinit();
    d.uninstallSubfont(second);
    try t.expect(try d.lookupSubfont("alias") == null);
    try d.installSubfont("last", &ref);
    second.deinit();
    ref.deinit();
    try t.expect(try d.lookupSubfont("last") == null);

    const regular = try d.openFont("src/font/lucm/latin1.9.font");
    try t.expectEqual(9, (try regular.measure(.{ .utf8 = "A" }, 1)).x);
    var retained = (try d.lookupSubfont(key)).?;
    regular.deinit();
    try t.expectEqual(9, retained.stringSize("A").x);
    const twice = "2*" ++ key;
    try d.installSubfont(twice, &retained);
    const installed = try d.openFont(twice ++ ".font");
    try t.expectEqual(9, (try installed.measure(.{ .utf8 = "A" }, 1)).x);
    installed.deinit();
    retained.deinit();

    const scaled = try d.openFont("02*" ++ key ++ ".font");
    try t.expectEqual(18, (try scaled.measure(.{ .utf8 = "A" }, 1)).x);
    try t.expect(try d.lookupSubfont(key) == null);
    try t.expect(try d.lookupSubfont("02*" ++ key) == null);
    var large = (try d.lookupSubfont(twice)).?;
    defer large.deinit();
    scaled.deinit();
    try t.expectEqual(26, large.ascent);
    try t.expectEqual(draw.Pt(18, 30), large.stringSize("A"));
    if (reference) |path| {
        const file = try std.fmt.allocPrint(t.allocator, "{s}.scaled", .{path});
        defer t.allocator.free(file);
        const expected = try std.Io.Dir.cwd().readFileAlloc(t.io, file, t.allocator, .limited(1 << 20));
        defer t.allocator.free(expected);
        var dump = std.Io.Writer.Allocating.init(t.allocator);
        defer dump.deinit();
        try large.writeMetrics(&dump.writer);
        var pixels = try mem.Image.init(t.allocator, large.bits.r, large.bits.chan);
        defer pixels.deinit();
        try d.unloadImage(large.bits.id, pixels);
        try dump.writer.writeAll(pixels.data);
        try t.expectEqualSlices(u8, expected, dump.written());
    }
}

fn checkDefaultSubfonts(d: *Display) !void {
    for ([_][]const u8{ "*default*", "02**default*" }, [_][]const u8{ "*default*", "2**default*" }, [_]i32{ 1, 2 }) |spec, key, scale| {
        const fallback = try d.openFont(spec);
        try t.expect(try d.lookupSubfont(key) == null);
        try t.expectEqual(draw.Pt(9 * scale, 15 * scale), try fallback.measure(.{ .utf8 = "A" }, 1));
        var retained = (try d.lookupSubfont(key)) orelse return error.MissingDefault;
        fallback.deinit();
        try t.expectEqual(draw.Pt(9 * scale, 15 * scale), retained.stringSize("A"));
        retained.deinit();
        try t.expect(try d.lookupSubfont(key) == null);

        var input = std.Io.Reader.fixed(@embedFile("font/fixed/4x6.0000"));
        var override = try d.readNamedSubfont(key, &input, null);
        const replacement = try d.openFont(spec);
        defer replacement.deinit();
        try t.expectEqual(draw.Pt(4, 15 * scale), try replacement.measure(.{ .utf8 = "A" }, 1));
        override.deinit();
        try t.expectEqual(4, (try replacement.measure(.{ .utf8 = "B" }, 1)).x);
    }
}

fn checkDisplayFormats(d: *Display, spec: []const u8) !void {
    const Font = @import("font.zig").Font;
    for ([_]u8{ 0, 1, 2, 4, 8, 32 }, [_]i32{ 4, 5, 6, 7, 8, 8 }) |limit, width| {
        var local = try Font.openLocal(t.io, t.allocator, spec);
        defer local.deinit();
        local.subfont_depth = limit;
        try t.expectEqual(width, try local.runeWidth('A'));
        try t.expectEqual(9, try local.runeWidth('B'));
        for ("CCDG") |rune| {
            try t.expect(try local.glyphExact(rune) == null);
            try t.expectEqual(9, try local.runeWidth(rune));
        }
        try t.expectEqual(0, try local.runeWidth('E'));
        try t.expectEqual(width, try local.runeWidth('F'));
    }
    const f = try d.openFont(spec);
    defer f.deinit();
    try t.expectEqual(draw.Pt(17, 20), try f.measure(.{ .utf8 = "AB" }, 2));
    try t.expectEqual(draw.Pt(52, 20), try f.measure(.{ .utf8 = "CCDEFGH" }, 7));
    var path: [std.fs.max_path_bytes]u8 = undefined;
    const aged = try d.openFont(try std.fmt.bufPrint(&path, "{s}.depth", .{spec}));
    defer aged.deinit();
    aged.age = 9999;
    const ranges = aged.font.ranges;
    try t.expectEqual(3, (try aged.measure(.{ .utf8 = "D" }, 1)).x);
    try t.expectEqual(3, (try aged.measure(.{ .utf8 = "I" }, 1)).x);
    try t.expect(ranges[3].shared != null and ranges[3].shared == ranges[8].shared);
    const cached = aged.cache.?.image.id;
    aged.age = 65535;
    try t.expectEqual(3, (try aged.measure(.{ .utf8 = "D" }, 1)).x);
    try t.expectEqual(16385, aged.age);
    try t.expect(ranges[3].sub == null and ranges[8].sub != null);
    try t.expectEqual(2501, ranges[8].age);
    aged.age = 65535;
    try t.expectEqual(6, (try aged.measure(.{ .utf8 = "DI" }, 2)).x);
    try t.expect(ranges[3].sub == null and ranges[8].sub == null);
    try t.expectEqual(cached, aged.cache.?.image.id);

    const name = try std.fmt.bufPrint(&path, "{s}.many", .{spec});
    for ([_]u16{ 10002, 10001 }, [_]usize{ 2, 6 }) |age, capacity| {
        const probe = try d.openFont(name);
        defer probe.deinit();
        try t.expectEqual(6, (try probe.measure(.{ .utf8 = "AB" }, 2)).x);
        try t.expectEqual(2, probe.font.subfonts.len);
        probe.age = age;
        try t.expectEqual(3, (try probe.measure(.{ .utf8 = "C" }, 1)).x);
        try t.expectEqual(capacity, probe.font.subfonts.len);
        try t.expectEqual(@as(u21, if (capacity == 2) 'C' else 'A'), probe.font.subfonts[0].?.low);
    }
    const many = try d.openFont(name);
    defer many.deinit();
    for (0..55) |i| {
        const text = [_]u8{@intCast('A' + i)};
        try t.expectEqual(3, (try many.measure(.{ .utf8 = &text }, 1)).x);
    }
    try t.expectEqual(54, many.font.subfonts.len);
    try t.expectEqual('A' + 54, many.font.subfonts[0].?.low);
    try t.expect(many.font.ranges[0].sub == null);

    const base = try d.allocImage(draw.Rect(0, 0, 8, 8), draw.GREY8, false, 0x000000ff);
    const stack = try d.allocScreen(base, try d.constant(false), false);
    try t.expectError(error.ServerError, stack.allocWindow(base.r, .backup, 0xffffffff));
    try stack.free();
    try base.free();
}

fn checkFontDpi(d: *Display) !void {
    const spec = "src/font/lucm/latin1.9.font";
    d.dpi = 198;
    const f = try d.openFontAt("src", spec);
    defer f.deinit();
    const text = Display.TextFont.Text{ .utf8 = "AA" };
    try t.expectEqual(draw.Pt(18, 15), try f.measure(text, 2));
    const scaled = try d.openFontAt("src", "2*" ++ spec);
    defer scaled.deinit();
    try t.expectEqual(draw.Pt(36, 30), try scaled.measure(text, 2));
    const scaled_id = scaled.cache.?.image.id;
    scaled.loadHiDpi();
    try t.expectEqual(30, scaled.font.height);
    try t.expectEqual(scaled_id, scaled.cache.?.image.id);

    try t.expectError(error.BadFont, scaled.swapFont());
    try t.expectError(error.BadFont, f.swapFont());
    const low_id = f.cache.?.image.id;
    f.ageFont();
    f.ageFont();
    const low_age = f.age;
    const low_subs = f.font.subfonts.ptr;
    const registration = d.fonts.first;
    f.loadHiDpi();
    try t.expectEqual(draw.Pt(36, 30), try f.measure(text, 2));
    const high_id = f.cache.?.image.id;
    try t.expect(high_id != low_id);
    const high_age = f.age;
    const high_subs = f.font.subfonts.ptr;
    try f.swapFont();
    try t.expectEqual(low_id, f.cache.?.image.id);
    try t.expectEqual(low_age, f.age);
    try t.expectEqual(low_subs, f.font.subfonts.ptr);
    try t.expectEqual(registration, d.fonts.first);
    try t.expectEqual(draw.Pt(18, 15), try f.measure(text, 2));
    try f.swapFont();
    try t.expectEqual(high_id, f.cache.?.image.id);
    try t.expectEqual(high_age, f.age);
    try t.expectEqual(high_subs, f.font.subfonts.ptr);
    try t.expectEqual(registration, d.fonts.first);
    try t.expectEqual(draw.Pt(36, 30), try f.measure(text, 2));

    d.dpi = 199;
    const tail = d.fonts.last;
    try t.expectError(error.BadFont, d.buildFont("30 26", "invalid.font"));
    var descriptor = "30 26\n65 65 65 latin1.9\n66 66 66 *default*\n".*;
    var name = "2*src/font/lucm/memory.font".*;
    var built = try d.buildFont(&descriptor, &name);
    defer built.deinit();
    @memset(&descriptor, '!');
    @memset(&name, '!');
    try t.expect(d.fonts.last == tail);
    try t.expectError(error.BadFont, built.swapFont());
    try t.expectEqual(26, built.font.ascent);
    try t.expectEqual(draw.Pt(36, 30), try built.measure(.{ .utf8 = "AB" }, 2));
    const built_id = built.cache.?.image.id;
    const unit = try d.openFontAt("src", "1*" ++ spec);
    defer unit.deinit();
    try t.expectEqual(15, unit.font.height);
    const explicit = try d.openFontAt("src", "2**default*,3**default*");
    defer explicit.deinit();
    try t.expectEqual(45, explicit.font.height);
    const named = try d.openFontAt("src", spec ++ ",src/font/lucm/unicode.9.font");
    defer named.deinit();
    try t.expectEqual(17, named.font.height);
    const missing = try d.openFontAt("src", spec ++ ",src/font/no-such-font");
    try t.expectEqual(15, missing.font.height);
    missing.deinit();
    const doubled = try d.openFont(spec);
    try t.expectEqual(draw.Pt(36, 30), try doubled.measure(text, 2));

    // Reattachment gets the server's normal DPI and switches all open
    // fonts back in place. Each face retains its own cache image.
    _ = try d.getWindow(.backup);
    try t.expectEqual(15, named.font.height);
    try t.expectEqual(15, doubled.font.height);
    try t.expectEqual(built_id, built.cache.?.image.id);
    try t.expectEqual(draw.Pt(36, 30), try built.measure(.{ .utf8 = "AB" }, 2));
    try t.expectEqual(low_id, f.cache.?.image.id);
    try t.expectEqual(draw.Pt(18, 15), try f.measure(text, 2));
    f.loadHiDpi();
    try t.expectEqual(high_id, f.cache.?.image.id);
    try t.expectEqual(draw.Pt(36, 30), try f.measure(text, 2));
    // Leave doubled open to exercise display shutdown.
}

fn checkOutline(d: *Display) !void {
    const r = draw.Rect(0, 0, 24, 24);
    const dst = try d.allocImage(r, draw.RGB24, false, 0x000000ff);
    defer dst.free() catch {};
    var outline = Display.Outline{ .dst = dst };
    defer outline.deinit();
    var pixels = try mem.Image.init(t.allocator, r, dst.chan);
    defer pixels.deinit();
    const mark = draw.Rect(10, 10, 12, 12);
    for ([_]draw.Rectangle{ draw.Rect(-2, -2, 22, 22), draw.Rect(3, 4, 3, 4) }) |rect| {
        try outline.show(rect);
        try t.expectError(error.OutlineVisible, outline.show(rect));
        try d.unloadImage(dst.id, pixels);
        const outer = draw.Rect(rect.min.x, rect.min.y, @max(rect.min.x + 8, rect.max.x), @max(rect.min.y + 8, rect.max.y));
        const inner = draw.insetrect(outer, 4);
        for (0..24) |y| for (0..24) |x| {
            const p = draw.Pt(@intCast(x), @intCast(y));
            const border = draw.ptinrect(p, outer) and !draw.ptinrect(p, inner);
            try t.expectEqual(@as(u32, if (border) 0xff0000ff else 0x000000ff), pixels.rgba(p));
        };
        // A concurrent update under an edge is restored, but a change
        // inside the first sweep is independent of the four saved strips.
        try dst.genDraw(mark, try d.constant(true), draw.ZP, null, draw.ZP, .S);
        try outline.restore();
        try d.unloadImage(dst.id, pixels);
        for (0..24) |y| for (0..24) |x| {
            const p = draw.Pt(@intCast(x), @intCast(y));
            const border = draw.ptinrect(p, outer) and !draw.ptinrect(p, inner);
            try t.expectEqual(@as(u32, if (draw.ptinrect(p, mark) and !border) 0xffffffff else 0x000000ff), pixels.rgba(p));
        };
        try dst.genDraw(r, try d.constant(false), draw.ZP, null, draw.ZP, .S);
    }
}

fn checkPrimitives(d: *Display) !void {
    const pt = draw.Pt;
    const r = draw.Rect(-12, -10, 120, 92);
    var dst = try d.allocImage(r, draw.GREY8, false, 0xffffffff);
    const ink = try d.allocImage(draw.Rect(0, 0, 1, 1), draw.GREY8, true, 0x000000ff);
    var brush = try mem.Image.init(t.allocator, ink.r, ink.chan);
    defer brush.deinit();
    brush.repl = true;
    brush.clipr = ink.clipr;
    brush.fill(0x000000ff);
    var expected = try mem.Image.init(t.allocator, r, dst.chan);
    defer expected.deinit();
    expected.fill(0xffffffff);
    var pixels = try mem.Image.init(t.allocator, r, dst.chan);
    defer pixels.deinit();

    const area = draw.Rect(-9, -7, 12, 4);
    const z = draw.ZP;
    try dst.genDraw(area, null, z, null, z, .S);
    try mem.memimagedraw(expected, area, brush, z, null, z, .S);
    const style = Display.Image.Stroke{ .start = 1, .end = 1, .radius = 2 };
    try dst.line(pt(-6, 9), pt(33, 20), style, ink, z, .SoverD);
    try mem.memline(expected, pt(-6, 9), pt(33, 20), 1, 1, 2, brush, z, .SoverD);
    try dst.ellipse(pt(55, 10), pt(12, 9), 1, null, ink, z, .SoverD);
    try mem.memellipse(expected, pt(55, 10), 12, 9, 1, brush, z, .SoverD);
    try dst.ellipse(pt(95, 10), pt(16, 13), null, .{ .start = 30, .sweep = 200 }, ink, z, .SoverD);
    try mem.memarc(expected, pt(95, 10), 16, 13, -1, brush, z, 30, 200, .SoverD);
    const triangle = [_]draw.Point{ pt(103, 31), pt(-7, 34), pt(17, 54) };
    try dst.poly(&triangle, .{ .fill = -1 }, ink, z, .SoverD);
    try mem.memfillpoly(expected, &triangle, -1, brush, z, .SoverD);
    const path = [_]draw.Point{ pt(105, 65), pt(41, 82), pt(104, 85) };
    try dst.poly(&path, .{ .stroke = style }, ink, z, .SoverD);
    try mem.mempoly(expected, &path, 1, 1, 2, brush, z, .SoverD);
    try d.unloadImage(dst.id, pixels);
    try t.expectEqualSlices(u8, expected.data, pixels.data);

    var tile = try d.allocImage(draw.Rect(0, 0, 4, 2), draw.GREY8, false, 0);
    var pattern = try mem.Image.init(t.allocator, tile.r, tile.chan);
    defer pattern.deinit();
    for (pattern.data, 0..) |*v, i| v.* = @intCast(i + 1);
    try d.loadImage(tile.id, pattern);
    try tile.replClipr(true, draw.Rect(-100, -100, 100, 100));
    try t.expect(tile.repl);
    const clip = draw.Rect(3, 1, 25, 19);
    try dst.replClipr(false, clip);
    try t.expectEqual(clip, dst.clipr);
    const frame = draw.Rect(5, 4, 23, 17);
    for ([_]i32{ -3, 2 }) |width| {
        try dst.border(frame, width, tile, pt(1, 0), .S);
        try d.unloadImage(dst.id, pixels);
        const outer = draw.insetrect(frame, @min(0, width));
        const inner = draw.insetrect(frame, @max(0, width));
        for (0..21) |y| for (0..28) |x| {
            const p = pt(@intCast(x), @intCast(y));
            if (draw.ptinrect(p, clip) and draw.ptinrect(p, outer) and !draw.ptinrect(p, inner)) {
                const sample = pt(@mod(p.x - 4, 4), @mod(p.y - 4, 2));
                try t.expectEqual(pattern.pixel(sample), pixels.pixel(p));
            } else if (!draw.ptinrect(p, clip)) try t.expectEqual(expected.pixel(p), pixels.pixel(p));
        };
    }
    try tile.free();
    try ink.free();
    try dst.free();
}

fn checkText(d: *Display) !void {
    var font = try @import("font.zig").Font.embedded(t.io, t.allocator, @embedFile("font/lucm/latin1.9"));
    defer font.deinit();
    const a = (try font.glyph('A')).?;
    const g = (try font.glyph('g')).?;
    const bits = try d.allocImage(a.image.r, a.image.chan, false, 0);
    try d.loadImage(bits.id, a.image);
    var cache = try d.allocFontCache(257, 16, @intCast(font.height), @intCast(font.ascent), a.image.chan);
    defer cache.deinit();
    for ([_]@TypeOf(a){ a, g }, [_]u16{ 0, 256 }) |glyph, index| {
        try cache.load(index, bits, glyph.rect, glyph.baseline, @intCast(glyph.bearing), @intCast(glyph.advance));
    }
    try bits.free();
    const r = draw.Rect(0, 0, 104 * a.advance, 2 * font.height);
    const dst = try d.allocImage(r, draw.GREY8, false, 0xffffffff);
    const ink = try d.allocImage(draw.Rect(0, 0, 1, 1), draw.GREY8, true, 0x000000ff);
    const bg = try d.allocImage(draw.Rect(0, 0, 1, 1), draw.GREY8, true, 0x888888ff);
    var expected = try mem.Image.init(t.allocator, r, dst.chan);
    defer expected.deinit();
    expected.fill(0xffffffff);
    const clip = draw.Rect(3, 1, r.max.x, r.max.y - 1);
    const run = [_]u16{ 0, 256 };
    const fg = Display.FontCache.Paint{ .image = ink };
    const end = try cache.text(dst, draw.ZP, clip, &run, fg, null, .SoverD);
    try t.expectEqual(draw.Pt(a.advance + g.advance, 0), end);
    a.render(expected, draw.ZP, clip, 0x000000ff);
    g.render(expected, draw.Pt(a.advance, 0), clip, 0x000000ff);
    const start = draw.Pt(1, font.height);
    const long: [101]u16 = @splat(0);
    const next = try cache.text(dst, start, clip, &long, fg, .{ .image = bg }, .SoverD);
    try t.expectEqual(draw.Pt(1 + 101 * a.advance, font.height), next);
    var y = start.y;
    while (y < clip.max.y) : (y += 1) {
        var x = clip.min.x;
        while (x < next.x) : (x += 1) expected.put(draw.Pt(x, y), 0x88);
    }
    for (0..long.len) |i| a.render(expected, draw.Pt(1 + @as(i32, @intCast(i)) * a.advance, start.y), clip, 0x000000ff);
    var actual = try mem.Image.init(t.allocator, r, dst.chan);
    defer actual.deinit();
    try d.unloadImage(dst.id, actual);
    try t.expectEqualSlices(u8, expected.data, actual.data);
    var remote = Display.TextFont{ .display = d, .font = &font };
    defer remote.deinit();
    const word = "Ag é Ag";
    const runes = [_]u21{ 'A', 'g', ' ', 'é', ' ', 'A', 'g', 0, 'x' };
    const before = remote.age;
    try t.expectEqual(draw.Pt(0, font.height), try remote.measure(.{ .utf8 = word }, 0));
    try t.expectEqual(before, remote.age);
    try t.expect(remote.cache == null);
    const prefix = draw.Pt(try font.stringWidth("Ag é"), font.height);
    try t.expectEqual(prefix, try remote.measure(.{ .utf8 = word }, 4));
    try t.expectEqual(prefix, try remote.measure(.{ .runes = &runes }, 4));
    try t.expectEqual(draw.Pt(try font.stringWidth(word), font.height), try remote.measure(.{ .runes = &runes }, Display.TextFont.all));
    const age = remote.age;
    try t.expectEqual(draw.Pt(129 * a.advance, font.height), try remote.measure(.{ .utf8 = &@as([130]u8, @splat('A')) }, 129));
    try t.expectEqual(age + 3, remote.age);
    try t.expectEqual(draw.ZP, try remote.stringN(dst, draw.ZP, clip, .{ .runes = &runes }, 0, fg, null, .SoverD));
    const last = try remote.string(dst, draw.ZP, clip, word ++ "\x00ignored", fg, null, .SoverD);
    try t.expectEqual(draw.Pt(try font.stringWidth(word), 0), last);
    var pen = draw.ZP;
    for ([_]u21{ 'A', 'g', ' ', 'é', ' ', 'A', 'g' }) |code| {
        const glyph = (try font.glyph(code)).?;
        glyph.render(expected, pen, clip, 0x000000ff);
        pen.x += glyph.advance;
    }
    try d.unloadImage(dst.id, actual);
    try t.expectEqualSlices(u8, expected.data, actual.data);
    // Six runes in the same initial bucket force a flush and cache
    // growth. The embedded font substitutes glyph zero for missing runes.
    const collisions = "AÁāŁƁǁ";
    const finish = try remote.string(dst, draw.ZP, clip, collisions, fg, null, .SoverD);
    try t.expectEqual(try font.stringWidth(collisions), finish.x);
    try t.expect(remote.capacity > 64);
    remote.age = 65535;
    _ = try remote.string(dst, draw.ZP, clip, "A", fg, null, .SoverD);
    try t.expectEqual(@as(u16, 16385), remote.age);
    try dst.free();
    try ink.free();
    try bg.free();
}

test "input multiplexing keeps device errors and resize replies across tag wrap" {
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    const exe = if (@import("builtin").os.tag == .windows) "zig-out/bin/9.exe" else "zig-out/bin/9";
    var d = try Display.open(t.io, t.allocator, &.{ exe, "devdraw" }, &env, "32x24", "tag wrap");
    defer d.close();
    try d.writeDraw("J");
    try d.watch(.mouse);
    try d.watch(.mouse);
    // Headless devdraw has no keyboard. Its error belongs to the key
    // reader even if a drawing request consumes the reply first.
    try d.watch(.key);
    for (0..255) |_| try d.flush();
    try d.resize(draw.Rect(0, 0, 48, 32));
    try d.flush();
    try t.expect((try d.mouse()).resized);
    try t.expectError(error.ServerError, d.key());
    try d.watch(.key);
    try d.resize(draw.Rect(0, 0, 50, 34));
    try t.expectError(error.ServerError, d.nextEvent());
    const event = try d.nextEvent();
    try t.expect(event == .mouse and event.mouse.resized);
}

test "input multiplexing on isolated X11" {
    var env = try t.environ.createMap(t.allocator);
    defer env.deinit();
    const server = env.get("P9_TEST_INPUT_SERVER") orelse return error.SkipZigTest;
    var d = try Display.open(t.io, t.allocator, &.{server}, &env, "180x150", "multiplex");
    defer d.close();
    const screen = try d.getWindow(.none);
    const old_id = screen.id;
    try t.expectEqual(draw.Rect(0, 0, 180, 150), screen.r);
    try t.expectEqual(@as(i32, 100), d.dpi);
    try d.top();
    try d.bounceMouse(.{ .xy = draw.Pt(-5, 12), .buttons = 4, .time = 123, .resized = false });
    try d.watch(.mouse);
    try d.watch(.key);
    try d.resize(draw.Rect(0, 0, 200, 180));
    for (0..255) |_| try d.flush();
    try t.expect((try d.mouse()).resized);
    try d.watch(.mouse);
    try std.Io.File.stdout().writeStreamingAll(t.io, "ready\n");
    const e = try d.nextEvent();
    try t.expect(e == .key);
    try t.expectEqual(@as(u32, '🚀'), e.key);
    try d.resize(draw.Rect(0, 0, 210, 190));
    try d.flush();
    try t.expectEqual(@as(u32, 'z'), try d.key());
    try t.expect((try d.mouse()).resized);
    try t.expect(screen == try d.getWindow(.backup));
    try t.expect(old_id != screen.id);
    try t.expectEqual(draw.Rect(0, 0, 210, 190), screen.r);
    try t.expect(screen == try d.getWindow(.backup));
    try screen.genDraw(screen.r, null, draw.ZP, null, draw.ZP, .S);
    try d.flush();
    var current = Display.Mouse{ .xy = draw.ZP, .buttons = 0, .time = 0, .resized = false };
    try std.Io.File.stdout().writeStreamingAll(t.io, "sweep\n");
    try t.expectEqual(draw.Rect(20, 30, 146, 118), try screen.getRect(3, &current));
    try t.expectEqual(@as(u32, 0), current.buttons);
    try std.Io.File.stdout().writeStreamingAll(t.io, "cancel\n");
    try t.expectEqual(draw.ZR, try screen.getRect(3, &current));
    try t.expectEqual(@as(u32, 0), current.buttons);
    var pixels = try mem.Image.init(t.allocator, screen.r, screen.chan);
    defer pixels.deinit();
    try d.unloadImage(0, pixels);
    const black = pixels.pixel(draw.ZP);
    for (0..@intCast(draw.Dy(screen.r))) |y| for (0..@intCast(draw.Dx(screen.r))) |x| {
        try t.expectEqual(black, pixels.pixel(draw.Pt(@intCast(x), @intCast(y))));
    };
}

fn checkPackedHeaders(d: *Display) !void {
    const bits = try d.allocImage(draw.Rect(0, 0, 8, 8), draw.GREY1, false, 0x000000ff);
    var data: [36 + 9 * 6]u8 = @splat(0);
    _ = try std.fmt.bufPrint(&data, "{s:>11} {s:>11} {s:>11} ", .{ "010tail", "0x10ftail", "0377tail" });
    data[36 + 8 * 6] = 8;
    for ([_]usize{ 35, data.len - 1 }) |len| {
        var short = std.Io.Reader.fixed(data[0..len]);
        try t.expectError(error.EndOfStream, d.readSubfont(&short, bits));
    }
    var in = std.Io.Reader.fixed(&data);
    var sf = try d.readSubfont(&in, bits);
    defer sf.deinit();
    try t.expectEqual(bits.id, sf.bits.id);
    try t.expectEqual(8, sf.count());
    try t.expectEqual(15, sf.height);
    try t.expectEqual(-1, sf.ascent);
    try t.expectEqual(8, sf.table[8 * 6]);
}

fn checkImageFiles(d: *Display) !void {
    try checkPackedHeaders(d);
    try d.setDebug(1);
    try d.setDebug(0);
    const saved = d.dpi;
    defer d.dpi = saved;
    try t.expectEqual(5, Display.scaleSize(null, 5));
    for ([_]i32{ 100, 133, 200, 266 }, [_]i32{ 5, 5, 8, 10 }, [_]i32{ -5, -5, -7, -9 }) |dpi, positive, negative| {
        d.dpi = dpi;
        try t.expectEqual(positive, Display.scaleSize(d, 5));
        try t.expectEqual(negative, Display.scaleSize(d, -5));
    }

    // Both compressed entry points must preserve the following stream.
    const old = "          0           0         -10          32          -8 " ++
        "         -9           4 \x80A\x00\x00" ++
        "         -8           4 \x80Z\x00\x00";
    var stream = std.Io.Reader.fixed(old ++ "compressed\n" ++ old ++ "more");
    for (0..2) |i| {
        const im = if (i == 0) try d.creadImage(&stream) else try d.readImage(&stream);
        var back = try mem.Image.init(t.allocator, im.r, im.chan);
        defer back.deinit();
        try d.unloadImage(im.id, back);
        try t.expectEqualSlices(u8, "\xbe\xbe\xbe\xbe\xa5\xa5\xa5\xa5", back.data);
        try im.free();
    }
    try t.expectEqualStrings("more", try stream.take(4));
    var short_block = std.Io.Reader.fixed(old[0 .. old.len - 1]);
    try t.expectError(error.EndOfStream, d.creadImage(&short_block));

    const file = @embedFile("font/lucm/latin1.9");
    var input = std.Io.Reader.fixed(file);
    var sub = try d.readSubfont(&input, null);
    defer sub.deinit();
    try t.expectEqual(file.len, input.seek);
    var output = std.Io.Writer.Allocating.init(t.allocator);
    defer output.deinit();
    try sub.bits.writeImage(&output.writer);
    try sub.writeMetrics(&output.writer);
    var copy = std.Io.Reader.fixed(output.written());
    const bits = try d.readImage(&copy);
    var short = std.Io.Reader.fixed("short header");
    try t.expectError(error.EndOfStream, d.readSubfont(&short, bits));
    var second = try d.readSubfont(&copy, bits);
    defer second.deinit();
    try t.expectEqual(sub.height, second.height);
    try t.expectEqual(sub.ascent, second.ascent);
    try t.expectEqualSlices(u8, sub.table, second.table);
    try t.expectEqual(output.written().len, copy.seek);
    var cache = try d.allocFontCache(2, 16, @intCast(second.height), @intCast(second.ascent), bits.chan);
    defer cache.deinit();
    try second.cacheGlyph(cache, 0, 'A');
    try second.cacheGlyph(cache, 1, second.count() - 1);
    try t.expectError(error.BadCharacter, second.cacheGlyph(cache, 1, second.count()));
    try t.expectEqual(@as(u8, 9), cache.widths[0]);
    var original = try @import("font.zig").Subfont.load(t.allocator, file);
    defer original.bits.deinit();
    var actual = try mem.Image.init(t.allocator, bits.r, bits.chan);
    defer actual.deinit();
    try d.unloadImage(bits.id, actual);
    try t.expectEqualSlices(u8, original.bits.data, actual.data);

    // Direct strings skip absent runes and stop at NUL. Compare the server
    // mask blits with the local renderer, including the accented glyph.
    var font = try @import("font.zig").Font.embedded(t.io, t.allocator, file);
    defer font.deinit();
    const sample = "A🚀é\x00Z";
    const start = draw.Pt(2, 1);
    const canvas = try d.allocImage(draw.Rect(0, 0, 24, sub.height + 2), draw.GREY8, false, 0x000000ff);
    defer canvas.free() catch {};
    var expected = try mem.Image.init(t.allocator, canvas.r, canvas.chan);
    defer expected.deinit();
    @memset(expected.data, 0);
    var end = start;
    for ([_]u21{ 'A', 'é' }) |rune| {
        const glyph = (try font.glyphExact(rune)).?;
        glyph.render(expected, end, canvas.r, 0xffffffff);
        end.x += glyph.advance;
    }
    try t.expectEqual(draw.Pt(end.x - start.x, sub.height), sub.stringSize(sample));
    try t.expectEqual(end, try sub.string(canvas, start, try d.constant(true), sample));
    var rendered = try mem.Image.init(t.allocator, canvas.r, canvas.chan);
    defer rendered.deinit();
    try d.unloadImage(canvas.id, rendered);
    try t.expectEqualSlices(u8, expected.data, rendered.data);

    // The upload limit is larger than the readback limit. Cross
    // both packet boundaries without splitting a row.
    const rect = draw.Rect(0, 0, 8000, 10);
    var image = try mem.Image.init(t.allocator, rect, draw.GREY8);
    defer image.deinit();
    for (image.data, 0..) |*v, i| v.* = @truncate(i + i / 8000);
    const wide = try d.allocImage(draw.Rect(0, 0, 8001, 10), image.chan, false, 0);
    try d.loadImage(wide.id, image);
    var readback = try mem.Image.init(t.allocator, rect, image.chan);
    defer readback.deinit();
    try d.unloadImage(wide.id, readback);
    try t.expectEqualSlices(u8, image.data, readback.data);
    var oversized = try mem.Image.init(t.allocator, wide.r, wide.chan);
    defer oversized.deinit();
    try t.expectError(error.InvalidStride, d.unloadImage(wide.id, oversized));
    try wide.free();

    // Old depth zero uses inverted monochrome pixels.
    var legacy = std.Io.Reader.fixed("          0           0          -1           8           1 \x00\x55next");
    const mono = try d.readImage(&legacy);
    try t.expectEqual(draw.GREY1, mono.chan);
    try t.expectEqualStrings("next", try legacy.take(4));
    var rows = try mem.Image.init(t.allocator, mono.r, mono.chan);
    defer rows.deinit();
    try d.unloadImage(mono.id, rows);
    try t.expectEqualSlices(u8, &.{ 0xff, 0xaa }, rows.data);
    try mono.free();
}

fn checkCurves(d: *Display, reference: ?[]const u8, font_spec: ?[]const u8) !void {
    const pt = draw.Pt;
    const dst = try d.allocImage(draw.Rect(0, 0, 112, 64), draw.GREY8, false, 0xffffffff);
    const ink = try d.allocImage(draw.Rect(0, 0, 4, 2), draw.GREY8, true, 0x000000ff);
    var tile = try mem.Image.init(t.allocator, ink.r, ink.chan);
    defer tile.deinit();
    for (tile.data, 0..) |*v, i| v.* = @intCast(i * 33);
    try d.loadImage(ink.id, tile);
    try dst.bezier(.{ pt(2, 25), pt(20, -22), pt(23, 42), pt(51, 3) }, .{ .stroke = .{ .start = 1, .end = 1, .radius = 1 } }, ink, pt(3, 0), .S);
    try dst.bezier(.{ pt(62, 24), pt(69, -5), pt(106, 0), pt(108, 26) }, .{ .fill = -1 }, ink, draw.ZP, .SoverD);
    try dst.bezspline(&.{ pt(-7, 37), pt(20, 58), pt(38, 29), pt(56, 55) }, .{ .stroke = .{ .start = 1, .end = 1, .radius = 2 } }, ink, draw.ZP, .SoverD);
    try dst.bezspline(&.{ pt(72, 34), pt(102, 39), pt(100, 60), pt(62, 54), pt(72, 34) }, .{ .fill = 1 }, ink, pt(1, 1), .S);
    // A tiled foreground exposes any difference in the source origin
    // between glyphs, even when the glyph masks themselves are correct.
    var input = std.Io.Reader.fixed(@embedFile("font/lucm/latin1.9"));
    var sub = try d.readSubfont(&input, null);
    var transferred = false;
    defer if (!transferred) sub.deinit();
    const text = "A🚀éj";
    try t.expectEqual(pt(27, sub.height), sub.stringSize(text));
    try t.expectEqual(pt(67, 18), try sub.string(dst, pt(40, 18), ink, text));
    try t.expectError(error.BadSubfont, sub.mkFont(std.math.maxInt(u21)));
    var font = try sub.mkFont(0x100);
    transferred = true;
    defer font.deinit();
    const runes = [_]u21{ 0x1e9, 0x141, 0x167, 0x15a, 0 };
    const fg = Display.FontCache.Paint{ .image = try d.constant(false) };
    try t.expectEqual(pt(27, 15), try font.measure(.{ .runes = &runes }, 3));
    try t.expectEqual(pt(18, 15), try font.measure(.{ .utf8 = "ǩŁŧŚ" }, 2));
    font.age = 65535;
    try t.expectEqual(pt(9, 15), try font.measure(.{ .utf8 = "AŁ" }, 2));
    try t.expectEqual(16385, font.age);
    try t.expectEqual(pt(9, 15), try font.measure(.{ .utf8 = "Ś" }, 1));
    try t.expectEqual(pt(30, 29), try font.stringN(dst, pt(3, 29), dst.r, .{ .runes = &runes }, 3, fg, .{ .image = ink, .point = pt(1, 1) }, .SoverD));
    try t.expectEqual(pt(92, 28), try font.stringN(dst, pt(74, 28), dst.r, .{ .utf8 = "ǩŁŧŚ" }, 2, fg, null, .SoverD));
    const bitmap = try d.openFontAt("src", "src/font/lucm/latin1.9.font");
    defer bitmap.deinit();
    bitmap.loadHiDpi();
    _ = try bitmap.string(dst, pt(76, 33), dst.r, "Wg", .{ .image = ink }, null, .SoverD);
    _ = try d.getWindow(.backup);
    _ = try bitmap.string(dst, pt(2, 45), dst.r, "Wg", .{ .image = ink }, null, .SoverD);
    if (font_spec) |spec| {
        const overlap = try d.openFont(spec);
        defer overlap.deinit();
        try t.expectEqual(pt(77, 1), try overlap.string(dst, pt(25, 1), dst.r, "CCDEFGH", fg, null, .SoverD));
        var path: [std.fs.max_path_bytes]u8 = undefined;
        const raised = try d.openFont(try std.fmt.bufPrint(&path, "{s}.top", .{spec}));
        defer raised.deinit();
        const lowered = try d.openFont(try std.fmt.bufPrint(&path, "{s}.bottom", .{spec}));
        defer lowered.deinit();
        const tile_ink = Display.FontCache.Paint{ .image = ink };
        try t.expectEqual(pt(39, 18), try raised.string(dst, pt(3, 18), dst.r, "'Agj", tile_ink, null, .SoverD));
        try t.expectEqual(pt(110, 14), try lowered.string(dst, pt(74, 14), dst.r, "'Agj", tile_ink, null, .SoverD));
        raised.loadHiDpi();
        try t.expectEqual(pt(75, 40), try raised.string(dst, pt(3, 40), dst.r, "'Agj", tile_ink, null, .SoverD));
        const name = try std.fmt.bufPrint(&path, "{s}.depth", .{spec});
        const observer = try d.openFont(name);
        defer observer.deinit();
        try t.expectEqual(pt(6, 4), try observer.measure(.{ .utf8 = "AD" }, 2));
        const mixed = try d.openFont(name);
        const runs = [_][]const u8{ "AAA", "ABA", "ACA", "ADA", "DBA", "AEA", "AEA", "AFA", "AGA" };
        for (runs, [_]u8{ 1, 2, 4, 8, 8, 8, 8, 8, 8 }, 0..) |run, depth, i| {
            const y = 1 + 4 * @as(i32, @intCast(i));
            try t.expectEqual(pt(107, y), try mixed.string(dst, pt(98, y), dst.r, run, tile_ink, null, .SoverD));
            try t.expectEqual(depth, draw.chantodepth(mixed.cache.?.image.chan));
            try t.expectEqual(3, mixed.cache.?.cell);
        }
        const peer = try d.openFont(name);
        try t.expectEqual(pt(3, 4), try peer.measure(.{ .utf8 = "E" }, 1));
        _ = try mixed.string(dst, pt(98, 37), dst.r, "AHA", tile_ink, null, .SoverD);
        _ = try mixed.string(dst, pt(98, 41), dst.r, "AIA", tile_ink, null, .SoverD);
        _ = try mixed.string(dst, pt(98, 45), dst.r, "AJA", tile_ink, null, .SoverD);
        try t.expectEqual(pt(3, 4), try peer.measure(.{ .utf8 = "J" }, 1));
        peer.deinit();
        _ = try mixed.string(dst, pt(98, 49), dst.r, "AKA", tile_ink, null, .SoverD);
        mixed.deinit();
        _ = try observer.string(dst, pt(98, 53), dst.r, "AJA", tile_ink, null, .SoverD);
        const measured = try d.openFont(name);
        try t.expectEqual(pt(3, 4), try measured.measure(.{ .utf8 = "E" }, 1));
        measured.deinit();
        _ = try observer.string(dst, pt(98, 57), dst.r, "AEA", tile_ink, null, .SoverD);
        const fallback = try d.openFont("*default*");
        defer fallback.deinit();
        d.default_font = fallback;
        const secondary = try d.openFont(try std.fmt.bufPrint(&path, "{s}.bad", .{spec}));
        defer secondary.deinit();
        const broken = Display.TextFont.Text{ .runes = &.{ 'B', 'C', 0 } };
        try t.expectEqual(pt(21, 4), try secondary.measure(.{ .utf8 = "ABC" }, 3));
        try t.expectEqual(pt(12, 4), try secondary.measure(.{ .utf8 = "ABC" }, 2));
        try t.expectEqual(pt(18, 4), try secondary.measure(broken, 2));
        try t.expectEqual(pt(3, 4), try secondary.measure(.{ .utf8 = "C" }, 1));
        try t.expectEqual(pt(70, 19), try secondary.string(dst, pt(49, 19), dst.r, "ABC", tile_ink, .{ .image = ink, .point = pt(1, 0) }, .SoverD));
        try t.expectEqual(pt(68, 40), try secondary.stringN(dst, pt(50, 40), dst.r, broken, 2, tile_ink, null, .SoverD));
        {
            const chan = d.window.?.image.chan;
            defer d.window.?.image.chan = chan;
            d.window.?.image.chan = draw.GREY1;
            try t.expectEqual(pt(9, 4), try secondary.measure(.{ .utf8 = "B" }, 1));
            try t.expectEqual(pt(3, 4), try secondary.measure(.{ .utf8 = "D" }, 1));
        }
        d.default_font = secondary;
        try t.expectEqual(pt(23, 30), try secondary.string(dst, pt(20, 30), dst.r, "ABC", tile_ink, null, .SoverD));
    }
    var pixels = try mem.Image.init(t.allocator, dst.r, dst.chan);
    defer pixels.deinit();
    try d.unloadImage(dst.id, pixels);
    if (reference) |path| {
        const expected = try std.Io.Dir.cwd().readFileAlloc(t.io, path, t.allocator, .limited(8192));
        defer t.allocator.free(expected);
        try t.expectEqualSlices(u8, expected, pixels.data);
    }
    try ink.free();
    try dst.free();
}

test "libdraw popup on isolated X11" {
    var env = try t.environ.createMap(t.allocator);
    defer env.deinit();
    const server = env.get("P9_TEST_MENU_SERVER") orelse return error.SkipZigTest;
    var d: Display = undefined;
    _ = try d.initDraw(t.io, t.allocator, &.{server}, &env, .{ .size = "210x190", .title = "menu", .font = "*default*" });
    defer d.close();
    const screen = try d.getWindow(.backup);
    try d.top();
    try screen.genDraw(screen.r, null, draw.ZP, null, draw.ZP, .S);
    try d.flush();
    const font = d.default_font.?;
    var menu = Display.Menu{ .items = &.{ "alpha", "beta", "gamma" }, .last = 1 };
    var labels: [30][5]u8 = undefined;
    var entries: [30][]const u8 = undefined;
    for (&entries, 0..) |*entry, i| entry.* = try std.fmt.bufPrint(&labels[i], "row{d:0>2}", .{i});
    const out = std.Io.File.stdout();
    try out.writeStreamingAll(t.io, "ready\n");
    if (env.contains("visibleclicks")) {
        const base = try d.allocImage(draw.Rect(0, 0, 8, 8), screen.chan, false, 0x000000ff);
        const stack = try d.allocScreen(base, try d.constant(false), false);
        var w = try stack.allocWindow(draw.Rect(0, 0, 4, 4), .backup, 0xffffffff);
        for ([_]u32{ 1, 3, 7, 6, 4, 0, 1, 0, 1 }) |buttons| {
            while ((try d.mouse()).buttons != buttons) {}
            switch (buttons) {
                3 => try w.origin(draw.ZP, draw.Pt(2, 2)),
                7 => try d.moveTo(draw.Pt(145, 100)),
                6 => try w.free(),
                4 => try stack.free(),
                else => try d.flush(),
            }
            try out.writeStreamingAll(t.io, "done\n");
        }
        return;
    }
    for (0..3) |i| {
        if (i == 2) menu = .{ .items = &entries, .last = 15 };
        var current = try d.mouse();
        while (current.buttons != 4) current = try d.mouse();
        const result = try menu.hit(3, &current, screen, font, if (i == 1) d.window.?.stack else null);
        var line: [48]u8 = undefined;
        try out.writeStreamingAll(t.io, try std.fmt.bufPrint(&line, "{d} {d}\n", .{ if (result) |r| @as(i32, @intCast(r)) else -1, menu.last }));
    }
}
