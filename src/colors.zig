const std = @import("std");
const d = @import("draw.zig");
const Display = @import("drawclient.zig");

const Grid = struct {
    count: u16,
    columns: i32,

    fn init(depth: u8) Grid {
        const bits = @min(depth, 8);
        return .{ .count = @as(u16, 1) << @intCast(bits), .columns = @as(i32, 1) << @intCast(bits / 2) };
    }

    fn cell(g: Grid, screen: d.Rectangle, index: u8) d.Rectangle {
        var r = d.insetrect(screen, 5);
        r.min.y += 20;
        const pos: i32 = g.count - 1 - index;
        const rows = @divTrunc(g.count, g.columns);
        const x = @mod(pos, g.columns);
        const y = @divTrunc(pos, g.columns);
        return d.insetrect(d.Rect(
            r.min.x + @divTrunc(d.Dx(r) * x, g.columns),
            r.min.y + @divTrunc(d.Dy(r) * y, rows),
            r.min.x + @divTrunc(d.Dx(r) * (x + 1), g.columns),
            r.min.y + @divTrunc(d.Dy(r) * (y + 1), rows),
        ), 1);
    }
};

const dither = [_]u8{ 0, 8, 2, 10, 12, 4, 14, 6, 3, 11, 1, 9, 15, 7, 13, 5 };

fn grey(index: u8, offset: usize) u32 {
    const base = index - index % 17;
    const v = if (dither[offset] > index % 17) base else base +| 17;
    return @as(u32, v) * 0x010101;
}

const Colors = struct {
    ramp: bool = false,
    hex: bool = false,
    previous: ?u8 = null,
    grid: Grid = Grid.init(32),
    tracking: bool = false,

    fn rgb(self: Colors, i: u8) u32 {
        return if (self.ramp) @as(u32, i) * 0x010101 else d.cmap2rgb(i);
    }

    fn label(self: Colors, buf: []u8, index: u8) ![]const u8 {
        const color = self.rgb(index);
        const args = .{ index, color >> 16, (color >> 8) & 255, color & 255, (color << 8) | 255 };
        if (self.hex) return std.fmt.bufPrint(buf, "index {X:>2} r {X:>3} g {X:>3} b {X:>3} 0x{X:0>8}       ", args);
        return std.fmt.bufPrint(buf, "index {d:>3} r {d:>3} g {d:>3} b {d:>3} 0x{X:0>8}        ", args);
    }

    fn mouse(self: *Colors, screen: d.Rectangle, p: d.Point, buttons: u32) bool {
        if (buttons == 0) self.tracking = false;
        if (!self.tracking and buttons != 1) return false;
        self.tracking = true;
        for (0..self.grid.count) |n| {
            const i: u8 = @intCast(n);
            if (self.previous != i and d.ptinrect(p, self.grid.cell(screen, i))) {
                self.previous = i;
                return true;
            }
        }
        return false;
    }

    fn swatch(self: Colors, screen: Display.Image, index: u8) !Display.Image {
        const display = screen.display;
        if (!self.ramp or screen.chan != d.CMAP8)
            return display.allocImage(d.Rect(0, 0, 1, 1), screen.chan, true, (self.rgb(index) << 8) | 255);
        const tile = try display.allocImage(d.Rect(0, 0, 4, 4), screen.chan, true, (grey(index, 0) << 8) | 255);
        const dark = try display.allocImage(d.Rect(0, 0, 1, 1), screen.chan, true, (self.rgb(index - index % 17) << 8) | 255);
        defer dark.free() catch {};
        for (dither, 0..) |threshold, j| {
            if (threshold <= index % 17) continue;
            const x: i32 = @intCast(j % 4);
            const y: i32 = @intCast(j / 4);
            try tile.genDraw(d.Rect(x, y, x + 1, y + 1), dark, d.ZP, null, d.ZP, .SoverD);
        }
        return tile;
    }

    fn redraw(self: Colors, screen: Display.Image, images: []const Display.Image) !void {
        try screen.genDraw(screen.r, try screen.display.constant(true), d.ZP, null, d.ZP, .SoverD);
        for (images, 0..) |image, i| {
            const r = self.grid.cell(screen.r, @intCast(i));
            try screen.genDraw(r, image, d.ZP, null, d.ZP, .SoverD);
        }
        try screen.display.flush();
    }

    fn readout(self: Colors, screen: Display.Image) !void {
        var buf: [100]u8 = undefined;
        const text = try self.label(&buf, self.previous.?);
        const font = screen.display.default_font.?;
        const p = d.addpt(screen.r.min, d.Pt(2, 2));
        const size = try font.measure(.{ .utf8 = text }, Display.TextFont.all);
        try screen.genDraw(d.Rpt(p, d.addpt(p, size)), try screen.display.constant(true), p, null, p, .SoverD);
        _ = try font.string(screen, p, screen.r, text, .{ .image = try screen.display.constant(false) }, null, .SoverD);
        try screen.display.flush();
    }
};

fn usage(name: []const u8) u8 {
    std.debug.print("Usage: {s} [-rx]\n", .{name});
    return 1;
}

pub fn run(io: std.Io, a: std.mem.Allocator, env: *const std.process.Environ.Map, name: []const u8, args: []const [:0]const u8, threaded: bool) !u8 {
    var trace = false;
    var colors = Colors{};
    for (args, 0..) |arg, i| {
        if (i + 1 == args.len and std.mem.eql(u8, arg, "--")) break;
        if (arg.len < 2 or arg[0] != '-') return usage(name);
        for (arg[1..]) |c| switch (c) {
            'D' => if (threaded) {
                trace = true;
            } else return usage(name),
            'r' => colors.ramp = true,
            'x' => colors.hex = true,
            else => return usage(name),
        };
    }
    var child_env = try env.clone(a);
    defer child_env.deinit();
    const os = @import("builtin").os.tag;
    if (!@import("window.zig").enabled(env))
        try child_env.put("PLAN9_DISPLAY", switch (os) {
            .windows => "win32",
            .macos => "cocoa",
            else => "x11",
        });
    const bin = try std.process.executableDirPathAlloc(io, a);
    defer a.free(bin);
    const server = try std.fs.path.join(a, &.{ bin, if (os == .windows) "devdraw.exe" else "devdraw" });
    defer a.free(server);
    var display: Display = undefined;
    var screen = try display.initDraw(io, a, &.{env.get("DEVDRAW") orelse server}, &child_env, .{ .title = "colors", .trace = trace });
    defer display.close();
    colors.grid = Grid.init(d.chantodepth(screen.chan));
    var palette: [256]Display.Image = undefined;
    const images = palette[0..colors.grid.count];
    for (images, 0..) |*image, i| image.* = try colors.swatch(screen.*, @intCast(i));
    try colors.redraw(screen.*, images);
    var menu = Display.Menu{ .items = &.{"exit"} };
    while (true) {
        var m = if (threaded) switch (try display.nextEvent()) {
            .key => continue,
            .mouse => |event| event,
        } else try display.mouse();
        if (m.resized) {
            screen = try display.getWindow(.none);
            try colors.redraw(screen.*, images);
        }
        if (!colors.tracking and m.buttons == 4) {
            if (try menu.hit(3, &m, screen, display.default_font.?, null) != null) return 0;
        } else if (colors.mouse(screen.r, m.xy, m.buttons)) try colors.readout(screen.*);
    }
}

test "colors skips gaps and keeps the last index across resize" {
    const t = std.testing;
    var palette = Colors{ .ramp = true };
    const r = d.Rect(0, 0, 330, 350);
    try t.expect(!palette.mouse(r, d.Pt(5, 25), 1));
    try t.expect(palette.mouse(r, d.Pt(6, 26), 1));
    try t.expectEqual(@as(u8, 255), palette.previous.?);
    try t.expect(!palette.mouse(r, d.Pt(6, 26), 0));
    try t.expect(!palette.mouse(r, d.Pt(6, 26), 1));
    try t.expect(palette.tracking);
    try t.expect(palette.mouse(r, d.Pt(320, 340), 1));
    try t.expectEqual(@as(u8, 0), palette.previous.?);
    var buf: [100]u8 = undefined;
    try t.expectEqualStrings("index  13 r  13 g  13 b  13 0x0D0D0DFF        ", try palette.label(&buf, 13));
    palette.hex = true;
    try t.expectEqualStrings("index  D r   D g   D b   D 0x0D0D0DFF       ", try palette.label(&buf, 13));
}

test "low-depth layouts and CMAP8 grey tile thresholds" {
    const t = std.testing;
    const r = d.Rect(-20, -10, 150, 180);
    try t.expectEqual(d.Rect(-14, 16, 144, 94), Grid.init(1).cell(r, 1));
    try t.expectEqual(d.Rect(106, 136, 144, 174), Grid.init(4).cell(r, 0));
    for (0..256) |i| {
        const index: u8 = @intCast(i);
        var light: usize = 0;
        for (0..16) |j| {
            const v = grey(index, j);
            if (v > (i - i % 17) * 0x010101) light += 1;
        }
        try t.expectEqual(if (i == 255) 0 else @min(16, 1 + i % 17), light);
    }
}

test "colors keeps inspecting through chords until every button is up" {
    const t = std.testing;
    const screen = d.Rect(0, 0, 330, 350);
    var palette = Colors{};
    try t.expect(!palette.mouse(screen, d.Pt(10, 30), 5));
    try t.expect(palette.mouse(screen, d.Pt(10, 30), 1));
    try t.expect(palette.mouse(screen, d.Pt(30, 30), 5));
    try t.expect(palette.mouse(screen, d.Pt(50, 30), 4));
    try t.expect(!palette.mouse(screen, d.Pt(70, 30), 0));
    try t.expect(!palette.tracking);
}
