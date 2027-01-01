const std = @import("std");
const d = @import("draw.zig");
const mem = @import("memdraw.zig");
const Font = @import("font.zig").Font;

fn cell(screen: d.Rectangle, index: u8) d.Rectangle {
    var r = d.insetrect(screen, 5);
    r.min.y += 20;
    const x: i32 = 15 - index % 16;
    const y: i32 = 15 - index / 16;
    return d.insetrect(d.Rect(
        r.min.x + @divTrunc(d.Dx(r) * x, 16),
        r.min.y + @divTrunc(d.Dy(r) * y, 16),
        r.min.x + @divTrunc(d.Dx(r) * (x + 1), 16),
        r.min.y + @divTrunc(d.Dy(r) * (y + 1), 16),
    ), 1);
}

const Colors = struct {
    ramp: bool = false,
    hex: bool = false,
    previous: ?u8 = null,
    visible: bool = false,

    fn rgb(self: Colors, i: u8) u32 {
        return if (self.ramp) @as(u32, i) * 0x010101 else d.cmap2rgb(i);
    }

    fn label(self: Colors, buf: []u8, index: u8) ![]const u8 {
        const color = self.rgb(index);
        const args = .{ index, color >> 16, (color >> 8) & 255, color & 255, (color << 8) | 255 };
        if (self.hex) return std.fmt.bufPrint(buf, "index {X:>2} r {X:>3} g {X:>3} b {X:>3} 0x{X:0>8}       ", args);
        return std.fmt.bufPrint(buf, "index {d:>3} r {d:>3} g {d:>3} b {d:>3} 0x{X:0>8}        ", args);
    }

    pub fn resize(self: *Colors) void {
        self.visible = false;
    }

    pub fn mouse(self: *Colors, screen: d.Rectangle, p: d.Point, buttons: u32) bool {
        if (buttons != 1) return false;
        for (0..256) |n| {
            const i: u8 = @intCast(n);
            if (self.previous != i and d.ptinrect(p, cell(screen, i))) {
                self.previous = i;
                self.visible = true;
                return true;
            }
        }
        return false;
    }

    pub fn draw(self: Colors, screen: mem.Image, font: *Font) !void {
        screen.fill(0xffffffff);
        for (0..256) |n| {
            const i: u8 = @intCast(n);
            const r = cell(screen.r, i);
            const color = self.rgb(i);
            var y = r.min.y;
            while (y < r.max.y) : (y += 1) {
                var x = r.min.x;
                while (x < r.max.x) : (x += 1) screen.put(d.Pt(x, y), color);
            }
        }
        if (self.visible) {
            var buf: [100]u8 = undefined;
            var p = d.Pt(2, 2);
            for (try self.label(&buf, self.previous.?)) |c| {
                const g = try font.glyph(c) orelse continue;
                g.render(screen, p, screen.r, 0xff);
                p.x += g.advance;
            }
        }
    }
};

fn usage(name: []const u8) u8 {
    std.debug.print("Usage: {s} [-rx]\n", .{name});
    return 1;
}

pub fn run(io: std.Io, a: std.mem.Allocator, env: *const std.process.Environ.Map, name: []const u8, args: []const [:0]const u8) !u8 {
    var colors = Colors{};
    for (args, 0..) |arg, i| {
        if (i + 1 == args.len and std.mem.eql(u8, arg, "--")) break;
        if (arg.len < 2 or arg[0] != '-') return usage(name);
        for (arg[1..]) |c| switch (c) {
            'r' => colors.ramp = true,
            'x' => colors.hex = true,
            else => return usage(name),
        };
    }
    return @import("drawviewer.zig").run(io, a, env, "colors", null, &colors);
}

test "colors skips gaps and keeps the last index across resize" {
    const t = std.testing;
    var palette = Colors{ .ramp = true };
    const r = d.Rect(0, 0, 330, 350);
    try t.expect(!palette.mouse(r, d.Pt(5, 25), 1));
    try t.expect(palette.mouse(r, d.Pt(6, 26), 1));
    try t.expectEqual(@as(u8, 255), palette.previous.?);
    palette.resize();
    try t.expect(!palette.mouse(r, d.Pt(6, 26), 1));
    try t.expect(!palette.visible);
    try t.expect(palette.mouse(r, d.Pt(320, 340), 1));
    try t.expectEqual(@as(u8, 0), palette.previous.?);
    var buf: [100]u8 = undefined;
    try t.expectEqualStrings("index  13 r  13 g  13 b  13 0x0D0D0DFF        ", try palette.label(&buf, 13));
    palette.hex = true;
    try t.expectEqualStrings("index  D r   D g   D b   D 0x0D0D0DFF       ", try palette.label(&buf, 13));
}
